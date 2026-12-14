const std = @import("std");
const core = @import("../../core.zig");
const coordinates = @import("text_core").text_coordinates;
const inline_geometry = @import("text_core").inline_attachments;
const layout = core.text_layout;
const markdown = @import("../markdown/mod.zig");
const Document = @import("textarea_document.zig").TextareaDocument;

/// Optional source-aware renderer supplied by a document editor. Its output is
/// borrowed until the next projected line. Null means native raw text, never
/// a second markup parser. The arena owns any generated display buffers.
pub const Projection = struct {
    context: *anyopaque,
    project: *const fn (*anyopaque, std.mem.Allocator, Line) anyerror!?markdown.LiveLine,
    /// Native cells, optionally soft-wrapped via Decoration. Ranges are
    /// absolute UTF-8; display mappings are relative to each cell's source.
    /// Unfittable cells retain normal editable wrapping, without truncation.
    row: ?*const fn (*anyopaque, std.mem.Allocator, Line, f32) anyerror!?Row = null,
    /// Cheap, side-effect free classifier. A hidden syntax-only row occupies
    /// one native separator pixel; editing or composing on it shows raw text.
    is_separator: ?*const fn (*anyopaque, Line) bool = null,
    /// Parsed and already measured native vector blocks, sorted and
    /// non-overlapping by source-line range. The provider owns immutable
    /// commands until it changes the projection and invalidates its rows.
    blocks: ?*const fn (*anyopaque, u64) []const Block = null,
    /// Immutable viewport-prepared rows only. Geometry and each paint token
    /// come from the identical retained native run before ingress.
    inlines: ?*const fn (*anyopaque, u64, f32) []const Inline = null,
    /// Optional transform of a single committed, ordinary space. The input
    /// handler first resolves IME, duplicate commits and selection, then
    /// inserts the returned allocator-owned source in the normal transaction.
    complete_heading: ?*const fn (*anyopaque, std.mem.Allocator, HeadingInput) anyerror!?[]u8 = null,
    /// Source-line paint and vertical spacing. Coordinates, hit testing and
    /// virtual row heights all consume the same decoration.
    decoration: ?*const fn (*anyopaque, Line) Decoration = null,
    /// A pending async grammar revision can retain unchanged native paint.
    /// The editor still owns the current bytes; this only avoids an interim
    /// raw-text repaint before the new semantic projection is available.
    ready: ?*const fn (*anyopaque, u64) bool = null,

    pub const Decoration = struct {
        before: f32 = 0,
        after: f32 = 0,
        /// Optional per-line text height; defaults to TextareaState.line_height.
        line_height: ?f32 = null,
        /// Keep one source row, with independent sublines in its cells.
        wrap_cells: bool = false,
        /// Horizontal text insets inside the row (code padding, blockquote/list indent).
        inset_left: f32 = 0,
        inset_right: f32 = 0,
        /// Extra left indent applied only on soft-wrapped continuation rows (`wrap_index > 0`).
        hanging_indent: f32 = 0,
        background: ?core.Color = null,
        /// Optional left vertical accent bar (e.g. blockquote bar).
        accent_bar_color: ?core.Color = null,
        accent_bar_width: f32 = 0,
        accent_bar_offset: f32 = 0,
        /// Optional bottom divider (e.g. H1/H2 underline, table row border).
        border_bottom_color: ?core.Color = null,
        border_bottom_width: f32 = 0,
        /// Optional top divider (e.g. the first row of a table grid).
        border_top_color: ?core.Color = null,
        border_top_width: f32 = 0,
        /// Optional left/right 1px frame border (e.g. code block or table card).
        border_x_color: ?core.Color = null,
        border_x_width: f32 = 0,
        /// Optional top/bottom corner radius for multi-line block surfaces.
        radius_top: f32 = 0,
        radius_bottom: f32 = 0,
        hidden: bool = false,
    };

    pub const HeadingInput = struct { source: []const u8, caret: usize, revision: u64 };

    pub const InlineGeometry = inline_geometry;
    pub const Inline = struct {
        line: usize,
        plan: inline_geometry.Plan,
        shapes: []const InlineShape,
    };
    pub const InlineShape = struct { commands: []const core.PathCommand };

    pub const Block = struct {
        first_line: usize,
        /// exclusive
        end_line: usize,
        start: usize,
        end: usize,
        /// A mouse press enters the original source at this boundary.
        edit_at: usize,
        width: f32,
        height: f32,
        commands: []const core.PathCommand,
    };
    pub const Alignment = enum { left, center, right };
    pub const Row = struct {
        cells: []const Cell,
        /// Internal, derived only from validated cells in the projection arena.
        fragments: []const Cell = &.{},
        lines: usize = 1,

        /// Source start of the containing structure. Its physical rows share
        /// a local horizontal viewport, never the document's ordinary rows.
        group: ?usize = null,
        pub fn parts(row: Row) []const Cell {
            return if (row.fragments.len == 0) row.cells else row.fragments;
        }

        pub fn partAt(row: Row, byte: usize, affinity: coordinates.Affinity) ?usize {
            const list = row.parts();
            for (list, 0..) |c, i| {
                if (byte < c.start or byte > c.end) continue;
                if (byte == c.end and affinity == .downstream and i + 1 < list.len and list[i + 1].subline > 0) continue;
                return i;
            }
            return null;
        }
    };
    pub const Cell = struct {
        start: usize,
        end: usize,
        left: f32,
        width: f32,
        alignment: Alignment = .left,
        display: ?markdown.LiveLine = null,
        fragment: ?*const Segment = null,
        subline: usize = 0,
        background: ?core.Color = null,
        border_right: ?core.Color = null,
    };
    pub const Line = struct {
        raw: []const u8,
        index: usize,
        start: usize,
        revision: u64,
        caret: ?usize,
        anchor: ?usize,
        options: markdown.MarkdownOptions,
    };
};

pub const Presentation = struct {
    provider: ?Projection = null,
    /// Document editors with a separate scrollbar channel can resolve code
    /// wrapping against the same native font used to paint their mono runs.
    native_wrap_cx: ?*core.Cx = null,
    row_arena: ?std.heap.ArenaAllocator = null,
    row_key: ?RowKey = null,
    row_cache: ?Projection.Row = null,
    pans: [16]?Pan = @splat(null),
    next_pan: usize = 0,
    follow_key: ?FollowKey = null,

    caret: ?usize = null,
    anchor: ?usize = null,
    options: markdown.MarkdownOptions,
    code: std.ArrayList(markdown.LiveCode) = .empty,
    revision: ?u64 = null,
    code_changed: bool = false,
    caret_line: ?usize = null,
    anchor_line: ?usize = null,
    composing: ?struct { start: usize, end: usize } = null,
    geometry: std.heap.ArenaAllocator,
    projection: std.heap.ArenaAllocator,
    cached_key: ?ProjectionKey = null,
    cached_line: ?markdown.LiveLine = null,

    pub const Pan = struct {
        group: usize,
        x: f32 = 0,
        active_cell: ?usize = null,
        cell_x: f32 = 0,
        measured_revision: ?u64 = null,
        viewport: f32 = 0,
        max_pan: f32 = 0,
        fn upper(self: Pan, revision: u64, visible: f32, own: f32) f32 {
            return if (self.measured_revision == revision and self.viewport == visible) @max(self.max_pan, own) else own;
        }
    };
    const FollowKey = struct { revision: u64, group: usize, head: usize, width: f32 };
    const RowKey = struct { revision: u64, index: usize, width: f32, head: ?usize, tail: ?usize };
    const ProjectionKey = struct { revision: u64, index: usize, reveal_image: bool, kind: markdown.LiveCode };

    pub fn deinit(self: *Presentation) void {
        self.code.deinit(self.geometry.child_allocator);
        if (self.row_arena) |*arena| arena.deinit();
        self.geometry.deinit();
        self.projection.deinit();
    }

    pub fn completeHeading(self: *Presentation, a: std.mem.Allocator, doc: *const Document, caret: usize) !?[]u8 {
        if (self.provider) |provider| {
            const complete = provider.complete_heading orelse return null;
            return complete(provider.context, a, .{ .source = doc.getText(), .caret = caret, .revision = doc.revision });
        }
        const index = doc.offsetToLineCol(caret).line;
        const start = doc.getLineStart(index);
        const source = doc.getText();
        const end = doc.getLineEnd(index);
        if (caret != end and !(caret + 1 == end and source[caret] == '\r')) return null;
        const prefix = std.mem.trimStart(u8, source[start..caret], " ");
        if (caret - start - prefix.len > 3 or prefix.len == 0 or prefix.len > 6 or
            std.mem.indexOfNone(u8, prefix, "#") != null) return null;

        try self.refreshCode(doc);
        if (self.code.items[index] != .prose) return null;
        var previous = index;
        while (previous > 0) {
            previous -= 1;
            if (self.code.items[previous] != .prose) continue;
            const raw = std.mem.trimEnd(u8, source[doc.getLineStart(previous)..doc.getLineEnd(previous)], "\r");
            const heading = std.mem.trimStart(u8, raw, " ");
            if (raw.len - heading.len > 3) continue;
            const level = markdown.atxHeadingLevel(heading) orelse continue;
            if (level > prefix.len) continue;
            if (level < prefix.len) return null;

            const body = skipSpaces(heading, level);
            const number = Number.read(heading, body, endOfDigits(heading, body), true) orelse return null;
            return try std.fmt.allocPrint(a, " {s}{d}{s} ", .{
                heading[body..number.start],
                number.value + 1,
                heading[number.end..number.delimiter_end],
            });
        }
        return null;
    }

    pub fn refreshCode(self: *Presentation, doc: *const Document) !void {
        if (self.revision == doc.revision) return;
        if (self.provider != null) {
            self.revision = doc.revision;
            return;
        }
        const previous_len = self.code.items.len;
        try self.code.resize(self.geometry.child_allocator, doc.lineCount());
        self.revision = doc.revision;
        var fence: ?Fence = null;
        for (self.code.items, 0..) |*entry, i| {
            const text = doc.getText()[doc.getLineStart(i)..doc.getLineEnd(i)];
            const kind: markdown.LiveCode = if (fence) |opening| blk: {
                if (Fence.read(text)) |closing| {
                    if (closing.marker == opening.marker and closing.count >= opening.count and closing.suffix.len == 0) {
                        fence = null;
                        break :blk .closing_fence;
                    }
                }
                break :blk .code;
            } else blk: {
                if (Fence.read(text)) |opening| {
                    if (opening.marker != '`' or std.mem.indexOfScalar(u8, opening.suffix, '`') == null) {
                        fence = opening;
                        break :blk .opening_fence;
                    }
                }
                break :blk .prose;
            };
            const old_kind: markdown.LiveCode = if (i < previous_len) entry.* else .prose;
            self.code_changed = self.code_changed or old_kind != kind;
            entry.* = kind;
        }
    }

    pub fn continueMarkup(self: *Presentation, a: std.mem.Allocator, doc: *const Document, caret: usize) !?NewlineEdit {
        if (self.provider != null) return null;
        try self.refreshCode(doc);
        const line_index = doc.offsetToLineCol(caret).line;
        if (self.code.items[line_index] != .prose) return null;
        const start = doc.getLineStart(line_index);
        const line_end = doc.getLineEnd(line_index);
        const source = doc.getText();
        const has_cr = line_end > start and source[line_end - 1] == '\r';
        const end_without_cr = line_end - @intFromBool(has_cr);
        const raw = source[start..end_without_cr];
        const marker = Markup.read(raw, self.options.standalone_tasks) orelse return null;
        if (caret - start < marker.body or caret > end_without_cr) return null;
        const exit = std.mem.trim(u8, raw[marker.body..], " \t").len == 0;
        const edit_start = if (exit) start + marker.exitAt() else caret;
        var end = if (exit) end_without_cr else caret;

        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(a);
        if (!exit) {
            const crlf = has_cr or (line_index + 1 == doc.lineCount() and start >= 2 and source[start - 2] == '\r');
            const newline: []const u8 = if (crlf) "\r\n" else "\n";
            try replacement.appendSlice(a, newline);
            if (marker.number) |number| {
                try replacement.appendSlice(a, raw[0..number.start]);
                try replacement.print(a, "{d}", .{number.value + 1});
                try replacement.appendSlice(a, raw[number.end..marker.body]);
            } else {
                try replacement.appendSlice(a, raw[0..marker.body]);
                if (marker.check_offset) |offset| replacement.items[newline.len + offset] = ' ';
            }
        }
        const next_caret = replacement.items.len;

        // Update subsequent consecutive siblings in the same undo step.
        // An intentional numbering gap or a different list ends the sequence.
        if (marker.number) |number| {
            var expected = number.value + 1;
            for (line_index + 1..doc.lineCount()) |index| {
                if (self.code.items[index] != .prose) break;
                const next_start = doc.getLineStart(index);
                const next_line = doc.getText()[next_start..doc.getLineEnd(index)];
                const next = Markup.read(next_line, self.options.standalone_tasks) orelse break;
                const next_number = next.number orelse break;
                if (next_number.value != expected or
                    !std.mem.eql(u8, raw[0..number.start], next_line[0..next_number.start]) or
                    raw[number.end] != next_line[next_number.end]) break;
                if (!exit and expected == 999_999_999) break;
                try replacement.appendSlice(a, source[end .. next_start + next_number.start]);
                try replacement.print(a, "{d}", .{if (exit) expected - 1 else expected + 1});
                end = next_start + next_number.end;
                expected += 1;
            }
        }
        return .{ .start = edit_start, .end = end, .text = try replacement.toOwnedSlice(a), .caret = next_caret };
    }

    pub fn revealsImage(self: *const Presentation, index: usize, raw: []const u8) bool {
        return (index == self.caret_line or index == self.anchor_line) and std.mem.indexOf(u8, raw, "![") != null;
    }

    fn line(self: *Presentation, doc: *const Document, index: usize, raw: []const u8) !?markdown.LiveLine {
        try self.refreshCode(doc);
        // Ordinary marked text is an overlay on the projection, not an edit
        // to Markdown. A multi-line replacement still uses source rows.
        if (self.composing) |range| if (range.start != range.end and index >= range.start and index <= range.end) return null;
        const kind: markdown.LiveCode = if (self.provider != null) .prose else self.code.items[index];
        if (self.provider == null and kind == .prose and std.mem.indexOfAny(u8, raw, "#>*+_-~`[\\") == null) return null;
        const key: ProjectionKey = .{
            .revision = doc.revision,
            .index = index,
            .reveal_image = self.revealsImage(index, raw),
            .kind = kind,
        };
        if (self.cached_key) |cached| if (std.meta.eql(cached, key)) return self.cached_line;
        self.cached_key = null;
        _ = self.projection.reset(.{ .retain_with_limit = 256 * 1024 });
        if (self.provider) |provider| {
            self.cached_line = try provider.project(provider.context, self.projection.allocator(), .{
                .raw = raw,
                .index = index,
                .start = doc.getLineStart(index),
                .revision = doc.revision,
                .caret = self.caret,
                .anchor = self.anchor,
                .options = self.options,
            });
            if (self.cached_line) |shown| if (!validLine(raw, shown)) {
                self.cached_line = null;
            };
            self.cached_key = key;
            return self.cached_line;
        }
        const projected = try markdown.projectLine(self.projection.allocator(), raw, self.options, key.reveal_image, kind);
        self.cached_line = if (projected.spans.len != 0 or projected.edits.len != 0 or projected.font_size != self.options.base_font_size)
            projected
        else
            null;
        self.cached_key = key;
        return self.cached_line;
    }

    /// Compare actual emitted paint, not parser generation or absolute cursor:
    /// a block shifted by an unrelated edit retains its native row/image node.
    pub fn paintSignature(self: *Presentation, doc: *const Document, index: usize, width: f32) !u64 {
        if (self.provider == null) return 0;
        if (try self.cells(doc, index, width)) |row| {
            var h = std.hash.Wyhash.init(2);
            const vp = self.viewOf(doc, index, row, width);
            hashPaintValue(&h, vp.x);
            hashPaintValue(&h, vp.active_cell);
            hashPaintValue(&h, vp.cell_x);
            for (row.parts()) |c| {
                hashPaintValue(&h, c.subline);
                const seg = self.cellSegment(doc, c);
                h.update(seg.text);
                hashPaintValue(&h, c.left);
                hashPaintValue(&h, c.width);
                hashPaintValue(&h, c.alignment);
                hashPaintValue(&h, c.background);
                hashPaintValue(&h, seg.font_size);
                hashPaintValue(&h, seg.font_weight);
                for (seg.spans) |span| hashPaintValue(&h, span);
            }
            return h.final();
        }
        const raw = doc.getText()[doc.getLineStart(index)..doc.getLineEnd(index)];
        const shown = try self.line(doc, index, raw) orelse return 0;
        var h = std.hash.Wyhash.init(1);
        h.update(shown.text);
        hashPaintValue(&h, shown.font_weight);
        hashPaintValue(&h, shown.font_size);
        for (shown.spans) |value| hashPaintValue(&h, value);
        return h.final();
    }

    fn hashPaintValue(h: *std.hash.Wyhash, v: anytype) void {
        switch (@typeInfo(@TypeOf(v))) {
            .float => h.update(std.mem.asBytes(&v)),
            .@"struct" => |info| inline for (info.field_names) |f| hashPaintValue(h, @field(v, f)),
            .optional => {
                std.hash.autoHash(h, v != null);
                if (v) |value| hashPaintValue(h, value);
            },
            else => std.hash.autoHash(h, v),
        }
    }

    fn boundary(s: []const u8, n: usize) bool {
        return n <= s.len and (n == s.len or s[n] & 0xc0 != 0x80);
    }

    fn validLine(raw: []const u8, shown: markdown.LiveLine) bool {
        if (!std.math.isFinite(shown.font_size) or shown.font_size <= 0 or shown.text.len > std.math.maxInt(u32)) return false;
        var raw_end: usize = 0;
        var display_end: usize = 0;
        for (shown.edits) |e| {
            if (e.source_start < raw_end or e.source_end < e.source_start or e.display_start < display_end or e.display_end < e.display_start) return false;
            if (!boundary(raw, e.source_start) or !boundary(raw, e.source_end) or !boundary(shown.text, e.display_start) or !boundary(shown.text, e.display_end)) return false;
            if (!std.mem.eql(u8, raw[raw_end..e.source_start], shown.text[display_end..e.display_start])) return false;
            raw_end = e.source_end;
            display_end = e.display_end;
        }
        if (!std.mem.eql(u8, raw[raw_end..], shown.text[display_end..])) return false;
        var end: usize = 0;
        for (shown.spans) |span| {
            if (span.start < end or span.end < span.start or !boundary(shown.text, span.start) or !boundary(shown.text, span.end)) return false;
            end = span.end;
        }
        return true;
    }

    pub fn separator(self: *const Presentation, doc: *const Document, index: usize) bool {
        if (index >= doc.lineCount()) return false;
        const provider = self.provider orelse return false;
        const check = provider.is_separator orelse return false;
        if (self.caret_line == index or self.anchor_line == index) return false;
        if (self.composing) |range| if (index >= range.start and index <= range.end) return false;
        const start = doc.getLineStart(index);
        return check(provider.context, .{ .start = start, .index = index, .raw = doc.getText()[start..doc.getLineEnd(index)], .caret = self.caret, .anchor = self.anchor, .revision = doc.revision, .options = self.options });
    }

    pub fn decoration(self: *const Presentation, doc: *const Document, index: usize) Projection.Decoration {
        if (index >= doc.lineCount()) return .{};
        const provider = self.provider orelse return .{};
        const decorate = provider.decoration orelse return .{};
        const start = doc.getLineStart(index);
        var result = decorate(provider.context, .{ .start = start, .index = index, .raw = doc.getText()[start..doc.getLineEnd(index)], .caret = self.caret, .anchor = self.anchor, .revision = doc.revision, .options = self.options });
        // Keyboard navigation and IME always expose the underlying source.
        if (self.caret_line == index or self.anchor_line == index) result.hidden = false;
        if (self.composing) |range| if (index >= range.start and index <= range.end) {
            result.hidden = false;
        };
        return result;
    }

    pub const BlockRow = struct {
        block: Projection.Block,
        is_body: bool,
    };
    pub const block_padding: f32 = 7;

    pub fn blocks(self: *const Presentation, revision: u64) []const Projection.Block {
        const provider = self.provider orelse return &.{};
        const get = provider.blocks orelse return &.{};
        const available = get(provider.context, revision);
        return available[0..@min(available.len, 64)];
    }

    pub fn blockIsOpen(block: Projection.Block, head: ?usize, tail: ?usize, composing: @FieldType(Presentation, "composing")) bool {
        if (composing) |marked| if (marked.start < block.end_line and marked.end >= block.first_line) return true;
        if (head) |h| {
            const t = tail orelse h;
            if (@min(h, t) <= block.end and @max(h, t) >= block.start) return true;
        }
        return false;
    }

    pub fn blockRow(self: *const Presentation, doc: *const Document, index: usize, width: f32) ?BlockRow {
        const items = self.blocks(doc.revision);
        if (items.len == 0 or width < 2 * block_padding or !std.math.isFinite(width)) return null;
        const slot = std.sort.lowerBound(Projection.Block, items, index + 1, struct {
            fn compare(target: usize, item: Projection.Block) std.math.Order {
                return std.math.order(target, item.first_line);
            }
        }.compare);
        if (slot == 0) return null;
        const b = items[slot - 1];
        if (index >= b.end_line or b.end_line > doc.lineCount() or b.first_line >= b.end_line or
            b.end_line - b.first_line > 128 or b.start != doc.getLineStart(b.first_line) or
            b.end != doc.getLineEnd(b.end_line - 1) or b.edit_at < b.start or b.edit_at > b.end or
            !boundary(doc.getText(), b.edit_at) or !std.math.isFinite(b.width) or !std.math.isFinite(b.height) or
            b.width <= 0 or b.width > width - 2 * block_padding or b.height <= 0 or b.height > 384 or
            b.commands.len == 0 or b.commands.len > 4096 or blockIsOpen(b, self.caret, self.anchor, self.composing))
            return null;
        return .{ .block = b, .is_body = index == b.first_line };
    }

    pub fn inlines(self: *const Presentation, revision: u64, width: f32) []const Projection.Inline {
        const provider = self.provider orelse return &.{};
        const get = provider.inlines orelse return &.{};
        if (!std.math.isFinite(width) or width <= 0) return &.{};
        const items = get(provider.context, revision, width);
        return items[0..@min(32, items.len)];
    }

    pub fn inlineIsOpen(item: Projection.Inline, head: ?usize, tail: ?usize, composing: @FieldType(Presentation, "composing")) bool {
        if (composing) |marked| if (item.line >= marked.start and item.line <= marked.end) return true;
        for (item.plan.placements) |place| {
            if (place.body != .object) continue;
            const base = item.plan.key.line_start;
            if (inline_geometry.sourceRequired(.{ .start = base + place.source.start, .end = base + place.source.end }, .{
                .caret = head,
                .anchor = tail,
            })) return true;
        }
        return false;
    }

    pub fn inlineForLine(self: *const Presentation, doc: *const Document, index: usize, width: f32) ?Projection.Inline {
        if (index >= doc.lineCount()) return null;
        const items = self.inlines(doc.revision, width);
        const slot = std.sort.lowerBound(Projection.Inline, items, index, struct {
            fn compare(target: usize, item: Projection.Inline) std.math.Order {
                return std.math.order(target, item.line);
            }
        }.compare);
        if (slot >= items.len or items[slot].line != index) return null;
        const candidate = items[slot];
        const plan = candidate.plan;
        const line_start = doc.getLineStart(index);
        if (plan.key.revision != doc.revision or plan.key.line_start != line_start or plan.rows.len == 0 or
            plan.rows.len > 256 or plan.rows[0].source.start != 0 or plan.rows[plan.rows.len - 1].source.end != doc.getLineEnd(index) - line_start or
            plan.placements.len != candidate.shapes.len or inlineIsOpen(candidate, self.caret, self.anchor, self.composing)) return null;
        return candidate;
    }

    pub fn alignedLeft(self: *const Presentation, doc: *const Document, c: Projection.Cell) f32 {
        if (c.alignment == .left) return c.left;
        const spare = @max(0, c.width - self.textWidth(doc, c));
        return c.left + if (c.alignment == .right) spare else spare * 0.5;
    }

    pub fn cells(self: *Presentation, doc: *const Document, index: usize, width: f32) !?Projection.Row {
        const provider = self.provider orelse return null;
        const get = provider.row orelse return null;
        if (!std.math.isFinite(width) or width <= 0) return null;
        if (self.composing) |range| if (range.start != range.end and index >= range.start and index <= range.end) return null;
        const key: RowKey = .{ .revision = doc.revision, .index = index, .width = width, .head = self.caret, .tail = self.anchor };
        if (self.row_key) |old| if (std.meta.eql(old, key)) return self.visibleCells(index);
        self.row_key = null;
        if (self.row_arena == null) self.row_arena = std.heap.ArenaAllocator.init(self.projection.child_allocator);
        const arena = &self.row_arena.?;
        _ = arena.reset(.{ .retain_with_limit = 128 * 1024 });
        self.row_cache = null;
        const start = doc.getLineStart(index);
        const end = doc.getLineEnd(index);
        const raw = doc.getText()[start..end];
        const candidate = try get(provider.context, arena.allocator(), .{ .raw = raw, .index = index, .start = start, .revision = doc.revision, .caret = self.caret, .anchor = self.anchor, .options = self.options }, width);
        if (candidate) |row| check: {
            if (row.cells.len == 0 or row.cells.len > 256) break :check;
            var prev: usize = start;
            var right: f32 = 0;
            for (row.cells) |c| {
                if (c.fragment != null or c.subline != 0 or c.start < prev or c.end < c.start or c.end > end or !boundary(raw, c.start - start) or !boundary(raw, c.end - start) or
                    !std.math.isFinite(c.left) or !std.math.isFinite(c.width) or c.width <= 0 or c.left < right or !std.math.isFinite(c.left + c.width) or c.left + c.width > 32_000_000) break :check;
                const t = doc.getText()[c.start..c.end];
                if (c.display) |shown| if (!validLine(t, shown)) break :check;
                const shown = self.cellSegment(doc, c).projected;
                const w = layout.measureTextWidthWithSpans(shown.text, 0, @intCast(shown.text.len), shown.font_size, shown.font_weight, false, false, shown.spans);
                if (!std.math.isFinite(w)) break :check;
                prev = c.end;
                right = c.left + c.width;
            }
            // Learn the extent only from rows already seen by the viewport. Short
            // lines of a code block share its long lines' coordinate system;
            // no full-document width scan is performed on input or resize.
            const own = limit(row, width);
            if (row.group) |group| if (own > 0) {
                const v = self.panSlot(group);
                v.max_pan = v.upper(doc.revision, width, own);
                v.measured_revision = doc.revision;
                v.viewport = width;
            };
            var resolved = Projection.Row{ .cells = row.cells, .group = row.group };
            if (self.decoration(doc, index).wrap_cells) try self.wrapCells(arena.allocator(), doc, &resolved);
            self.row_cache = resolved;
        }
        self.row_key = key;
        return self.visibleCells(index);
    }

    // Split each cell independently; a shortest-to-longest row cannot
    // be represented as one monotonic array of WrapMap byte cuts. Keep
    // source order within each column and use subline purely for y.
    fn wrapCells(self: *const Presentation, a: std.mem.Allocator, doc: *const Document, row: *Projection.Row) !void {
        var fragments: std.ArrayList(Projection.Cell) = .empty;
        for (row.cells, 0..) |cell, i| {
            const projected = self.cellSegment(doc, cell).projected;
            const intrinsic = self.textWidth(doc, cell);
            // Outside the render pass the fallback metric can be narrower
            // than the actual font, e.g. for an uninterrupted run of W's.
            const native = if (intrinsic <= cell.width and projected.text.len > 0 and self.native_wrap_cx != null)
                nativeWidth(self.native_wrap_cx.?, projected, 0, @intCast(projected.text.len), true) catch intrinsic
            else
                intrinsic;
            if (native <= cell.width and intrinsic <= cell.width) {
                if (fragments.items.len != 0) try fragments.append(a, cell);
                continue;
            }
            if (fragments.items.len == 0) try fragments.appendSlice(a, row.cells[0..i]);
            var from: u32 = 0;
            var start = cell.start;
            var subline: usize = 0;
            while (from < projected.text.len) {
                // The native word breaker uses extended grapheme boundaries
                // even for unspaced identifiers. Never introduce a new byte.
                var to = layout.nextWordWrapBoundary(projected.text, from, cell.width, projected.font_size, projected.font_weight, projected.spans);
                if (to <= from) return error.InvalidCellProjection;
                if (self.native_wrap_cx) |cx| {
                    to = try nativeBoundary(a, cx, projected, from, to, cell.width, true);
                }
                const end = if (to == projected.text.len) cell.end else cell.start + projected.displayToSource(to);
                const slice = try a.create(Segment);
                slice.* = try slicedSegment(a, projected, cell.start, start, end, from, to);
                var part = cell;
                part.start = start;
                part.end = end;
                part.fragment = slice;
                part.subline = subline;
                try fragments.append(a, part);
                start = end;
                from = to;
                subline += 1;
            }
            row.lines = @max(row.lines, subline);
        }
        if (row.lines > 1) row.fragments = fragments.items;
    }

    // Keep the native cell row as long as composition is entirely inside
    // one cell. A pipe/delimiter edit or cross-cell replacement is a source edit.
    fn visibleCells(self: *const Presentation, index: usize) ?Projection.Row {
        const row = self.row_cache orelse return null;
        if (self.composing) |range| if (index >= range.start and index <= range.end) {
            const head = self.caret orelse return null;
            const tail = self.anchor orelse head;
            for (row.cells) |cell| if (@min(head, tail) >= cell.start and @max(head, tail) <= cell.end) return row;
            return null;
        };
        return row;
    }

    pub fn cellSegment(self: *const Presentation, doc: *const Document, c: Projection.Cell) Segment {
        if (c.fragment) |f| return f.*;
        const shown: markdown.LiveLine = c.display orelse .{ .text = doc.getText()[c.start..c.end], .spans = &.{}, .edits = &.{}, .font_size = self.options.base_font_size };
        return .{ .text = shown.text, .spans = shown.spans, .font_size = shown.font_size, .font_weight = shown.font_weight, .line_start = c.start, .source_start = c.start, .source_end = c.end, .display_start = 0, .projected = shown };
    }

    fn groupFor(doc: *const Document, index: usize, row: Projection.Row) usize {
        return row.group orelse doc.getLineStart(index);
    }
    pub fn limit(row: Projection.Row, width: f32) f32 {
        const last = row.cells[row.cells.len - 1];
        return @max(0, last.left + last.width - width);
    }
    fn panSlot(self: *Presentation, group: usize) *Pan {
        for (&self.pans) |*s| if (s.*) |*v| {
            if (v.group == group) return v;
        };
        const slot = &self.pans[self.next_pan];
        self.next_pan = (self.next_pan + 1) % self.pans.len;
        slot.* = .{ .group = group };
        return &slot.*.?;
    }
    pub fn viewOf(self: *const Presentation, doc: *const Document, index: usize, row: Projection.Row, width: f32) Pan {
        const group = groupFor(doc, index, row);
        for (self.pans) |slot| if (slot) |vp| {
            if (vp.group == group) {
                var clipped = vp;
                clipped.x = std.math.clamp(vp.x, 0, vp.upper(doc.revision, width, limit(row, width)));
                return clipped;
            }
        };
        return .{ .group = group };
    }
    pub fn shift(self: *Presentation, doc: *const Document, index: usize, row: Projection.Row, width: f32, delta: f32) bool {
        if (!std.math.isFinite(delta) or delta == 0) return false;
        const vp = self.panSlot(groupFor(doc, index, row));
        const x = std.math.clamp(vp.x + delta, 0, vp.upper(doc.revision, width, limit(row, width)));
        if (@abs(x - vp.x) < 0.01) return false;
        vp.x = x;
        return true;
    }
    /// Rebase the small per-table UI state instead of transferring a pan
    /// between unrelated tables after editing bytes above or within them.
    pub fn rebasePans(self: *Presentation, start: usize, end: usize, new_count: usize) void {
        for (&self.pans) |*entry| if (entry.*) |*vp| {
            if (vp.group >= end) vp.group = vp.group - (end - start) + new_count else if (vp.group > start) {
                entry.* = null;
                continue;
            }
            if (vp.active_cell) |cell| {
                if (cell >= end) vp.active_cell = cell - (end - start) + new_count else if (cell > start) {
                    vp.active_cell = null;
                    vp.cell_x = 0;
                }
            }
        };
    }
    pub fn textWidth(self: *const Presentation, doc: *const Document, cell: Projection.Cell) f32 {
        const v = self.cellSegment(doc, cell);
        return layout.measureTextWidthWithSpans(v.text, 0, @intCast(v.text.len), v.font_size, v.font_weight, false, false, v.spans);
    }
    /// A single extended grapheme (e.g. an emoji sequence with no
    /// supported ligature) cannot be broken. Expose its intrinsic floor
    /// to hosts that can widen the column and pan the whole table.
    pub fn cellMinimum(self: *const Presentation, doc: *const Document, cell: Projection.Cell, floor: f32) f32 {
        const v = self.cellSegment(doc, cell);
        var cursor = @import("text_core").grapheme.BoundaryCursor.init(v.text);
        var start: usize = 0;
        var widest = floor;
        while (start < v.text.len) {
            const end = cursor.next(start);
            if (end <= start) break;
            if (end - start > 1) widest = @max(widest, layout.measureTextWidthWithSpans(v.text, @intCast(start), @intCast(end), v.font_size, v.font_weight, false, false, v.spans));
            start = end;
        }
        return widest;
    }
    pub fn textOrigin(self: *const Presentation, doc: *const Document, cell: Projection.Cell, vp: Pan) f32 {
        const extra = if (vp.active_cell == cell.start) std.math.clamp(vp.cell_x, 0, @max(0, self.textWidth(doc, cell) - cell.width)) else 0;
        return self.alignedLeft(doc, cell) - vp.x - extra;
    }

    /// Follow a *changed* keyboard/AX selection or text revision. A manual
    /// pan is not undone merely because another frame is painted.
    pub fn follow(self: *Presentation, doc: *const Document, index: usize, row: Projection.Row, width: f32, head: usize, cx: *core.Cx) bool {
        const group = groupFor(doc, index, row);
        const key: FollowKey = .{ .group = group, .head = head, .width = width, .revision = doc.revision };
        if (self.follow_key) |old| if (std.meta.eql(old, key)) return false;
        const idx = row.partAt(head, .downstream) orelse {
            self.follow_key = key;
            return false;
        };
        const c = row.parts()[idx];
        const seg = self.cellSegment(doc, c);
        const local = head - c.start;
        const display: u32 = @intCast(@min(seg.text.len, seg.projected.sourceToDisplay(head - seg.line_start) -| seg.display_start));
        const arena = &self.geometry;
        _ = arena.reset(.{ .retain_with_limit = 256 * 1024 });
        var glyph_x = layout.measureTextWidthWithSpans(seg.text, 0, display, seg.font_size, seg.font_weight, false, false, seg.spans);
        if (seg.text.len != 0) if (seg.visualLine(cx, arena.allocator()) catch null) |shaped| {
            for (shaped.caret_stops) |stop| if (stop.position.byte.value == local) {
                glyph_x = stop.x.value;
                break;
            };
        };
        const vp = self.panSlot(group);
        const previous = vp.*;
        const full = self.textWidth(doc, c);
        if (vp.active_cell != c.start) vp.cell_x = 0;
        vp.active_cell = c.start;
        const margin = @min(@as(f32, 8), c.width / 4);
        if (glyph_x - vp.cell_x < margin) vp.cell_x = @max(0, glyph_x - margin) else if (glyph_x - vp.cell_x > c.width - margin) vp.cell_x = @max(0, glyph_x - c.width + margin);
        vp.cell_x = std.math.clamp(vp.cell_x, 0, @max(0, full - c.width));
        const logical = self.alignedLeft(doc, c) + glyph_x - vp.cell_x;
        const inset = @min(@as(f32, 12), width / 4);
        if (logical - vp.x < inset) vp.x = @max(0, logical - inset) else if (logical - vp.x > width - inset) vp.x = @max(0, logical - width + inset);
        vp.x = std.math.clamp(vp.x, 0, vp.upper(doc.revision, width, limit(row, width)));
        self.follow_key = key;
        return !std.meta.eql(previous, vp.*);
    }

    /// Select the geometrically nearest *cell first*. Even when the host
    /// cannot currently shape (e.g. headless), do not measure the pipe text
    /// or let a hit in one column select bytes in its neighbour.
    pub fn hitCell(self: *Presentation, doc: *const Document, index: usize, row: Projection.Row, width: f32, x: f32, cx: *core.Cx) !coordinates.TextPosition {
        return self.hitCellLine(doc, index, row, width, x, 0, cx);
    }

    pub fn hitCellLine(self: *Presentation, doc: *const Document, index: usize, row: Projection.Row, width: f32, x: f32, subline: usize, cx: *core.Cx) !coordinates.TextPosition {
        const vp = self.viewOf(doc, index, row, width);
        const logical = x + vp.x;
        var best = row.cells[0];
        var distance = std.math.floatMax(f32);
        for (row.cells) |c| {
            const d = @abs(logical - std.math.clamp(logical, c.left, c.left + c.width));
            if (d < distance) {
                best = c;
                distance = d;
            }
        }
        return self.hitPart(doc, row, best, subline, vp, x, cx);
    }

    fn hitPart(self: *Presentation, doc: *const Document, row: Projection.Row, column: Projection.Cell, subline: usize, vp: Pan, x: f32, cx: *core.Cx) !coordinates.TextPosition {
        var best = column;
        for (row.fragments) |part| if (part.left == column.left and part.subline <= subline) {
            best = part;
        };
        const seg = self.cellSegment(doc, best);
        const at = x - self.textOrigin(doc, best, vp);
        const arena = &self.geometry;
        _ = arena.reset(.{ .retain_with_limit = 256 * 1024 });
        if (seg.text.len != 0) if (seg.visualLine(cx, arena.allocator()) catch null) |shaped| {
            var pos = shaped.xToPosition(.{ .value = at });
            pos.byte.value += best.start;
            if (pos.byte.value == best.end and best.subline + 1 < row.lines) pos.affinity = .upstream;
            return pos;
        };
        var cursor = @import("text_core").grapheme.BoundaryCursor.init(seg.text);
        var byte: usize = 0;
        var offset: usize = 0;
        var best_dist = @abs(at);
        var previous: f32 = 0;
        while (byte < seg.text.len) {
            const next = cursor.next(byte);
            if (next <= byte) break;
            const next_width = previous + layout.measureTextWidthWithSpans(seg.text, @intCast(byte), @intCast(next), seg.font_size, seg.font_weight, false, false, seg.spans);
            const d = @abs(next_width - at);
            if (d <= best_dist) {
                best_dist = d;
                offset = next;
            } else break;
            byte = next;
            previous = next_width;
        }
        return .{ .byte = .{ .value = best.start + seg.sourceOffset(offset) }, .affinity = if (offset == seg.text.len and best.subline + 1 < row.lines) .upstream else .downstream };
    }

    pub fn cellsVisual(self: *const Presentation, doc: *const Document, index: usize, row: Projection.Row, viewport_width: f32, cx: *core.Cx, a: std.mem.Allocator) !coordinates.VisualLine {
        return self.cellsVisualPart(doc, index, row, viewport_width, cx, a, null);
    }

    pub fn cellsVisualPart(self: *const Presentation, doc: *const Document, index: usize, row: Projection.Row, viewport_width: f32, cx: *core.Cx, a: std.mem.Allocator, part: ?usize) !coordinates.VisualLine {
        var stops: std.ArrayList(coordinates.CaretStop) = .empty;
        const start = if (part) |i| row.fragments[i].start else doc.getLineStart(index);
        const end = if (part) |i| row.fragments[i].end else doc.getLineEnd(index);
        const vp = self.viewOf(doc, index, row, viewport_width);
        var width: f32 = 0;
        const parts = if (part) |i| row.fragments[i .. i + 1] else row.cells;
        for (parts) |c| {
            const left = self.textOrigin(doc, c, vp);
            const local = c.start - start;
            const seg = self.cellSegment(doc, c);
            if (seg.text.len == 0) {
                try stops.append(a, .{ .position = .{ .byte = .{ .value = local } }, .x = .{ .value = left }, .strong_direction = .ltr });
            } else {
                const visual = try seg.visualLine(cx, a);
                for (visual.caret_stops) |stop| {
                    var adjusted = stop;
                    adjusted.position.byte.value += local;
                    if (part) |i| {
                        if (stop.position.byte.value == 0 and c.subline != 0) adjusted.position.affinity = .downstream;
                        if (stop.position.byte.value == c.end - c.start and i + 1 < row.fragments.len and row.fragments[i + 1].subline != 0) adjusted.position.affinity = .upstream;
                    }
                    adjusted.x.value = std.math.clamp(adjusted.x.value + left, c.left - vp.x, c.left + c.width - vp.x);
                    try stops.append(a, adjusted);
                }
            }
            width = c.left + c.width;
        }
        if (stops.items.len == 0) return error.NoVisualGeometry;
        return .{ .source_start = .{ .value = 0 }, .source_end = .{ .value = end - start }, .caret_stops = stops.items, .width = width };
    }

    pub fn breaks(self: *Presentation, a: std.mem.Allocator, doc: *const Document, index: usize, raw: []const u8, width: f32) !?[]u32 {
        // The same logical line may be requested with its trailing CR by the
        // painter and without it by WrapMap. Use the document slice for both.
        if (self.inlineForLine(doc, index, width)) |prepared| {
            const cuts = try a.alloc(u32, prepared.plan.rows.len - 1);
            for (cuts, prepared.plan.rows[0..cuts.len]) |*out, wrapped_row| out.* = @intCast(wrapped_row.source.end);
            return cuts;
        }
        if (self.blockRow(doc, index, width) != null or self.separator(doc, index) or try self.cells(doc, index, width) != null) return try a.alloc(u32, 0);
        const dec = self.decoration(doc, index);
        const first_width = @max(@as(f32, 16), width - dec.inset_left - dec.inset_right);
        const cont_width = @max(@as(f32, 16), width - dec.inset_left - dec.hanging_indent - dec.inset_right);
        const logical_line = doc.getText()[doc.getLineStart(index)..doc.getLineEnd(index)];
        const projected = try self.line(doc, index, logical_line) orelse {
            if (dec.inset_left <= 0 and dec.inset_right <= 0 and dec.hanging_indent <= 0) return null;
            var offsets: std.ArrayList(u32) = .empty;
            errdefer offsets.deinit(a);
            var start: u32 = 0;
            while (start < raw.len) {
                const row_width = if (start == 0) first_width else cont_width;
                const proposed = layout.nextWordWrapBoundary(raw, start, row_width, self.options.base_font_size, 400, &.{});
                start = proposed;
                if (start >= raw.len) break;
                if (start == 0 or (offsets.items.len > 0 and start <= offsets.items[offsets.items.len - 1])) continue;
                try offsets.append(a, start);
            }
            return try offsets.toOwnedSlice(a);
        };
        var offsets: std.ArrayList(u32) = .empty;
        errdefer offsets.deinit(a);
        var start: u32 = 0;
        while (start < projected.text.len) {
            const row_width = if (start == 0) first_width else cont_width;
            const proposed = layout.nextWordWrapBoundary(projected.text, start, row_width, projected.font_size, projected.font_weight, projected.spans);
            start = if (self.native_wrap_cx) |cx|
                if (uniformMonospace(projected)) try nativeBoundary(a, cx, projected, start, proposed, row_width, false) else proposed
            else
                proposed;
            if (start >= projected.text.len) break;
            const source = projected.displayToSource(start);
            if (source == 0 or source >= raw.len) continue;
            if (offsets.items.len > 0 and source <= offsets.items[offsets.items.len - 1]) continue;
            try offsets.append(a, @intCast(source));
        }
        return try offsets.toOwnedSlice(a);
    }

    fn uniformMonospace(shown: markdown.LiveLine) bool {
        var covered: usize = 0;
        for (shown.spans) |span| {
            if (span.start != covered or !span.use_monospace_font or span.use_italic_font or
                (span.font_weight != null and span.font_weight.? != shown.font_weight) or
                span.inline_box_padding_left != 0 or span.inline_box_padding_right != 0) return false;
            covered = span.end;
        }
        return covered == shown.text.len and covered != 0;
    }

    fn nativeWidth(cx: *core.Cx, shown: markdown.LiveLine, start: u32, end: u32, comptime rich: bool) !f32 {
        if (!rich) return (try cx.text.visualLine(.{ .text = shown.text[start..end], .font_family = "system", .font_size = shown.font_size, .font_weight = shown.font_weight, .use_monospace = true })).width;
        var scratch = std.heap.ArenaAllocator.init(cx.allocator);
        defer scratch.deinit();
        const segment_view = try slicedSegment(scratch.allocator(), shown, 0, shown.displayToSource(start), shown.displayToSource(end), start, end);
        return (try segment_view.markedVisualLine(cx, scratch.allocator())).width;
    }

    fn nativeBoundary(a: std.mem.Allocator, cx: *core.Cx, shown: markdown.LiveLine, start: u32, proposed: u32, width: f32, comptime rich: bool) !u32 {
        if (proposed <= start or proposed > shown.text.len) return proposed;
        const full = nativeWidth(cx, shown, start, proposed, rich) catch return proposed;
        if (full <= width + 0.01) return proposed;
        // Before-render wrapping can run outside layout's native measurement
        // hook. Its fallback may pack too many code glyphs onto a row. Shrink
        // that row at a grapheme boundary using actual native font advances;
        // all remaining bytes become the next display row.
        const grapheme = @import("text_core").grapheme;
        var boundaries: std.ArrayList(u32) = .empty;
        defer boundaries.deinit(a);
        var cursor = grapheme.BoundaryCursor.init(shown.text);
        var byte: usize = start;
        while (byte < proposed) {
            byte = cursor.next(byte);
            if (byte > proposed) break;
            try boundaries.append(a, @intCast(byte));
        }
        if (boundaries.items.len == 0) return proposed;
        var lo: usize = 0;
        var hi = boundaries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const shaped = nativeWidth(cx, shown, start, boundaries.items[mid], rich) catch return proposed;
            if (shaped <= width + 0.01) lo = mid + 1 else hi = mid;
        }
        // A single oversized grapheme remains editable; never split or drop it.
        return boundaries.items[@max(lo, 1) - 1];
    }

    pub fn segment(self: *Presentation, a: std.mem.Allocator, doc: *const Document, index: usize, start: usize, end: usize) !?Segment {
        const line_start = doc.getLineStart(index);
        const raw = doc.getText()[line_start..doc.getLineEnd(index)];
        const projected = try self.line(doc, index, raw) orelse return null;
        const from: u32 = @intCast(projected.sourceToDisplay(start - line_start));
        const to: u32 = @intCast(projected.sourceToDisplay(end - line_start));
        return try slicedSegment(a, projected, line_start, start, end, from, to);
    }

    fn slicedSegment(a: std.mem.Allocator, projected: markdown.LiveLine, line_start: usize, start: usize, end: usize, from: u32, to: u32) !Segment {
        var spans: std.ArrayList(core.TextSpan) = .empty;
        for (projected.spans) |style| {
            const lo = @max(from, style.start);
            const hi = @min(to, style.end);
            if (lo >= hi) continue;
            var clipped = style;
            if (lo != style.start) clipped.inline_box_padding_left = 0;
            if (hi != style.end) clipped.inline_box_padding_right = 0;
            clipped.start = lo - from;
            clipped.end = hi - from;
            try spans.append(a, clipped);
        }
        return .{
            .text = projected.text[from..to],
            .spans = spans.items,
            .font_size = projected.font_size,
            .font_weight = projected.font_weight,
            .line_start = line_start,
            .source_start = start,
            .source_end = end,
            .display_start = from,
            .projected = projected,
        };
    }
};

const NewlineEdit = struct { start: usize, end: usize, text: []u8, caret: usize };

fn skipSpaces(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return i;
}

fn endOfDigits(line: []const u8, start: usize) usize {
    var end = start;
    while (end < line.len and std.ascii.isDigit(line[end])) : (end += 1) {}
    return end;
}

const Number = struct {
    start: usize,
    end: usize,
    delimiter_end: usize,
    value: u32,

    fn read(line: []const u8, start: usize, first_end: usize, heading: bool) ?Number {
        var digits = start;
        var end = first_end;
        if (end == start) return null;
        if (heading) {
            while (end + 1 < line.len and line[end] == '.' and std.ascii.isDigit(line[end + 1])) {
                digits = end + 1;
                end = endOfDigits(line, digits);
            }
        }
        var delimiter_end = end;
        if (end < line.len and (line[end] == '.' or (!heading and line[end] == ')'))) delimiter_end += 1;
        if (delimiter_end == end and (!heading or digits == start)) return null;
        if (delimiter_end < line.len and skipSpaces(line, delimiter_end) == delimiter_end) return null;
        if (end - digits > 9) return null;
        const value = std.fmt.parseInt(u32, line[digits..end], 10) catch return null;
        if (value >= 999_999_999) return null;
        return .{ .start = digits, .end = end, .delimiter_end = delimiter_end, .value = value };
    }
};

const Markup = struct {
    prefix: usize,
    body: usize,
    quote: ?usize = null,
    check_offset: ?usize = null,
    number: ?Number = null,

    fn exitAt(self: Markup) usize {
        return if (self.body == self.prefix) self.quote orelse self.prefix else self.prefix;
    }

    fn read(line: []const u8, standalone_tasks: bool) ?Markup {
        var start = skipSpaces(line, 0);
        var quote: ?usize = null;
        while (start < line.len and line[start] == '>') {
            quote = start;
            start = skipSpaces(line, start + 1);
        }
        var marker: Markup = .{ .prefix = start, .body = start, .quote = quote };
        if (start >= line.len) return if (quote != null) marker else null;

        if (line[start] == '#') return null;
        if (markdown.taskPrefix(line[start..], standalone_tasks)) |task| {
            marker.body = skipSpaces(line, start + task.end);
            marker.check_offset = if (task.short) null else start + task.state;
            return marker;
        }
        if (std.mem.indexOfScalar(u8, "-*+", line[start]) != null and skipSpaces(line, start + 1) > start + 1) {
            marker.body = skipSpaces(line, start + 1);
            return marker;
        }

        const end = endOfDigits(line, start);
        if (end == start or end == line.len or (line[end] != '.' and line[end] != ')')) return if (quote != null) marker else null;
        const number = Number.read(line, start, end, false) orelse return null;
        marker.body = skipSpaces(line, number.delimiter_end);
        marker.number = number;
        return marker;
    }
};

const Fence = struct {
    marker: u8,
    count: usize,
    suffix: []const u8,

    fn read(raw: []const u8) ?Fence {
        const text = std.mem.trimStart(u8, raw, " ");
        if (raw.len - text.len > 3 or text.len < 3) return null;
        const marker = text[0];
        if (marker != '`' and marker != '~') return null;
        var end: usize = 1;
        while (end < text.len and text[end] == marker) : (end += 1) {}
        if (end < 3) return null;
        return .{ .marker = marker, .count = end, .suffix = std.mem.trim(u8, text[end..], " \t\r") };
    }
};

pub const Segment = struct {
    text: []const u8,
    spans: []const core.TextSpan,
    font_size: f32,
    font_weight: u16,
    line_start: usize,
    source_start: usize,
    source_end: usize,
    display_start: usize,
    projected: markdown.LiveLine,

    fn sourceOffset(self: Segment, display: usize) usize {
        const byte = self.line_start + self.projected.displayToSource(self.display_start + display);
        return std.math.clamp(byte, self.source_start, self.source_end) - self.source_start;
    }

    /// Compose in display coordinates while keeping the source and its
    /// reversible mapping untouched. This result is used only for paint
    /// and the marked-text cursor, never for editing the document.
    pub fn withPreedit(self: Segment, a: std.mem.Allocator, lower: usize, upper: usize, marked: []const u8) !struct { segment: Segment, insert: usize } {
        const from = @min(self.text.len, self.projected.sourceToDisplay(lower - self.line_start) -| self.display_start);
        const to = @min(self.text.len, self.projected.sourceToDisplay(upper - self.line_start) -| self.display_start);
        const text = try std.mem.concat(a, u8, &.{ self.text[0..from], marked, self.text[to..] });
        if (text.len > std.math.maxInt(u32)) return error.OutOfMemory;
        var spans: std.ArrayList(core.TextSpan) = .empty;
        var inherited = false;
        for (self.spans) |span| {
            var style = span;
            // Prefer the run at the insertion point, or the preceding run
            // at the end of the row. Do not stretch a preceding run over a
            // following run at a shared boundary.
            const owns_mark = !inherited and span.start <= from and
                (from < span.end or (from == span.end and from == self.text.len));
            if (owns_mark) inherited = true;
            if (span.end <= from and !owns_mark) {
                try spans.append(a, style);
                continue;
            }
            if (span.start >= to and !owns_mark) {
                style.start = @intCast(span.start - (to - from) + marked.len);
                style.end = @intCast(span.end - (to - from) + marked.len);
            } else {
                style.start = @intCast(@min(span.start, from) + if (!owns_mark and span.start >= from) marked.len else @as(usize, 0));
                style.end = @intCast(if (span.end >= to) span.end - (to - from) + marked.len else from + @as(usize, if (owns_mark) marked.len else 0));
            }
            if (style.start < style.end) try spans.append(a, style);
        }
        var shown = self;
        shown.text = text;
        shown.spans = spans.items;
        return .{ .segment = shown, .insert = from };
    }

    pub fn paint(self: Segment, cx: *core.Cx, node: *core.Node, color: core.Color, line_height: f32) !void {
        const text = try cx.allocator.dupe(u8, self.text);
        errdefer cx.allocator.free(text);
        const spans = try cx.allocator.dupe(core.TextSpan, self.spans);
        node.setStyleInline(cx.allocator, .{ .font_size = self.font_size, .font_weight = self.font_weight });
        node.setText(.{
            .content = text,
            .owned = true,
            .color = color,
            .font_size = self.font_size,
            .font_weight = self.font_weight,
            .line_height = line_height / self.font_size,
            .selectable = false,
            .spans = spans,
            .spans_owned = spans.len > 0,
        });
    }

    /// Mirror the text renderer's run boundaries. CoreText supplies grapheme
    /// and bidi caret geometry for each run, including italic and mono faces.
    pub fn visualLine(self: Segment, cx: *core.Cx, a: std.mem.Allocator) !coordinates.VisualLine {
        return self.shape(cx, a, true);
    }

    pub fn markedVisualLine(self: Segment, cx: *core.Cx, a: std.mem.Allocator) !coordinates.VisualLine {
        return self.shape(cx, a, false);
    }

    fn shape(self: Segment, cx: *core.Cx, a: std.mem.Allocator, source_coordinates: bool) !coordinates.VisualLine {
        var stops: std.ArrayList(coordinates.CaretStop) = .empty;
        var x: f32 = 0;
        var run_start: u32 = 0;
        var index: usize = 0;
        while (true) {
            const first = self.chunk(run_start, &index);
            var run_end = first.end;
            if (!first.has_box) {
                while (run_end < self.text.len) {
                    const next = self.chunk(run_end, &index);
                    if (next.weight != first.weight or next.italic != first.italic or next.mono != first.mono or next.has_box) break;
                    run_end = next.end;
                }
            }
            const line = try cx.text.visualLine(.{
                .text = self.text[run_start..run_end],
                .font_family = "system",
                .font_size = self.font_size,
                .font_weight = first.weight,
                .use_italic = first.italic,
                .use_monospace = first.mono,
            });
            try stops.ensureUnusedCapacity(a, line.caret_stops.len);
            for (line.caret_stops) |stop| {
                var mapped = stop;
                mapped.position.byte.value = if (source_coordinates) self.sourceOffset(run_start + stop.position.byte.value) else run_start + stop.position.byte.value;
                mapped.x.value += x + first.left;
                if (stops.items.len > 0) {
                    const last = stops.items[stops.items.len - 1];
                    if (last.position.byte.value == mapped.position.byte.value and @abs(last.x.value - mapped.x.value) < 0.01) continue;
                }
                stops.appendAssumeCapacity(mapped);
            }
            x += line.width + first.left + first.right;
            if (run_end >= self.text.len) return .{
                .source_start = .{ .value = 0 },
                .source_end = .{ .value = if (source_coordinates) self.source_end - self.source_start else self.text.len },
                .caret_stops = stops.items,
                .width = x,
                .base_direction = if (run_start == 0) line.base_direction else .ltr,
            };
            run_start = run_end;
        }
    }

    const Chunk = struct {
        end: u32,
        weight: u16,
        italic: bool = false,
        mono: bool = false,
        has_box: bool = false,
        left: f32 = 0,
        right: f32 = 0,
    };

    fn chunk(self: Segment, start: u32, index: *usize) Chunk {
        while (index.* < self.spans.len and self.spans[index.*].end <= start) index.* += 1;
        if (index.* < self.spans.len) {
            const span = self.spans[index.*];
            if (span.start > start) return .{ .end = span.start, .weight = self.font_weight };
            return .{
                .end = span.end,
                .weight = span.font_weight orelse self.font_weight,
                .italic = span.use_italic_font,
                .mono = span.use_monospace_font,
                .has_box = layout.spanHasInlineBox(span),
                .left = span.inline_box_padding_left,
                .right = span.inline_box_padding_right,
            };
        }
        return .{ .end = @intCast(self.text.len), .weight = self.font_weight };
    }
};
