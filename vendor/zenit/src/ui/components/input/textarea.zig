const live_markdown = @import("textarea_markdown.zig");
const MarkdownOptions = @import("../markdown/mod.zig").MarkdownOptions;
const ImeReplacement = @import("ime_replacement.zig").ImeReplacement;
const ImeText = @import("ime_text.zig").ImeText;
/// Textarea, independent multiline text editing component.
///
/// Completely separate from TextInputState; uses TextareaDocument + DocCursor + WrapMap.
/// Supports: multiline, soft wrapping, IME Chinese input, selection, Undo/Redo, VirtualList
/// virtualization.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core_ui = @import("../../core.zig");
const view = @import("../../view.zig");
const Cx = core_ui.Cx;
const Node = core_ui.Node;
const box = core_ui.box;
const Color = core_ui.Color;
const Padding = core_ui.Padding;
const Signal = core_ui.Signal;
const theme = core_ui.theme;
const ThemeTokens = theme.ThemeTokens;
const events_mod = @import("../../events.zig");
const Event = events_mod.Event;
const EventResult = events_mod.EventResult;
const KeyCode = events_mod.KeyCode;
const Modifiers = events_mod.Modifiers;
const reactive = @import("../../reactive.zig");
const Scope = reactive.Scope;
const Source = reactive.Source;
const Model = reactive.Model;
const Handler = core_ui.Handler;
const binding_mod = @import("binding.zig");
const hooks = @import("../../hooks.zig");
const recipe_mod = @import("../../recipe.zig");
const editable_block = @import("../editable_block/mod.zig");
const styles = @import("styles.zig");
const virtual_list = @import("../virtual_list/mod.zig");
const VirtualListState = virtual_list.VirtualListState;
const scroll_area_event = @import("../scroll_area/event.zig");
const text_utils = @import("text_utils.zig");
const caret_blink = @import("caret_blink.zig");

const core_mod = @import("text_core");
const grapheme = core_mod.grapheme;
const DocCursor = core_mod.cursor.DocCursor;
const text_coordinates = core_mod.text_coordinates;
const wrap_map = core_mod.wrap_map;
const DisplayLineInfo = wrap_map.DisplayLineInfo;
const DisplayPoint = wrap_map.DisplayPoint;

const textarea_doc_mod = @import("textarea_document.zig");
const TextareaDocument = textarea_doc_mod.TextareaDocument;
const TextareaWrapMap = wrap_map.WrapMap(TextareaDocument);
const text_layout = @import("../../core/text_layout.zig");
pub const MeasureFn = text_layout.MeasureFn;

const ImeComposePhase = editable_block.ImeComposePhase;
const edit_reconcile = @import("edit_reconcile.zig");
const UserEditTxn = @import("state.zig").UserEditTxn;
const HistoryStash = @import("history_stash.zig").HistoryStash;

// ============================================================================
// Undo Entry
// ============================================================================

const UndoEntry = struct {
    text: ?[]const u8 = null,
    cursor_offset: usize = 0,
    anchor: ?usize = null,

    pub fn deinit(self: *UndoEntry, allocator: Allocator) void {
        if (self.text) |t| allocator.free(t);
        self.text = null;
    }
};

// ============================================================================
// TextareaState
// ============================================================================

/// An image above a logical source line. The caller owns the texture and
/// supplies current UTF-8 line offsets after document edits.
pub const LineImage = struct {
    offset: usize,
    texture: ?u32,
    width: f32,
    height: f32,
};

pub const TextareaState = struct {
    pub const Projection = live_markdown.Projection;

    /// One authority for editor transactions. The optional projection is
    /// separate: native/plain editors can use transactions independently.
    pub const Transactions = struct {
        context: *anyopaque,
        replace: *const fn (*anyopaque, Edit) anyerror!void,
        history: *const fn (*anyopaque, *TextareaState, bool) anyerror!void,
        pub const Selection = struct { anchor: usize, head: usize };
        pub const Replacement = struct { start: usize, end: usize, text: []const u8 };
        pub const Edit = struct {
            start: usize,
            end: usize,
            text: []const u8,
            before: Selection,
            after: Selection,
            revision: u64,
        };
    };
    transactions: ?Transactions = null,
    read_only: bool = false,
    hide_caret: bool = false,
    preserve_selection_on_blur: bool = false,
    writing: bool = false,
    before_override: ?Transactions.Selection = null,
    after_override: ?Transactions.Selection = null,
    io: std.Io,
    // ===== Core data model =====
    doc: *TextareaDocument,
    cursor: DocCursor(TextareaDocument) = .{},
    /// The same logical byte can have two visual carets at a bidi boundary.
    cursor_affinity: text_coordinates.Affinity = .downstream,
    /// Sticky physical x for repeated Up/Down navigation.
    preferred_visual_x: ?f32 = null,
    wrap_map: *TextareaWrapMap,
    markdown: ?live_markdown.Presentation = null,
    retained_rows: std.AutoHashMapUnmanaged(*Node, RetainedRow) = .empty,
    line_images: std.ArrayList(LineImage) = .empty,
    image_rows: std.ArrayList(u32) = .empty,
    image_revision: ?u64 = null,
    images_changed: bool = false,
    structure_changed: bool = false,
    row_pan_changed: bool = false,
    fit_content_max_height: ?f32 = null,
    a11y_scroll_request: ?core_ui.A11yProps.TextScrollRequest = null,
    a11y_reveal: ?struct {
        request: core_ui.A11yProps.TextScrollRequest,
        revision: u64,
        input_epoch: u64,
    } = null,
    allocator: Allocator,

    // ===== Undo/Redo =====
    undo_stack: [32]UndoEntry = @as([32]UndoEntry, @splat(.{})),
    undo_count: u8 = 0,
    redo_stack: [32]UndoEntry = @as([32]UndoEntry, @splat(.{})),
    redo_count: u8 = 0,
    /// Current user edit txn (semantics same as TextInputState.user_edit; Textarea has no undo
    /// coalescing)
    user_edit: UserEditTxn = .{},
    /// Redo stack cleared in txn / evicted undo entries (put back on reject; see history_stash.zig)
    undo_stash: HistoryStash(UndoEntry, 32) = .{},

    // ===== IME =====
    ime_preedit: ImeText = .{},
    ime_preedit_len: usize = 0,
    ime_cursor_utf8_offset: usize = 0,
    ime_cursor_visible: bool = true,
    ime_selection_end: ?usize = null,
    /// Persistent composed display text. Dynamic storage avoids truncating a
    /// long wrapped segment before/after the preedit insertion point.
    ime_render_buffer: std.ArrayListUnmanaged(u8) = .empty,
    ime_phase: ImeComposePhase = .idle,
    ime_pending_commit: ImeText = .{},
    ime_replacement: ?ImeReplacement = null,
    ime_selection_highlight: bool = false,

    // ===== Render node refs =====
    cursor_node: ?*Node = null,
    selection_node: ?*Node = null,
    preedit_underline_node: ?*Node = null,
    overlay_node: ?*Node = null,
    /// Selection underlay (must draw under text, else selection color blocks glyphs)
    selection_underlay_node: ?*Node = null,
    code_underlay_node: ?*Node = null,
    input_container_node: ?*Node = null,
    focus_ring_host: ?*Node = null,
    /// Mixed bidi selections can produce several rectangles per display line,
    /// so this storage must not impose a line/run-count ceiling.
    extra_sel_nodes: std.ArrayListUnmanaged(*Node) = .empty,
    extra_preedit_nodes: std.ArrayListUnmanaged(*Node) = .empty,

    // ===== VirtualList =====
    vl_state: ?*VirtualListState = null,

    // ===== Focus / interaction =====
    focused: bool = false,
    /// Caret blink phase (shared with TextInputState caret_blink.CaretBlink).
    /// Originally byte-for-byte copy of state.zig implementation.
    blink: caret_blink.CaretBlink = .{},
    is_dragging: bool = false,
    drag_pointer: ?struct { x: f32, y: f32, time_ms: f64 } = null,
    suspend_drag_until_mouse_up: bool = false,
    last_mouse_down_instant: ?@import("zenit_time").Instant = null,
    last_mouse_down_pos: [2]f32 = .{ 0, 0 },
    consecutive_mouse_downs: u8 = 0,
    hover_signal: ?*Signal(bool) = null,
    has_error: bool = false,
    borderless: bool = false,
    dirty: bool = false,

    // ===== Metrics =====
    measure_fn: ?MeasureFn = null,
    char_width: f32 = 7.8,
    font_size: f32 = 13.0,
    font_weight: u16 = 400,
    padding_h: f32 = 8.0,
    padding_v: f32 = 8.0,
    line_height: f32 = 20.0,
    /// Space reserved for an overlay scrollbar inside the text viewport.
    content_gutter_right: f32 = 0,
    input_inner_w: f32 = 0,
    container_x: f32 = 0,
    container_y: f32 = 0,

    // ===== External refs =====
    cx_ref: ?*Cx = null,
    tokens: *const ThemeTokens = &theme.dark,
    placeholder_text: ?[]const u8 = null,

    // ===== Callbacks =====
    on_change: ?core_ui.HandlerRef = null,
    /// After composition canceled: value binding applies writes deferred during composition
    on_ime_cancelled: ?core_ui.HandlerRef = null,
    /// Dynamic disable: true makes event handler ignore all input
    disabled: bool = false,

    const blink_half_period_ns: i128 = 500 * std.time.ns_per_ms;

    const VisualSegment = struct {
        start: usize,
        end: usize,
        display_line: u32,
        subline: usize = 0,
        fragment: ?usize = null,
        line: text_coordinates.VisualLine,
        viewport: ?f32 = null,

        fn clip(self: VisualSegment, r: text_coordinates.SelectionRect) ?text_coordinates.SelectionRect {
            const limit = self.viewport orelse return r;
            const left = @max(0, r.x);
            const right = @min(limit, r.x + r.width);
            return if (right > left) .{ .x = left, .width = right - left } else null;
        }

        fn caretX(self: VisualSegment, global_byte: usize, affinity: text_coordinates.Affinity) f32 {
            const local = @min(global_byte -| self.start, self.end - self.start);
            if (self.line.positionToCaret(.{
                .byte = .{ .value = local },
                .affinity = affinity,
            }) catch null) |caret| return caret.x.value;
            for (self.line.caret_stops) |stop| {
                if (stop.position.byte.value == local) return stop.x.value;
            }
            return 0;
        }

        fn visualNeighbour(self: VisualSegment, global_byte: usize, affinity: text_coordinates.Affinity, delta: i32) ?text_coordinates.TextPosition {
            if (delta == 0 or self.line.caret_stops.len == 0) return null;
            const local = @min(global_byte -| self.start, self.end - self.start);
            var current: ?usize = null;
            for (self.line.caret_stops, 0..) |stop, i| {
                if (stop.position.byte.value == local and stop.position.affinity == affinity) {
                    current = i;
                    break;
                }
            }
            if (current == null) {
                for (self.line.caret_stops, 0..) |stop, i| {
                    if (stop.position.byte.value == local) {
                        current = i;
                        break;
                    }
                }
            }
            const index = current orelse return null;
            if (delta < 0) {
                if (index == 0) return null;
                return self.line.caret_stops[index - 1].position;
            }
            if (index + 1 >= self.line.caret_stops.len) return null;
            return self.line.caret_stops[index + 1].position;
        }
    };

    fn visualLineForSegment(self: *const TextareaState, start: usize, end: usize, display_line: u32) ?VisualSegment {
        const cx = self.cx_ref orelse return null;
        const text = self.doc.getText();
        if (start > end or end > text.len) return null;
        if (self.markdown != null) {
            // Geometry is borrowed until the next query on this editor.
            const state: *TextareaState = @constCast(self);
            const presentation = &state.markdown.?;
            _ = presentation.geometry.reset(.{ .retain_with_limit = 256 * 1024 });
            const scratch = presentation.geometry.allocator();
            const row = self.wrap_map.displayLineInfo(display_line, self.doc).buffer_line;
            if (self.inlineAtRow(display_line)) |inline_row| {
                const line = inline_row.item.plan.visualRow(scratch, inline_row.index) catch return null;
                return .{ .start = start, .end = end, .display_line = display_line, .line = line, .viewport = self.wrap_map.wrap_width };
            }
            if (start == self.doc.getLineStart(row) and end == self.doc.getLineEnd(row)) {
                if (presentation.cells(self.doc, row, self.wrap_map.wrap_width) catch null) |cells| {
                    if (presentation.cellsVisual(self.doc, row, cells, self.wrap_map.wrap_width, cx, scratch) catch null) |line|
                        return .{ .start = start, .end = end, .display_line = display_line, .line = line, .viewport = self.wrap_map.wrap_width };
                    // A raw pipe layout is not a substitute for cell geometry.
                    return null;
                }
            }
            if (presentation.segment(scratch, self.doc, row, start, end) catch null) |segment| {
                if (segment.visualLine(cx, scratch) catch null) |line| {
                    return .{ .start = start, .end = end, .display_line = display_line, .line = line, .viewport = if (self.content_gutter_right > 0) self.input_inner_w else null };
                }
            }
        }
        const line = cx.text.visualLine(.{
            .text = text[start..end],
            .font_family = "system",
            .font_size = self.font_size,
            .font_weight = self.font_weight,
        }) catch return null;
        return .{ .start = start, .end = end, .display_line = display_line, .line = line, .viewport = if (self.content_gutter_right > 0) self.input_inner_w else null };
    }

    // One VirtualList item per logical table row. Fragments are borrowed
    // from the editor's projection arena until the next row is queried.
    fn wrappedRow(self: *const TextareaState, dl: u32) ?Projection.Row {
        if (self.markdown == null or !self.rowDecoration(dl).wrap_cells) return null;
        const state = @constCast(self);
        const info = self.wrap_map.displayLineInfo(dl, self.doc);
        const row = (state.markdown.?.cells(self.doc, info.buffer_line, self.wrap_map.wrap_width) catch null) orelse return null;
        return if (row.fragments.len == 0) null else row;
    }

    fn fragmentVisual(self: *const TextareaState, dl: u32, row: Projection.Row, i: usize) ?VisualSegment {
        const p = &@constCast(self).markdown.?;
        _ = p.geometry.reset(.{ .retain_with_limit = 256 * 1024 });
        const part = row.fragments[i];
        const info = self.wrap_map.displayLineInfo(dl, self.doc);
        const line = p.cellsVisualPart(self.doc, info.buffer_line, row, self.wrap_map.wrap_width, self.cx_ref orelse return null, p.geometry.allocator(), i) catch return null;
        return .{ .start = part.start, .end = part.end, .display_line = dl, .subline = part.subline, .fragment = i, .line = line, .viewport = self.wrap_map.wrap_width };
    }

    fn sublineY(self: *const TextareaState, dl: u32, line: usize) f32 {
        return if (line == 0) 0 else self.visualTextHeight(dl) * @as(f32, @floatFromInt(line));
    }

    fn visualLineAtOffset(self: *const TextareaState, global_byte: usize) ?VisualSegment {
        const byte = @min(global_byte, self.doc.totalLength());
        const lc = self.doc.offsetToLineCol(byte);
        var display_line = self.wrap_map.bufferToDisplay(lc.line, lc.col).display_line;
        const info = self.wrap_map.displayLineInfo(display_line, self.doc);
        var seg = safeSegRange(self.doc, info);
        if (self.wrappedRow(display_line)) |row| {
            const i = row.partAt(byte, self.cursor_affinity) orelse return null;
            return self.fragmentVisual(display_line, row, i);
        }
        // A soft-wrap boundary has two physical carets. Affinity chooses which
        // visual line owns the byte.
        if (self.cursor_affinity == .upstream and byte == seg.start and display_line > 0) {
            const previous = safeSegRange(self.doc, self.wrap_map.displayLineInfo(display_line - 1, self.doc));
            if (previous.end == byte) {
                display_line -= 1;
                seg = previous;
            }
        }
        return self.visualLineForSegment(seg.start, seg.end, display_line);
    }

    const SelectionPlacement = struct {
        display_line: u32,
        subline: usize = 0,
        rect: text_coordinates.SelectionRect,
    };

    /// Resolve a logical document selection into the disjoint rectangles that
    /// are actually visible on each shaped display line.
    fn collectSelectionPlacements(self: *const TextareaState, allocator: Allocator, output: *std.ArrayListUnmanaged(SelectionPlacement)) !void {
        if (self.ime_replacement != null) return;
        const selection = self.cursor.selection() orelse return;
        try self.collectRangePlacements(selection.start, selection.end, allocator, output);
    }

    /// Resolve arbitrary canonical UTF-8 offsets without changing the cursor.
    /// Results use display-line coordinates and the retained row window; they
    /// still need viewport/ancestor clipping before accessibility publication.
    /// Empty ranges have no selection underlay (caret geometry is separate).
    fn collectRangePlacements(self: *const TextareaState, start: usize, end: usize, allocator: Allocator, output: *std.ArrayListUnmanaged(SelectionPlacement)) !void {
        const text = self.doc.getText();
        if (start > end or end > text.len) return error.InvalidTextRange;
        if ((start < text.len and text[start] & 0xc0 == 0x80) or
            (end < text.len and text[end] & 0xc0 == 0x80)) return error.InvalidTextRange;
        if (start == end) return;
        const start_lc = self.doc.offsetToLineCol(start);
        const end_lc = self.doc.offsetToLineCol(end);
        var first = self.wrap_map.bufferToDisplay(start_lc.line, start_lc.col).display_line;
        var last = self.wrap_map.bufferToDisplay(end_lc.line, end_lc.col).display_line;

        // An exclusive end exactly at a soft-wrap boundary belongs to the
        // preceding segment, not to an empty range at the next segment.
        if (end > 0 and last > first) {
            const last_seg = safeSegRange(self.doc, self.wrap_map.displayLineInfo(last, self.doc));
            if (last_seg.start == end) last -= 1;
        }

        // Selection underlays outside VirtualList's retained window cannot be
        // seen. Clipping prevents a million-line selection from creating a
        // million retained Nodes while preserving every visible bidi run.
        if (self.vl_state) |vl| {
            if (vl.initialized and vl.prev_end > vl.prev_start) {
                const visible_first: u32 = @intCast(@min(vl.prev_start, std.math.maxInt(u32)));
                const visible_last: u32 = @intCast(@min(vl.prev_end - 1, std.math.maxInt(u32)));
                first = @max(first, visible_first);
                last = @min(last, visible_last);
            }
        }
        if (first > last) return;

        var display_line = first;
        while (true) {
            const seg = safeSegRange(self.doc, self.wrap_map.displayLineInfo(display_line, self.doc));
            const lo = @max(start, seg.start);
            const hi = @min(end, seg.end);
            if (lo < hi) {
                if (self.wrappedRow(display_line)) |row| {
                    for (row.fragments, 0..) |part, i| {
                        if (part.end <= lo or part.start >= hi) continue;
                        const geometry = self.fragmentVisual(display_line, row, i) orelse continue;
                        try placeSelection(allocator, output, geometry, @max(lo, part.start), @min(hi, part.end));
                    }
                } else if (self.visualLineForSegment(seg.start, seg.end, display_line)) |geometry| {
                    try placeSelection(allocator, output, geometry, lo, hi);
                } else {
                    const seg_text = text[seg.start..seg.end];
                    const x0 = self.measurePrefix(seg_text, lo - seg.start);
                    const x1 = self.measurePrefix(seg_text, hi - seg.start);
                    try output.append(allocator, .{
                        .display_line = display_line,
                        .rect = .{ .x = @min(x0, x1), .width = @abs(x1 - x0) },
                    });
                }
            }
            if (display_line == last) break;
            display_line += 1;
        }
    }

    fn placeSelection(allocator: Allocator, output: *std.ArrayListUnmanaged(SelectionPlacement), geometry: VisualSegment, lo: usize, hi: usize) !void {
        const storage = try allocator.alloc(text_coordinates.SelectionRect, @max(geometry.line.caret_stops.len, 1));
        defer allocator.free(storage);
        const rects = try geometry.line.selectionRects(.{ .value = lo - geometry.start }, .{ .value = hi - geometry.start }, storage);
        for (rects) |rect| if (geometry.clip(rect)) |visible| try output.append(allocator, .{
            .display_line = geometry.display_line,
            .subline = geometry.subline,
            .rect = visible,
        });
    }

    // ===== Text operations =====

    pub fn getText(self: *const TextareaState) []const u8 {
        return self.doc.getText();
    }

    pub fn setAccessibilitySelection(self: *TextareaState, start_utf8: u32, end_utf8: u32) bool {
        self.a11y_scroll_request = null;
        self.a11y_reveal = null;
        const text = self.doc.getText();
        const start = core_mod.text_coordinates.clampByteOffset(text, .{ .value = @min(@as(usize, start_utf8), text.len) }, .backward).value;
        const end = core_mod.text_coordinates.clampByteOffset(text, .{ .value = @min(@as(usize, end_utf8), text.len) }, .backward).value;
        self.cursor.anchor = if (start == end) null else start;
        self.cursor.offset = end;
        self.cursor.preferred_col = null;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
        return true;
    }

    // Publish source and retained image geometry together. The host refreshes
    // decorations after layout; dropping them until then collapses image rows
    // and clamps scrolling against a temporarily shorter document.
    fn commitText(self: *TextareaState, prepared: *TextareaDocument.PreparedReplace, edit: ?edit_reconcile.Rewrite) void {
        const has_images = self.image_revision == self.doc.revision and self.line_images.items.len > 0;
        if (!has_images and self.markdown == null) {
            prepared.commit();
            return;
        }
        const old = self.doc.getText();
        const next = prepared.candidate.getText();
        const change = edit orelse edit_reconcile.Rewrite.diff(old, next);
        self.rebaseRows(change, &prepared.candidate);
        if (self.markdown) |*p| p.rebasePans(change.prefix, change.old_end, change.new_end - change.prefix);
        if (has_images) {
            var kept: usize = 0;
            for (self.line_images.items, self.image_rows.items) |image, row| {
                const line = self.doc.offsetToLineCol(image.offset).line;
                const end = self.doc.getLineEnd(line);
                const offset = if (end <= change.prefix)
                    image.offset
                else if (image.offset >= change.old_end)
                    change.new_end + (image.offset - change.old_end)
                else
                    continue;
                const next_line = prepared.candidate.offsetToLineCol(offset).line;
                if (prepared.candidate.getLineStart(next_line) != offset) continue;
                const next_end = prepared.candidate.getLineEnd(next_line);
                if (!std.mem.eql(u8, old[image.offset..end], next[offset..next_end])) continue;
                self.line_images.items[kept] = image;
                self.line_images.items[kept].offset = offset;
                self.image_rows.items[kept] = row;
                kept += 1;
            }
            self.images_changed = self.images_changed or kept != self.line_images.items.len;
            self.line_images.shrinkRetainingCapacity(kept);
            self.image_rows.shrinkRetainingCapacity(kept);
            self.image_revision = self.doc.revision +% 1;
        }
        prepared.commit();
    }

    fn rebaseRows(self: *TextareaState, change: edit_reconcile.Rewrite, next: *const TextareaDocument) void {
        const presentation = if (self.markdown) |*value| value else return;
        var rows = self.retained_rows.valueIterator();
        while (rows.next()) |row| {
            const start = row.source_start orelse continue;
            row.source_start = mapWholeLine(change, next, start, row.source_len);
        }
        presentation.caret_line = mapPresentationLine(self.doc, next, change, presentation.caret_line);
        presentation.anchor_line = mapPresentationLine(self.doc, next, change, presentation.anchor_line);
        if (presentation.composing) |range| {
            // Keep the surviving part of the previous composition in the
            // wrap invalidation range when a commit replaces its endpoints.
            const start = next.offsetToLineCol(change.mapOffset(next.getText(), self.doc.getLineStart(range.start))).line;
            const end = next.offsetToLineCol(change.mapOffset(next.getText(), self.doc.getLineEnd(range.end))).line;
            presentation.composing = .{ .start = start, .end = end };
        }
    }

    /// External full replace (for value binding): cursor to end, clear selection and undo history,
    /// don't fire on_change. On failure the document is unchanged.
    pub fn setTextChecked(self: *TextareaState, value: []const u8) !void {
        if (self.writing) return error.ReentrantEdit;
        var prepared = try self.doc.prepareReplace(0, self.doc.totalLength(), value);
        defer prepared.deinit();
        self.commitText(&prepared, null);
        self.ime_replacement = null;
        self.supersedeImeComposition();
        self.clearUndoHistory();
        self.wrap_map.rebuildAll(self.doc);
        self.cursor.offset = self.doc.totalLength();
        self.cursor.anchor = null;
        self.cursor.preferred_col = null;
        self.resetBlink();
        self.markDirty();
    }

    /// External write from value binding (binding.zig)
    pub fn applyExternalText(self: *TextareaState, v: []const u8) !void {
        try self.setTextChecked(v);
    }

    pub fn clearUndoHistory(self: *TextareaState) void {
        // History void: clear stash too
        self.undo_stash.discard(&self.redo_stack, self.allocator);
        self.user_edit.pushes = 0;
        var i: u8 = 0;
        while (i < self.undo_count) : (i += 1) self.undo_stack[i].deinit(self.allocator);
        self.undo_count = 0;
        var j: u8 = 0;
        while (j < self.redo_count) : (j += 1) self.redo_stack[j].deinit(self.allocator);
        self.redo_count = 0;
    }

    pub fn setAccessibilityValue(self: *TextareaState, value: []const u8) bool {
        if (self.read_only or self.writing) return false;
        if (self.transactions != null) {
            self.replaceRangeChecked(0, self.doc.totalLength(), value) catch return false;
            self.cancelImeComposition();
            return true;
        }
        self.a11y_scroll_request = null;
        // AX value write is user edit: value binding can fix in place (see reconcileUserEdit)
        self.beginUserEdit();
        defer self.endUserEdit();
        var prepared = self.doc.prepareReplace(0, self.doc.totalLength(), value) catch return false;
        defer prepared.deinit();
        self.pushUndoChecked() catch return false;
        self.commitText(&prepared, null);
        self.ime_replacement = null;
        self.supersedeImeComposition();
        self.wrap_map.rebuildAll(self.doc);
        self.cursor.offset = self.doc.totalLength();
        self.cursor.anchor = null;
        self.cursor.preferred_col = null;
        self.resetBlink();
        self.markDirty();
        if (self.on_change) |handler| handler.invokeWithStr(self.getText());
        return true;
    }

    pub fn insertText(self: *TextareaState, text: []const u8) void {
        self.insertTextChecked(text) catch return;
    }

    pub fn insertTextChecked(self: *TextareaState, text: []const u8) !void {
        if (text.len == 0 and !self.cursor.hasSelection()) return;
        const old = self.doc.getText();
        const anchor = self.cursor.anchor orelse self.cursor.offset;
        const start = text_coordinates.clampByteOffset(old, .{ .value = @min(anchor, self.cursor.offset) }, .backward).value;
        const end = if (anchor == self.cursor.offset) start else text_coordinates.clampByteOffset(old, .{ .value = @max(anchor, self.cursor.offset) }, .forward).value;
        try self.replaceRangeChecked(start, end, text);
    }

    /// Replace a known source range as one undoable operation. The owner
    /// synchronizes the bound value after an external edit.
    pub fn replaceRangeChecked(self: *TextareaState, start: usize, end: usize, text: []const u8) !void {
        const caret = try std.math.add(usize, start, text.len);
        try self.replaceRangeWithSelection(start, end, text, self.after_override orelse .{ .anchor = caret, .head = caret });
    }

    fn nativeSelection(self: *const TextareaState) Transactions.Selection {
        return .{ .anchor = self.cursor.anchor orelse self.cursor.offset, .head = self.cursor.offset };
    }

    fn beforeSelection(self: *const TextareaState) Transactions.Selection {
        if (self.before_override) |sel| return sel;
        if (self.ime_replacement) |r| return .{ .anchor = r.anchor orelse r.cursor, .head = r.cursor };
        return self.nativeSelection();
    }

    fn checkSelection(splice: *const TextareaDocument.Splice, selection: Transactions.Selection) !void {
        const old = splice.doc.getText();
        const total = old.len - (splice.end - splice.start) + splice.bytes.len;
        const visible_end = splice.start + splice.bytes.len;
        for ([_]usize{ selection.anchor, selection.head }) |pos| {
            if (pos > total) return error.InvalidSelection;
            if (pos == total) continue;
            const b = if (pos < splice.start) old[pos] else if (pos < visible_end) splice.bytes[pos - splice.start] else old[splice.end + pos - visible_end];
            if (b & 0xc0 == 0x80) return error.InvalidSelection;
        }
    }

    fn refreshBorrowedText(self: *TextareaState) void {
        // Reserving may move the mirror even if the authority rejects an edit.
        if (self.input_container_node) |n| if (n.behavior.interaction.a11y) |*a| {
            a.value_text = self.getText();
        };
    }

    fn validateReplacement(self: *const TextareaState, start: usize, end: usize, text: []const u8) !void {
        const old = self.getText();
        if (start > end or end > old.len or (start < old.len and old[start] & 0xc0 == 0x80) or
            (end < old.len and old[end] & 0xc0 == 0x80) or !std.unicode.utf8ValidateSlice(text))
            return error.InvalidReplacement;
    }

    pub fn replaceRangeWithSelection(self: *TextareaState, start: usize, end: usize, text: []const u8, after: Transactions.Selection) !void {
        if (self.read_only) return error.ReadOnly;
        if (self.writing) return error.ReentrantEdit;
        if (self.transactions) |tx| {
            defer self.refreshBorrowedText();
            self.writing = true;
            defer self.writing = false;
            try self.validateReplacement(start, end, text);
            var splice = try self.doc.prepareSplice(start, end, text);
            defer splice.deinit();
            try checkSelection(&splice, after);
            try tx.replace(tx.context, .{ .start = start, .end = end, .text = splice.bytes, .before = self.beforeSelection(), .after = after, .revision = self.doc.revision });
            self.publishSplice(&splice, after);
            return;
        }
        var prepared = try self.doc.prepareReplace(start, end, text);
        defer prepared.deinit();
        try self.pushUndoChecked();
        const first_line = self.doc.offsetToLineCol(start).line;
        const last_old_line = self.doc.offsetToLineCol(end).line;
        self.commitText(&prepared, .{ .prefix = start, .old_end = end, .new_end = start + text.len });
        self.cursor.offset = @min(after.head, self.doc.totalLength());
        self.cursor.anchor = if (after.anchor != self.cursor.offset) @min(after.anchor, self.doc.totalLength()) else null;
        self.cursor.preferred_col = null;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.rewrapEdit(first_line, last_old_line, start + text.len);
        self.markDirty();
        self.resetBlink();
    }

    fn publishSplice(self: *TextareaState, edit: *TextareaDocument.Splice, after: Transactions.Selection) void {
        const first = edit.lo - 1;
        const last = edit.hi - 1;
        const held_images = self.image_revision == self.doc.revision and self.line_images.items.len != 0;
        if (held_images) {
            var n: usize = 0;
            for (self.line_images.items, self.image_rows.items) |image, row| {
                const line = self.doc.offsetToLineCol(image.offset).line;
                const offset = if (self.doc.getLineEnd(line) <= edit.start) image.offset else if (image.offset >= edit.end) edit.start + edit.bytes.len + (image.offset - edit.end) else continue;
                self.line_images.items[n] = image;
                self.line_images.items[n].offset = offset;
                self.image_rows.items[n] = row;
                n += 1;
            }
            self.line_images.shrinkRetainingCapacity(n);
            self.image_rows.shrinkRetainingCapacity(n);
        }
        if (self.markdown) |*p| p.rebasePans(edit.start, edit.end, edit.bytes.len);
        edit.commit();
        if (held_images) {
            var n: usize = 0;
            for (self.line_images.items, self.image_rows.items) |image, row| {
                if (self.doc.getLineStart(self.doc.offsetToLineCol(image.offset).line) != image.offset) continue;
                self.line_images.items[n] = image;
                self.image_rows.items[n] = row;
                n += 1;
            }
            self.line_images.shrinkRetainingCapacity(n);
            self.image_rows.shrinkRetainingCapacity(n);
            self.image_revision = self.doc.revision;
            self.images_changed = true;
        }
        const change = edit_reconcile.Rewrite{ .prefix = edit.start, .old_end = edit.end, .new_end = edit.start + edit.bytes.len };
        var rows = self.retained_rows.valueIterator();
        while (rows.next()) |row| if (row.source_start) |start| {
            row.source_start = mapWholeLine(change, self.doc, start, row.source_len);
        };
        self.cursor.offset = after.head;
        self.cursor.anchor = if (after.anchor != after.head) after.anchor else null;
        self.cursor.preferred_col = null;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.rewrapEdit(first, last, edit.start + edit.bytes.len);
        self.markDirty();
        self.resetBlink();
    }

    /// Stage one history record in its original source coordinates. Most typing
    /// is one delta; for a disjoint batch copy only the span of the affected
    /// bytes. The owner can reject before either mirror or history moves.
    pub fn applyHistory(self: *TextareaState, edits: []const Transactions.Replacement, after: Transactions.Selection, ctx: *anyopaque, commit: *const fn (*anyopaque) anyerror!void) !void {
        if (self.transactions == null) return error.NoTransactionOwner;
        if (self.read_only) return error.ReadOnly;
        if (self.writing) return error.ReentrantEdit;
        if (edits.len == 0) return error.EmptyHistoryRecord;
        defer self.refreshBorrowedText();
        self.writing = true;
        defer self.writing = false;
        const first = edits[0].start;
        var end: usize = first;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        const source = self.getText();
        for (edits) |e| {
            if (end > e.start) return error.OverlappingReplacements;
            try self.validateReplacement(e.start, e.end, e.text);
            if (edits.len > 1) {
                try buf.appendSlice(self.allocator, source[end..e.start]);
                try buf.appendSlice(self.allocator, e.text);
            }
            end = e.end;
        }
        var splice = try self.doc.prepareSplice(first, end, if (edits.len == 1) edits[0].text else buf.items);
        defer splice.deinit();
        try checkSelection(&splice, after);
        try commit(ctx);
        self.publishSplice(&splice, after);
    }

    fn rewrapEdit(self: *TextareaState, first_line: usize, last_old_line: usize, new_end: usize) void {
        const last_new_line = self.doc.offsetToLineCol(new_end).line;
        self.wrap_map.applyEdit(self.doc, first_line, last_old_line - first_line + 1, last_new_line - first_line + 1);
        if (self.markdown != null and self.markdown.?.provider != null) {
            _ = self.wrap_map.rewrapInterpolatedRange(self.doc, first_line, last_new_line + 1);
        } else {
            _ = self.wrap_map.rewrapInterpolatedAll(self.doc);
        }
        _ = self.wrap_map.takePendingPatch();
    }

    pub fn deleteBackward(self: *TextareaState) void {
        if (self.cursor.hasSelection()) {
            self.doDeleteSelection();
            return;
        }
        if (self.cursor.offset == 0) return;
        const prev = DocCursor(TextareaDocument).prevCharBoundary(self.doc, self.cursor.offset);
        self.doDeleteRange(prev, self.cursor.offset);
    }

    pub fn deleteForward(self: *TextareaState) void {
        if (self.cursor.hasSelection()) {
            self.doDeleteSelection();
            return;
        }
        if (self.cursor.offset >= self.doc.totalLength()) return;
        const next = DocCursor(TextareaDocument).nextCharBoundary(self.doc, self.cursor.offset);
        self.doDeleteRange(self.cursor.offset, next);
    }

    pub fn deleteWordBackward(self: *TextareaState) void {
        if (self.cursor.hasSelection()) {
            self.doDeleteSelection();
            return;
        }
        if (self.cursor.offset == 0) return;
        const word_start = DocCursor(TextareaDocument).prevWordBoundary(self.doc, self.cursor.offset);
        self.doDeleteRange(word_start, self.cursor.offset);
    }

    pub fn deleteWordForward(self: *TextareaState) void {
        if (self.cursor.hasSelection()) {
            self.doDeleteSelection();
            return;
        }
        if (self.cursor.offset >= self.doc.totalLength()) return;
        const word_end = DocCursor(TextareaDocument).nextWordBoundary(self.doc, self.cursor.offset);
        self.doDeleteRange(self.cursor.offset, word_end);
    }

    pub fn deleteToLineStart(self: *TextareaState) void {
        if (self.cursor.hasSelection()) {
            self.doDeleteSelection();
            return;
        }
        const lc = self.doc.offsetToLineCol(self.cursor.offset);
        const line_start = self.doc.getLineStart(lc.line);
        if (line_start < self.cursor.offset) {
            self.doDeleteRange(line_start, self.cursor.offset);
        }
    }

    fn doDeleteSelection(self: *TextareaState) void {
        const sel = self.cursor.selection() orelse return;
        self.doDeleteRange(sel.start, sel.end);
    }

    /// The layout row still includes CR in its source slice. An interactive
    /// caret or delete endpoint may not split the original CRLF grapheme.
    fn crlfBoundary(self: *const TextareaState, offset: usize, direction: enum { before, after }) usize {
        if (offset == 0 or self.doc.getByteAt(offset - 1) != '\r' or self.doc.getByteAt(offset) != '\n') return offset;
        return if (direction == .before) offset - 1 else offset + 1;
    }

    fn doDeleteRange(self: *TextareaState, raw_start: usize, raw_end: usize) void {
        if (raw_start >= raw_end or self.read_only or self.writing) return;
        const start = self.crlfBoundary(raw_start, .before);
        const end = self.crlfBoundary(raw_end, .after);
        if (self.transactions != null or self.markdown != null or self.line_images.items.len > 0) {
            self.replaceRangeChecked(start, end, "") catch return;
            return;
        }
        self.pushUndoChecked() catch return;
        const lc_before = self.doc.offsetToLineCol(start);
        const last_old_line = self.doc.offsetToLineCol(end).line;
        self.doc.deleteRange(start, end - start) catch return;
        self.cursor.offset = start;
        self.cursor.anchor = null;
        self.cursor.preferred_col = null;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.rewrapEdit(lc_before.line, last_old_line, start);
        self.markDirty();
        self.resetBlink();
    }

    // ===== Cursor / selection =====

    pub fn moveCursorLeft(self: *TextareaState, shift: bool) void {
        self.moveCursorVisual(-1, shift);
    }

    pub fn moveCursorRight(self: *TextareaState, shift: bool) void {
        self.moveCursorVisual(1, shift);
    }

    fn moveCursorVisual(self: *TextareaState, delta: i32, shift: bool) void {
        if (delta == 0) return;
        if (!shift) {
            if (self.cursor.selection()) |selection| {
                self.cursor.moveTo(if (delta < 0) self.crlfBoundary(selection.start, .before) else self.crlfBoundary(selection.end, .after));
                self.cursor_affinity = .downstream;
                self.preferred_visual_x = null;
                self.resetBlink();
                self.markDirty();
                return;
            }
        }
        if (shift and self.cursor.anchor == null) self.cursor.anchor = self.cursor.offset;

        self.preferred_visual_x = null;
        if (self.visualLineAtOffset(self.cursor.offset)) |geometry| {
            if (geometry.visualNeighbour(self.cursor.offset, self.cursor_affinity, delta)) |target| {
                const raw_target = geometry.start + target.byte.value;
                const before = self.crlfBoundary(raw_target, .before);
                const cross_break = delta > 0 and before != raw_target and before == self.cursor.offset;
                self.cursor.offset = if (cross_break) self.crlfBoundary(raw_target, .after) else before;
                self.cursor_affinity = if (cross_break) .downstream else target.affinity;
                self.cursor.preferred_col = null;
                self.resetBlink();
                self.markDirty();
                return;
            }

            if (delta > 0) {
                const end = self.crlfBoundary(geometry.end, .before);
                // Some projections omit CR from the visual row's caret list.
                // Move over both bytes when leaving its final editable caret.
                if (end != geometry.end and end == self.cursor.offset) {
                    self.cursor.offset = self.crlfBoundary(geometry.end, .after);
                    self.cursor_affinity = .downstream;
                    self.cursor.preferred_col = null;
                    self.resetBlink();
                    self.markDirty();
                    return;
                }
            }

            // Subline boundaries may share one byte. Move affinity first,
            // preserving the source order across adjacent columns.
            if (geometry.fragment) |i| if (self.wrappedRow(geometry.display_line)) |row| {
                if (if (delta < 0) i > 0 else i + 1 < row.fragments.len) {
                    if (self.fragmentVisual(geometry.display_line, row, if (delta < 0) i - 1 else i + 1)) |next| {
                        const edge = next.line.caret_stops[if (delta < 0) next.line.caret_stops.len - 1 else 0].position;
                        self.cursor.offset = next.start + edge.byte.value;
                        self.cursor_affinity = edge.affinity;
                        self.cursor.preferred_col = null;
                        self.resetBlink();
                        self.markDirty();
                        return;
                    }
                }
            };
            // Continue in physical row-major order at a soft/hard line edge.
            // This keeps horizontal movement visual even when the edge's
            // logical byte is not the logical start/end of an RTL line.
            const line_delta: i64 = if (delta < 0) -1 else 1;
            const target_line_i = @as(i64, geometry.display_line) + line_delta;
            if (target_line_i >= 0 and target_line_i < @as(i64, self.wrap_map.total_display_lines)) {
                const target_dl: u32 = @intCast(target_line_i);
                const target_seg = safeSegRange(self.doc, self.wrap_map.displayLineInfo(target_dl, self.doc));
                const next_geometry = if (self.wrappedRow(target_dl)) |row| self.fragmentVisual(target_dl, row, if (delta < 0) row.fragments.len - 1 else 0) else self.visualLineForSegment(target_seg.start, target_seg.end, target_dl);
                if (next_geometry) |next_line| {
                    const target = if (delta < 0)
                        next_line.line.caret_stops[next_line.line.caret_stops.len - 1].position
                    else
                        next_line.line.caret_stops[0].position;
                    self.cursor.offset = self.crlfBoundary(next_line.start + target.byte.value, .before);
                    self.cursor_affinity = target.affinity;
                    self.cursor.preferred_col = null;
                    self.resetBlink();
                    self.markDirty();
                    return;
                }
            }

            // We had authoritative geometry and reached the document's
            // physical edge. Do not fall back to logical movement and jump
            // back into the same bidi line.
            self.resetBlink();
            self.markDirty();
            return;
        }

        // Geometry is unavailable only in headless/provider-error paths.
        if (delta < 0) self.cursor.moveLeft(self.doc, shift) else self.cursor.moveRight(self.doc, shift);
        self.cursor_affinity = .downstream;
        self.resetBlink();
        self.markDirty();
    }

    pub fn moveCursorUp(self: *TextareaState, shift: bool) void {
        self.moveVerticalVisual(-1, shift);
    }

    pub fn moveCursorDown(self: *TextareaState, shift: bool) void {
        self.moveVerticalVisual(1, shift);
    }

    pub fn moveWordLeft(self: *TextareaState, shift: bool) void {
        self.cursor.moveWordLeft(self.doc, shift);
        self.cursor.offset = self.crlfBoundary(self.cursor.offset, .before);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn moveWordRight(self: *TextareaState, shift: bool) void {
        self.cursor.moveWordRight(self.doc, shift);
        self.cursor.offset = self.crlfBoundary(self.cursor.offset, .after);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn moveToLineStart(self: *TextareaState, shift: bool) void {
        // Move to display line start (wrap segment), not buffer line start
        const dp = self.cursorDisplayPoint();
        const info = self.wrap_map.displayLineInfo(dp.display_line, self.doc);
        const seg = safeSegRange(self.doc, info);
        const target = self.crlfBoundary(if (self.wrappedRow(dp.display_line)) |row| blk: {
            const i = row.partAt(self.cursor.offset, self.cursor_affinity) orelse break :blk seg.start;
            break :blk row.fragments[i].start;
        } else seg.start, .before);
        if (shift) self.cursor.selectTo(target) else self.cursor.moveTo(target);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn moveToLineEnd(self: *TextareaState, shift: bool) void {
        // Move to display line end (wrap segment), not buffer line end
        const dp = self.cursorDisplayPoint();
        const info = self.wrap_map.displayLineInfo(dp.display_line, self.doc);
        const seg = safeSegRange(self.doc, info);
        const target = self.crlfBoundary(if (self.wrappedRow(dp.display_line)) |row| blk: {
            const i = row.partAt(self.cursor.offset, self.cursor_affinity) orelse break :blk seg.end;
            break :blk row.fragments[i].end;
        } else seg.end, .before);
        if (shift) self.cursor.selectTo(target) else self.cursor.moveTo(target);
        self.cursor_affinity = if (self.wrappedRow(dp.display_line) != null) .upstream else .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn moveToDocStart(self: *TextareaState, shift: bool) void {
        if (shift) self.cursor.selectTo(0) else self.cursor.moveTo(0);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn moveToDocEnd(self: *TextareaState, shift: bool) void {
        const end = self.doc.totalLength();
        if (shift) self.cursor.selectTo(end) else self.cursor.moveTo(end);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn selectAll(self: *TextareaState) void {
        self.cursor.selectAll(self.doc);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn selectWordAt(self: *TextareaState, offset: usize) void {
        const bounds = DocCursor(TextareaDocument).wordBoundsAt(self.doc, offset);
        self.cursor.anchor = self.crlfBoundary(bounds.start, .before);
        self.cursor.offset = self.crlfBoundary(bounds.end, .after);
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.resetBlink();
        self.markDirty();
    }

    pub fn getSelectedText(self: *const TextareaState) ?[]const u8 {
        const sel = self.cursor.selection() orelse return null;
        const txt = self.doc.getText();
        return txt[@min(sel.start, txt.len)..@min(sel.end, txt.len)];
    }

    /// Move by display line (combine WrapMap)
    fn moveVerticalVisual(self: *TextareaState, direction: i2, shift: bool) void {
        if (shift and self.cursor.anchor == null) {
            self.cursor.anchor = self.cursor.offset;
        } else if (!shift) {
            self.cursor.anchor = null;
        }

        const current = self.visualLineAtOffset(self.cursor.offset);
        const current_dl = if (current) |geometry| geometry.display_line else blk: {
            const lc = self.doc.offsetToLineCol(self.cursor.offset);
            break :blk self.wrap_map.bufferToDisplay(lc.line, lc.col).display_line;
        };
        const target_dl_i: i32 = @as(i32, @intCast(current_dl)) + @as(i32, direction);
        const target_x = self.preferred_visual_x orelse if (current) |geometry|
            geometry.caretX(self.cursor.offset, self.cursor_affinity)
        else
            0;
        self.preferred_visual_x = target_x;

        if (current) |g| if (g.fragment) |i| if (self.wrappedRow(current_dl)) |row| {
            const adjacent = if (direction < 0) i -| 1 else @min(i + 1, row.fragments.len - 1);
            if (adjacent != i and row.fragments[adjacent].left == row.fragments[i].left) {
                if (self.fragmentVisual(current_dl, row, adjacent)) |dest| {
                    const pos = dest.line.xToPosition(.{ .value = target_x });
                    self.cursor.offset = dest.start + pos.byte.value;
                    self.cursor_affinity = pos.affinity;
                    self.cursor.preferred_col = null;
                    self.resetBlink();
                    self.markDirty();
                    return;
                }
            }
        };
        if (target_dl_i < 0) {
            self.cursor.offset = 0;
            self.cursor_affinity = .downstream;
        } else {
            const target_dl: u32 = @intCast(target_dl_i);
            if (target_dl >= self.wrap_map.total_display_lines) {
                self.cursor.offset = self.doc.totalLength();
                self.cursor_affinity = .downstream;
            } else {
                const info = self.wrap_map.displayLineInfo(target_dl, self.doc);
                const seg = safeSegRange(self.doc, info);
                if (self.wrappedRow(target_dl)) |row| {
                    if (self.markdown.?.hitCellLine(self.doc, info.buffer_line, row, self.wrap_map.wrap_width, target_x, if (direction < 0) row.lines - 1 else 0, self.cx_ref.?)) |pos| {
                        self.cursor.offset = pos.byte.value;
                        self.cursor_affinity = pos.affinity;
                    } else |_| {}
                } else if (self.visualLineForSegment(seg.start, seg.end, target_dl)) |target| {
                    const position = target.line.xToPosition(.{ .value = target_x });
                    self.cursor.offset = seg.start + position.byte.value;
                    self.cursor_affinity = position.affinity;
                } else {
                    const full_txt = self.doc.getText();
                    const seg_text = full_txt[seg.start..seg.end];
                    self.cursor.offset = seg.start + self.hitTestInSegmentFallback(seg_text, target_x);
                    self.cursor_affinity = .downstream;
                }
            }
        }
        self.cursor.offset = self.crlfBoundary(self.cursor.offset, .before);
        self.cursor.preferred_col = null;
        self.resetBlink();
        self.markDirty();
    }

    // ===== Undo/Redo =====

    pub fn deinit(self: *TextareaState) void {
        self.ime_preedit.deinit();
        self.ime_pending_commit.deinit();
        var i: u8 = 0;
        while (i < self.undo_count) : (i += 1) {
            self.undo_stack[i].deinit(self.allocator);
        }
        self.undo_count = 0;

        var j: u8 = 0;
        while (j < self.redo_count) : (j += 1) {
            self.redo_stack[j].deinit(self.allocator);
        }
        self.redo_count = 0;
        self.undo_stash.discard(&self.redo_stack, self.allocator);
        self.ime_render_buffer.deinit(self.allocator);
        self.extra_sel_nodes.deinit(self.allocator);
        self.extra_preedit_nodes.deinit(self.allocator);
        if (self.markdown) |*presentation| presentation.deinit();
        self.retained_rows.deinit(self.allocator);
        self.line_images.deinit(self.allocator);
        self.image_rows.deinit(self.allocator);
    }

    fn pushUndoChecked(self: *TextareaState) !void {
        const txt = try self.allocator.dupe(u8, self.doc.getText());
        const entry = UndoEntry{ .text = txt, .cursor_offset = self.cursor.offset, .anchor = self.cursor.anchor };
        const in_txn = self.user_edit.depth > 0;
        if (self.undo_count < 32) {
            self.undo_stack[self.undo_count] = entry;
            self.undo_count += 1;
        } else {
            // Evicted entries in txn stashed first; put back if edit rejected
            if (!(in_txn and self.undo_stash.keepEvicted(self.undo_stack[0]))) self.undo_stack[0].deinit(self.allocator);
            var i: usize = 0;
            while (i < 31) : (i += 1) self.undo_stack[i] = self.undo_stack[i + 1];
            self.undo_stack[31] = entry;
        }
        if (!(in_txn and self.undo_stash.detachRedo(&self.redo_count))) {
            var j: u8 = 0;
            while (j < self.redo_count) : (j += 1) self.redo_stack[j].deinit(self.allocator);
            self.redo_count = 0;
        }
        if (in_txn) self.user_edit.pushes +|= 1;
    }

    pub fn undo(self: *TextareaState) void {
        if (self.read_only or self.writing) return;
        if (self.ime_replacement != null) {
            self.cancelImeComposition();
            return;
        }
        if (self.transactions) |tx| {
            tx.history(tx.context, self, false) catch return;
            return;
        }
        self.restoreHistory(false) catch return;
        if (self.user_edit.depth > 0) self.user_edit.history_op = .undo;
    }

    pub fn redo(self: *TextareaState) void {
        if (self.read_only or self.writing) return;
        if (self.ime_replacement != null) {
            self.cancelImeComposition();
            return;
        }
        if (self.transactions) |tx| {
            tx.history(tx.context, self, true) catch return;
            return;
        }
        self.restoreHistory(true) catch return;
        if (self.user_edit.depth > 0) self.user_edit.history_op = .redo;
    }

    // ===== User edit txn (value binding reconcile in place, binding.zig;
    // semantics see TextInputState.reconcileUserEdit) =====

    pub fn beginUserEdit(self: *TextareaState) void {
        if (self.user_edit.depth == 0) {
            const replacement = self.ime_replacement;
            self.user_edit = .{
                .cursor = if (replacement) |r| r.cursor else self.cursor.offset,
                .anchor = if (replacement) |r| r.anchor else self.cursor.anchor,
            };
        }
        self.user_edit.depth += 1;
    }

    /// Edit done: stash cleared, checkpoint rebuilt from current state (see
    /// TextInputState.settleUserEdit)
    pub fn settleUserEdit(self: *TextareaState) void {
        if (self.user_edit.depth == 0) return;
        self.undo_stash.discard(&self.redo_stack, self.allocator);
        self.user_edit = .{ .depth = self.user_edit.depth, .cursor = self.cursor.offset, .anchor = self.cursor.anchor };
    }

    pub fn endUserEdit(self: *TextareaState) void {
        std.debug.assert(self.user_edit.depth > 0);
        self.user_edit.depth -= 1;
        // Txn ends, edit not rejected: stash freed per original logic
        if (self.user_edit.depth == 0) self.undo_stash.discard(&self.redo_stack, self.allocator);
    }

    /// Reject: doc back to `landed`, selection to pre-edit, undo/redo stacks restored entry by
    /// entry (a rejected undo/redo is reversed). Rewrite: doc becomes `landed`, cursor mapped by
    /// edit_reconcile.zig, joined to this edit's undo unit. Outside a txn degrades to an external
    /// write. On failure the doc is unchanged.
    pub fn reconcileUserEdit(self: *TextareaState, landed: []const u8, rejected: bool) !void {
        if (self.user_edit.depth == 0) return self.applyExternalText(landed);
        const txn = self.user_edit;
        var cursor: usize = undefined;
        var anchor: ?usize = undefined;
        if (rejected) {
            switch (txn.history_op) {
                .undo => self.redo(),
                .redo => self.undo(),
                .none => {},
            }
            cursor = txn.cursor;
            anchor = txn.anchor;
        } else {
            const rewrite = edit_reconcile.Rewrite.diff(self.doc.getText(), landed);
            cursor = rewrite.mapOffset(landed, self.cursor.offset);
            anchor = if (self.cursor.anchor) |a| rewrite.mapOffset(landed, a) else null;
        }
        try self.replaceTextKeepingHistory(landed);
        if (rejected and txn.history_op == .none) {
            // Undo/redo stack entries restored to pre-edit (pop snapshot, put back evicted + redo)
            self.undo_stash.restore(&self.undo_stack, &self.undo_count, &self.redo_stack, &self.redo_count, self.user_edit.pushes, self.allocator);
            self.user_edit.pushes = 0;
        }
        const text = self.doc.getText();
        self.cursor.offset = edit_reconcile.clampOffset(text, cursor);
        self.cursor.anchor = if (anchor) |a| edit_reconcile.clampOffset(text, a) else null;
        if (self.cursor.anchor == self.cursor.offset) self.cursor.anchor = null;
        self.cursor.preferred_col = null;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.markDirty();
        self.resetBlink();
    }

    /// Change doc to `text`, replacing only the single changed region; no undo snapshot, cursor
    /// untouched. On failure the doc is unchanged.
    fn replaceTextKeepingHistory(self: *TextareaState, text: []const u8) !void {
        const old = self.doc.getText();
        if (std.mem.eql(u8, old, text)) return;
        const rewrite = edit_reconcile.Rewrite.diff(old, text);
        var prepared = try self.doc.prepareReplace(rewrite.prefix, rewrite.old_end, text[rewrite.prefix..rewrite.new_end]);
        defer prepared.deinit();
        const first_line = self.doc.offsetToLineCol(rewrite.prefix).line;
        const last_old_line = self.doc.offsetToLineCol(rewrite.old_end).line;
        self.commitText(&prepared, rewrite);
        self.rewrapEdit(first_line, last_old_line, rewrite.new_end);
    }

    fn restoreHistory(self: *TextareaState, redo_direction: bool) !void {
        // Redo slot may reuse: truly free entries detached in txn
        self.undo_stash.settleRedo(&self.redo_stack, self.allocator);
        const source = if (redo_direction) &self.redo_stack else &self.undo_stack;
        const source_count = if (redo_direction) &self.redo_count else &self.undo_count;
        const target = if (redo_direction) &self.undo_stack else &self.redo_stack;
        const target_count = if (redo_direction) &self.undo_count else &self.redo_count;
        if (source_count.* == 0) return;
        const snapshot = &source[source_count.* - 1];
        var prepared = try self.doc.prepareReplace(0, self.doc.totalLength(), snapshot.text orelse "");
        defer prepared.deinit();
        const current_text = try self.allocator.dupe(u8, self.doc.getText());
        const current: UndoEntry = .{ .text = current_text, .cursor_offset = self.cursor.offset, .anchor = self.cursor.anchor };
        if (target_count.* == target.len) {
            target[0].deinit(self.allocator);
            for (0..target.len - 1) |i| target[i] = target[i + 1];
            target_count.* -= 1;
        }
        target[target_count.*] = current;
        target_count.* += 1;
        self.commitText(&prepared, null);
        self.cursor.offset = @min(snapshot.cursor_offset, self.doc.totalLength());
        self.cursor.anchor = if (snapshot.anchor) |anchor| @min(anchor, self.doc.totalLength()) else null;
        self.cursor.preferred_col = null;
        snapshot.deinit(self.allocator);
        source_count.* -= 1;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.wrap_map.rebuildAll(self.doc);
        self.markDirty();
        self.resetBlink();
    }

    // ===== Keyboard =====

    pub fn handleKeyDown(self: *TextareaState, key: KeyCode, modifiers: Modifiers) bool {
        switch (key) {
            .home => {
                if (modifiers.ctrl) self.moveToDocStart(modifiers.shift) else self.moveToLineStart(modifiers.shift);
                return true;
            },
            .end => {
                if (modifiers.ctrl) self.moveToDocEnd(modifiers.shift) else self.moveToLineEnd(modifiers.shift);
                return true;
            },
            .left => {
                if (modifiers.super) self.moveToLineStart(modifiers.shift) else if (modifiers.alt or ((@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux) and modifiers.ctrl)) self.moveWordLeft(modifiers.shift) else self.moveCursorLeft(modifiers.shift);
                return true;
            },
            .right => {
                if (modifiers.super) self.moveToLineEnd(modifiers.shift) else if (modifiers.alt or ((@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux) and modifiers.ctrl)) self.moveWordRight(modifiers.shift) else self.moveCursorRight(modifiers.shift);
                return true;
            },
            .up => {
                if (modifiers.super) self.moveToDocStart(modifiers.shift) else self.moveCursorUp(modifiers.shift);
                return true;
            },
            .down => {
                if (modifiers.super) self.moveToDocEnd(modifiers.shift) else self.moveCursorDown(modifiers.shift);
                return true;
            },
            .delete => {
                if (modifiers.super) self.deleteToLineStart() else if (modifiers.alt or ((@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux) and modifiers.ctrl)) self.deleteWordBackward() else self.deleteBackward();
                return true;
            },
            .forward_delete => {
                if (modifiers.alt or ((@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux) and modifiers.ctrl)) self.deleteWordForward() else self.deleteForward();
                return true;
            },
            .z => {
                if (events_mod.primaryModifier(modifiers)) {
                    if (modifiers.shift) self.redo() else self.undo();
                    return true;
                }
                return false;
            },
            .y => {
                if ((@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux) and modifiers.ctrl) {
                    self.redo();
                    return true;
                }
                return false;
            },
            .a => {
                if (modifiers.super or modifiers.ctrl) {
                    self.selectAll();
                    return true;
                }
                return false;
            },
            .escape => {
                self.cursor.clearSelection();
                self.markDirty();
                return true;
            },
            else => return false,
        }
    }

    // ===== Mouse =====

    pub fn handleMouseDown(self: *TextareaState, x: f32, y: f32, modifiers: Modifiers) void {
        self.drag_pointer = null;
        if (self.imeIsComposing()) self.cancelImeComposition();
        const pos = self.hitTestAt(x, y);
        self.focused = true;

        const click_count = self.registerMouseDownClickCount(x, y);
        if (click_count >= 3) {
            self.selectAll();
            self.suspend_drag_until_mouse_up = true;
            self.is_dragging = false;
            return;
        }
        if (click_count == 2 and !modifiers.shift) {
            self.selectWordAt(pos);
            self.suspend_drag_until_mouse_up = true;
            self.is_dragging = false;
            return;
        }

        self.suspend_drag_until_mouse_up = false;
        if (modifiers.shift) {
            if (self.cursor.anchor == null) self.cursor.anchor = self.cursor.offset;
        } else {
            self.cursor.anchor = pos;
        }
        self.cursor.offset = pos;
        self.is_dragging = true;
        self.resetBlink();
        self.markDirty();
    }

    pub fn handleMouseUp(self: *TextareaState) void {
        self.drag_pointer = null;
        self.is_dragging = false;
        self.suspend_drag_until_mouse_up = false;
    }

    pub fn handleMouseDrag(self: *TextareaState, x: f32, y: f32) void {
        if (self.suspend_drag_until_mouse_up) return;
        self.drag_pointer = .{ .x = x, .y = y, .time_ms = if (self.cx_ref) |cx| cx.frame_time_ms else 0 };
        // Keep selection at the viewport edge; the frame timer advances the
        // scroll offset. Passing the outside y through would jump whole rows.
        const top = self.container_y + self.padding_v;
        const bottom = if (self.input_container_node) |node| self.container_y + node.rectFromWorldOrFallback().h - self.padding_v else y;
        const pos = self.hitTestAt(x, std.math.clamp(y, top, @max(top, bottom - 1)));
        if (pos != self.cursor.offset) {
            self.cursor.offset = pos;
            self.markDirty();
        }
        self.resetBlink();
    }

    pub fn advanceEdgeDrag(self: *TextareaState, time_ms: f64) bool {
        const pointer = if (self.drag_pointer) |*p| p else return false;
        const elapsed = std.math.clamp(time_ms - pointer.time_ms, 0, 100);
        pointer.time_ms = time_ms;
        if (!self.focused or !self.is_dragging or self.suspend_drag_until_mouse_up) return false;
        const vl = self.vl_state orelse return false;
        const node = self.input_container_node orelse return false;
        const top = self.container_y + self.padding_v;
        const bottom = self.container_y + node.rectFromWorldOrFallback().h - self.padding_v;
        const distance = if (pointer.y < top) pointer.y - top else if (pointer.y > bottom) pointer.y - bottom else return false;
        const max_scroll = vl.scroll_state.maxScrollY();
        const scroll = vl.scroll_state.scroll_y;
        if ((distance < 0 and scroll <= 0) or (distance > 0 and scroll >= max_scroll)) return false;
        if (elapsed == 0) return true;
        const speed = 200 + @min(@abs(distance), 200) * 4;
        const step = speed * @as(f32, @floatCast(elapsed / 1000));
        @import("../scroll_area/mod.zig").setScrollY(vl.scroll_state, vl.content_node, scroll + (if (distance < 0) -step else step));
        self.cursor.offset = self.hitTestAt(pointer.x, if (distance < 0) top else @max(top, bottom - 1));
        self.markDirty();
        self.resetBlink();
        return true;
    }

    /// Source offsets covered by the virtualized viewport, including overscan.
    pub fn visibleSourceOffsets(self: *const TextareaState) struct { start: usize, end: usize } {
        const list = self.vl_state orelse return .{ .start = 0, .end = 0 };
        const visible = list.visibleRange();
        const first = self.wrap_map.displayLineInfo(@intCast(visible.start), self.doc).buffer_line;
        const last = self.wrap_map.displayLineInfo(@intCast(visible.end -| 1), self.doc).buffer_line;
        return .{ .start = self.doc.getLineStart(first), .end = self.doc.getLineEnd(last) };
    }

    /// Images must be sorted by line offset, with at most one per line.
    pub fn setLineImages(self: *TextareaState, images: []const LineImage) !bool {
        if (self.line_images.items.len == images.len) {
            for (self.line_images.items, images) |previous, image| {
                if (!std.meta.eql(previous, image)) break;
            } else {
                self.image_revision = self.doc.revision;
                return false;
            }
        }
        try self.line_images.ensureTotalCapacity(self.allocator, images.len);
        try self.image_rows.resize(self.allocator, images.len);
        self.line_images.clearRetainingCapacity();
        self.line_images.appendSliceAssumeCapacity(images);
        @memset(self.image_rows.items, std.math.maxInt(u32));
        self.image_revision = self.doc.revision;
        self.images_changed = true;
        if (self.input_container_node) |node| node.markLayoutDirty();
        return true;
    }

    fn syncImageRows(self: *TextareaState) bool {
        var changed = self.images_changed;
        self.images_changed = false;
        if (self.image_revision != self.doc.revision) {
            changed = changed or self.image_rows.items.len > 0;
            self.image_rows.clearRetainingCapacity();
            self.line_images.clearRetainingCapacity();
            return changed;
        }
        for (self.line_images.items, self.image_rows.items) |image, *row| {
            const line = self.doc.offsetToLineCol(image.offset).line;
            const next = self.wrap_map.bufferToDisplay(line, 0).display_line;
            changed = changed or row.* != next;
            row.* = next;
        }
        return changed;
    }

    fn imageAtRow(self: *const TextareaState, row: usize) ?LineImage {
        if (self.image_revision != self.doc.revision) return null;
        const index = std.sort.lowerBound(u32, self.image_rows.items, row, struct {
            fn compare(target: usize, item: u32) std.math.Order {
                return std.math.order(target, @as(usize, item));
            }
        }.compare);
        if (index == self.image_rows.items.len or self.image_rows.items[index] != row) return null;
        return self.line_images.items[index];
    }

    fn imageHeight(self: *const TextareaState, row: usize) f32 {
        return if (self.imageAtRow(row)) |image| image.height else 0;
    }

    const InlineRow = struct {
        item: Projection.Inline,
        index: usize,
        geometry: Projection.InlineGeometry.Row,

        fn editPoint(self: InlineRow, x: f32, y: f32) ?Projection.InlineGeometry.Hit {
            return self.item.plan.hit(x, self.geometry.top + y);
        }
    };

    fn inlineAtRow(self: *const TextareaState, row: usize) ?InlineRow {
        if (row >= self.wrap_map.displayLineCount()) return null;
        const p = if (self.markdown) |*presentation| presentation else return null;
        const ref = self.wrap_map.displayLineInfo(@intCast(row), self.doc);
        const item = p.inlineForLine(self.doc, ref.buffer_line, self.wrap_map.wrap_width) orelse return null;
        if (ref.wrap_index >= item.plan.rows.len) return null;
        const geometry = item.plan.rows[ref.wrap_index];
        const source = safeSegRange(self.doc, ref);
        if (source.start != item.plan.key.line_start + geometry.source.start or source.end != item.plan.key.line_start + geometry.source.end)
            return null;
        return .{ .item = item, .index = ref.wrap_index, .geometry = geometry };
    }

    fn visualTextHeight(self: *const TextareaState, row: u32) f32 {
        if (self.inlineAtRow(row)) |value| return value.geometry.height;
        return self.rowDecoration(row).line_height orelse self.line_height;
    }

    fn rowTextOffsetX(self: *const TextareaState, row: usize) f32 {
        return self.rowDecoration(row).inset_left;
    }

    fn rowDecoration(self: *const TextareaState, row: usize) Projection.Decoration {
        const present = if (self.markdown) |*p| p else return .{};
        if (row >= self.wrap_map.displayLineCount()) return .{};
        const info = self.wrap_map.displayLineInfo(@intCast(row), self.doc);
        if (present.provider) |provider| if (provider.ready) |ready| if (!ready(provider.context, self.doc.revision)) {
            if (self.vl_state) |list| for (list.pool_bindings, list.pool_nodes) |binding, node| {
                if (binding == row) if (self.retained_rows.get(node)) |prior| {
                    if (prior.source_start == self.doc.getLineStart(info.buffer_line)) return prior.paint.decoration;
                };
            };
        };
        var result = present.decoration(self.doc, info.buffer_line);
        if (info.wrap_index != 0) {
            result.before = 0;
            result.radius_top = 0;
            result.inset_left += result.hanging_indent;
        }
        if (safeSegRange(self.doc, info).end != self.doc.getLineEnd(info.buffer_line)) {
            result.after = 0;
            result.border_bottom_width = 0;
            result.radius_bottom = 0;
        }
        return result;
    }

    fn blockAtRow(self: *const TextareaState, row: usize) ?live_markdown.Presentation.BlockRow {
        if (row >= self.wrap_map.displayLineCount()) return null;
        const p = if (self.markdown) |*presentation| presentation else return null;
        const info = self.wrap_map.displayLineInfo(@intCast(row), self.doc);
        return p.blockRow(self.doc, info.buffer_line, self.wrap_map.wrap_width);
    }

    fn inlineObjectFrame(self: *const TextareaState, row: u32, start: usize, end: usize, scroll_y: f32) ?core_ui.A11yRect {
        const inline_row = self.inlineAtRow(row) orelse return null;
        const plan = inline_row.item.plan;
        const g = inline_row.geometry;
        for (plan.placements[g.placements.start..g.placements.end]) |p| {
            if (p.body != .object or start < plan.key.line_start + p.source.start or end > plan.key.line_start + p.source.end) continue;
            return .{
                .x = self.container_x + self.padding_h + p.rect.x,
                .y = self.container_y + self.padding_v + self.textTop(row) + p.rect.y - g.top - scroll_y,
                .width = p.rect.width,
                .height = p.rect.height,
            };
        }
        return null;
    }

    fn blockOriginX(self: *const TextareaState, block: Projection.Block) f32 {
        return (self.wrap_map.wrap_width - block.width) * 0.5;
    }

    fn blockFrame(self: *const TextareaState, block: Projection.Block, scroll_y: f32) core_ui.A11yRect {
        const row = self.wrap_map.bufferToDisplay(block.first_line, 0).display_line;
        return .{
            .x = self.container_x + self.padding_h + self.blockOriginX(block),
            .y = self.container_y + self.padding_v + self.textTop(row) + live_markdown.Presentation.block_padding - scroll_y,
            .width = block.width,
            .height = block.height,
        };
    }

    fn rowHeight(row: usize, raw: ?*anyopaque) f32 {
        const self: *TextareaState = @ptrCast(@alignCast(raw.?));
        const decoration = self.rowDecoration(row);
        if (decoration.hidden) return 0;
        if (self.inlineAtRow(row)) |inline_row| return inline_row.geometry.height;
        if (self.blockAtRow(row)) |block_row| {
            return if (block_row.is_body) block_row.block.height + 2 * live_markdown.Presentation.block_padding else 1;
        }
        if (self.markdown) |*present| {
            if (row < self.wrap_map.displayLineCount() and present.separator(self.doc, self.wrap_map.displayLineInfo(@intCast(row), self.doc).buffer_line)) {
                return 1 + decoration.before + decoration.after;
            }
        }
        const count = if (decoration.wrap_cells) if (self.wrappedRow(@intCast(row))) |table| table.lines else @as(usize, 1) else 1;
        return (decoration.line_height orelse self.line_height) * @as(f32, @floatFromInt(count)) + self.imageHeight(row) + decoration.before + decoration.after;
    }

    fn textTop(self: *const TextareaState, row: u32) f32 {
        if (self.vl_state) |list| return list.offsetOf(row) + self.imageHeight(row) + self.rowDecoration(row).before;
        return @as(f32, @floatFromInt(row)) * self.line_height;
    }

    fn rowAtY(self: *const TextareaState, y: f32) usize {
        if (self.vl_state) |list| if (list.measured) |ledger| return ledger.range(y, 1).start;
        return @intFromFloat(@floor(@max(0, y) / @max(self.line_height, 1)));
    }

    fn scrollTextRow(self: *TextareaState, list: *VirtualListState, row: u32, byte: usize, alignment: @import("../scroll_area/mod.zig").ScrollAlign) void {
        if (self.blockAtRow(row)) |b| {
            const first = self.wrap_map.bufferToDisplay(b.block.first_line, 0).display_line;
            @import("../scroll_area/mod.zig").scrollRectIntoView(list.scroll_state, list.content_node, self.textTop(first), b.block.height + 2 * live_markdown.Presentation.block_padding, alignment);
            return;
        }
        const y = if (self.wrappedRow(row)) |table| blk: {
            const i = table.partAt(byte, self.cursor_affinity) orelse break :blk @as(f32, 0);
            break :blk self.sublineY(row, table.fragments[i].subline);
        } else 0;
        @import("../scroll_area/mod.zig").scrollRectIntoView(list.scroll_state, list.content_node, self.textTop(row) + y, self.visualTextHeight(row), alignment);
    }

    // ===== Hit test =====

    pub fn hitTestAt(self: *TextareaState, global_x: f32, global_y: f32) usize {
        return self.crlfBoundary(self.hitTestRawAt(global_x, global_y), .before);
    }

    fn hitTestRawAt(self: *TextareaState, global_x: f32, global_y: f32) usize {
        const target_x = @max(0, global_x - self.container_x - self.padding_h);
        const vl_scroll_y: f32 = if (self.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
        const local_y = @max(0, global_y - self.container_y - self.padding_v + vl_scroll_y);
        const target_row = self.rowAtY(local_y);

        const dl: u32 = @intCast(@min(target_row, if (self.wrap_map.total_display_lines > 0) self.wrap_map.total_display_lines - 1 else 0));
        const info = self.wrap_map.displayLineInfo(dl, self.doc);
        const seg = safeSegRange(self.doc, info);
        self.preferred_visual_x = null;
        if (self.inlineAtRow(dl)) |inline_row| {
            if (inline_row.editPoint(target_x, local_y - self.textTop(dl))) |hit| {
                self.cursor_affinity = hit.caret.affinity;
                return inline_row.item.plan.key.line_start + (hit.edit_at orelse hit.caret.byte.value);
            }
        }
        if (self.blockAtRow(dl)) |block_row| {
            self.cursor_affinity = .downstream;
            return block_row.block.edit_at;
        }
        if (self.markdown) |*p| if (self.cx_ref) |cx| {
            if (p.cells(self.doc, info.buffer_line, self.wrap_map.wrap_width) catch null) |cells| {
                const line: usize = if (cells.lines == 1) 0 else @intFromFloat(@floor(@max(0, local_y - self.textTop(dl)) / @max(1, self.visualTextHeight(dl))));
                if (p.hitCellLine(self.doc, info.buffer_line, cells, self.wrap_map.wrap_width, target_x, line, cx)) |pos| {
                    self.cursor_affinity = pos.affinity;
                    return pos.byte.value;
                } else |_| {}
            }
        };
        const text_x = @max(0, target_x - self.rowTextOffsetX(dl));
        if (self.visualLineForSegment(seg.start, seg.end, dl)) |geometry| {
            const position = geometry.line.xToPosition(.{ .value = text_x });
            self.cursor_affinity = position.affinity;
            return seg.start + position.byte.value;
        }
        self.cursor_affinity = .downstream;
        const txt = self.doc.getText();
        return seg.start + self.hitTestInSegmentFallback(txt[seg.start..seg.end], text_x);
    }

    // ===== IME =====

    /// Shift one structure without moving the rest of the document or changing
    /// the source selection. Positive distance reveals the right side.
    pub fn panRow(self: *TextareaState, source_line: usize, distance: f32) bool {
        if (source_line >= self.doc.lineCount()) return false;
        const p = if (self.markdown) |*v| v else return false;
        const row = (p.cells(self.doc, source_line, self.wrap_map.wrap_width) catch null) orelse return false;
        if (!p.shift(self.doc, source_line, row, self.wrap_map.wrap_width, distance)) return false;
        self.row_pan_changed = true;
        self.markPaintDirty();
        return true;
    }

    pub fn hasImePreedit(self: *const TextareaState) bool {
        return self.ime_preedit_len > 0;
    }
    pub fn imeIsComposing(self: *const TextareaState) bool {
        return self.ime_phase == .composing;
    }

    pub fn preeditText(self: *const TextareaState) []const u8 {
        return self.ime_preedit.text();
    }

    pub fn handleImePreedit(self: *TextareaState, text: []const u8, cursor_offset: u32) void {
        self.handleImePreeditChecked(text, cursor_offset) catch return;
    }

    pub fn handleImePreeditChecked(self: *TextareaState, text: []const u8, cursor_offset: u32) !void {
        if (self.read_only) return error.ReadOnly;
        if (text.len == 0) {
            if (self.ime_phase == .composing) self.cancelImeComposition() else self.clearImePreedit();
            return;
        }
        const candidate = try ImeText.init(self.allocator, text);
        self.publishImePreedit(candidate, cursor_offset);
    }

    fn publishImePreedit(self: *TextareaState, candidate: ImeText, cursor_offset: u32) void {
        self.ime_preedit.deinit();
        self.ime_preedit = candidate;
        self.ime_preedit_len = candidate.len;
        self.ime_cursor_visible = true;
        self.ime_selection_end = null;
        self.ime_cursor_utf8_offset = text_coordinates.clampByteOffset(self.preeditText(), .{ .value = cursor_offset }, .forward).value;
        if (self.cursor.anchor == self.cursor.offset) self.cursor.anchor = null;
        self.cursor_affinity = .downstream;
        self.preferred_visual_x = null;
        self.ime_phase = .composing;
        self.ime_pending_commit.deinit();
        self.markDirty();
        self.resetBlink();
    }

    fn applyImeReplacementRange(self: *TextareaState, start_raw: u32, end_raw: u32) bool {
        if (start_raw == events_mod.ime_no_replacement or end_raw == events_mod.ime_no_replacement or start_raw > end_raw or end_raw > self.doc.totalLength()) return false;
        const text = self.getText();
        const start = text_coordinates.clampByteOffset(text, .{ .value = start_raw }, .backward).value;
        const end = if (start_raw == end_raw) start else text_coordinates.clampByteOffset(text, .{ .value = end_raw }, .forward).value;
        self.cursor.offset = start;
        self.cursor.anchor = if (start == end) null else end;
        return true;
    }

    pub fn handleImePreeditReplace(self: *TextareaState, text: []const u8, cursor_offset: u32, start_raw: u32, end_raw: u32) void {
        self.handleImePreeditReplaceChecked(text, cursor_offset, start_raw, end_raw) catch return;
    }

    pub fn handleImePreeditReplaceChecked(self: *TextareaState, text: []const u8, cursor_offset: u32, start_raw: u32, end_raw: u32) !void {
        if (self.read_only) return error.ReadOnly;
        if (text.len == 0) {
            try self.handleImePreeditChecked(text, cursor_offset);
            return;
        }
        const candidate = try ImeText.init(self.allocator, text);
        if (text.len > 0) {
            const original = self.cursor;
            if (self.applyImeReplacementRange(start_raw, end_raw)) {
                var replacement = self.ime_replacement orelse ImeReplacement{ .start = self.cursor.offset, .end = self.cursor.anchor orelse self.cursor.offset, .cursor = original.offset, .anchor = original.anchor };
                replacement.start = self.cursor.offset;
                replacement.end = self.cursor.anchor orelse self.cursor.offset;
                self.ime_replacement = replacement;
            }
        }
        self.publishImePreedit(candidate, cursor_offset);
    }

    pub fn handleImeCommitReplaceChecked(self: *TextareaState, text: []const u8, start_raw: u32, end_raw: u32) !void {
        if (self.read_only) return error.ReadOnly;
        const original = self.cursor;
        errdefer self.cursor = original;
        const prev = self.before_override;
        self.before_override = self.beforeSelection();
        defer self.before_override = prev;
        const applied = self.applyImeReplacementRange(start_raw, end_raw);
        if (applied and text.len == 0) try self.insertTextChecked("");
        try self.handleImeCommitChecked(text);
    }

    pub fn handleImeCommit(self: *TextareaState, text: []const u8) void {
        self.handleImeCommitChecked(text) catch return;
    }

    pub fn handleImeCommitChecked(self: *TextareaState, text: []const u8) !void {
        var candidate = try ImeText.init(self.allocator, text);
        defer candidate.deinit();
        if (text.len > 0 or self.ime_replacement != null) try self.insertTextChecked(candidate.text());
        self.clearImePreedit();
        self.ime_pending_commit.deinit();
        self.ime_pending_commit = candidate;
        candidate = .{};
        self.ime_phase = if (text.len > 0) .commit_pending_end else .idle;
        self.ime_selection_highlight = false;
    }

    pub fn handleImeFallbackTextInput(self: *TextareaState, text: []const u8) void {
        self.handleImeCommit(text);
    }

    pub fn endImePendingCommit(self: *TextareaState) void {
        self.ime_pending_commit.deinit();
        if (self.ime_phase == .commit_pending_end) self.ime_phase = .idle;
    }

    pub fn consumeImePostCommitDuplicate(self: *TextareaState, text: []const u8) bool {
        if (self.ime_phase != .commit_pending_end) return false;
        const duplicate = text.len > 0 and std.mem.eql(u8, self.ime_pending_commit.text(), text);
        self.endImePendingCommit();
        self.ime_selection_highlight = false;
        return duplicate;
    }

    /// Composition abandoned: notify value binding to apply deferred external writes
    pub fn cancelImeComposition(self: *TextareaState) void {
        self.endImeComposition(true);
    }

    /// Composition superseded by single full write (external full replace / AX write): end
    /// composition
    /// without on_ime_cancelled, else deferred value overwrites just-written content (semantics
    /// same
    /// as TextInputState.supersedeImeComposition)
    fn supersedeImeComposition(self: *TextareaState) void {
        self.endImeComposition(false);
    }

    fn endImeComposition(self: *TextareaState, notify: bool) void {
        const was_composing = self.ime_phase == .composing;
        defer if (was_composing and notify) {
            if (self.on_ime_cancelled) |h| h.invoke();
        };
        if (self.ime_replacement) |replacement| {
            self.cursor.offset = @min(replacement.cursor, self.doc.totalLength());
            self.cursor.anchor = if (replacement.anchor) |anchor| @min(anchor, self.doc.totalLength()) else null;
        }
        self.clearImePreedit();
        self.ime_phase = .idle;
        self.ime_pending_commit.deinit();
        self.ime_selection_highlight = false;
    }

    pub fn markImeSelectionHighlight(self: *TextareaState) void {
        if (self.imeIsComposing()) {
            self.ime_selection_highlight = true;
            self.markDirty();
        }
    }

    pub fn setImeAttributes(self: *TextareaState, visible: bool, end: ?u32) void {
        self.ime_cursor_visible = visible;
        self.ime_selection_end = if (end) |value| text_coordinates.clampByteOffset(self.preeditText(), .{ .value = value }, .forward).value else null;
    }
    pub fn handleImeDeleteSurrounding(self: *TextareaState, before: u32, after: u32) !void {
        if (self.read_only) return error.ReadOnly;
        const caret = self.cursor.offset;
        const anchor = self.cursor.anchor;
        const range = @import("../../core/text_input_protocol.zig").deletion(self.getText(), caret, anchor orelse caret, before, after) orelse return;
        var selected = try ImeText.init(self.allocator, self.getText()[range.selection_start..range.selection_end]);
        defer selected.deinit();
        const override = self.after_override;
        self.after_override = .{ .anchor = (anchor orelse caret) - before, .head = caret - before };
        defer self.after_override = override;
        try self.handleImeCommitReplaceChecked(selected.text(), @intCast(range.start), @intCast(range.end));
        self.cursor.offset = caret - before;
        self.cursor.anchor = if (anchor) |value| value - before else null;
    }

    fn effectiveImeCursorOffset(self: *const TextareaState) usize {
        if (self.ime_selection_end != null) return self.ime_cursor_utf8_offset;
        return editable_block.effectiveImeCursorOffset(self.ime_preedit_len, self.ime_cursor_utf8_offset, self.ime_selection_highlight);
    }

    fn clearImePreedit(self: *TextareaState) void {
        self.ime_cursor_visible = true;
        self.ime_selection_end = null;
        self.ime_preedit.deinit();
        self.ime_replacement = null;
        if (self.ime_preedit_len > 0) {
            self.ime_preedit_len = 0;
            self.ime_cursor_utf8_offset = 0;
            self.markDirty();
            self.resetBlink();
        } else {
            self.ime_preedit_len = 0;
            self.ime_cursor_utf8_offset = 0;
        }
    }

    fn imeInsertOffsetForSegment(self: *const TextareaState, buffer_line: usize, seg_start: usize, seg_end: usize) ?usize {
        if (!self.hasImePreedit()) return null;
        const cursor = self.cursor.offset;
        if (cursor < seg_start) return null;
        if (cursor < seg_end) return cursor - seg_start;
        if (cursor == seg_end) {
            const line_end = self.doc.getLineEnd(buffer_line);
            if (cursor == line_end) return seg_end - seg_start;
        }
        return null;
    }

    fn composeSegmentWithIme(self: *TextareaState, seg_text: []const u8, insert_offset: usize) []const u8 {
        return self.composeSegmentWithImeChecked(seg_text, insert_offset) catch seg_text;
    }

    fn composeSegmentWithImeChecked(self: *TextareaState, seg_text: []const u8, insert_offset: usize) ![]const u8 {
        const required = std.math.add(usize, seg_text.len, self.ime_preedit_len) catch return error.OutOfMemory;
        try self.ime_render_buffer.ensureTotalCapacity(self.allocator, required);
        self.ime_render_buffer.items.len = required;
        if (self.ime_replacement) |replacement| return replacement.compose(seg_text, self.cursor.offset -| insert_offset, self.preeditText(), true, self.ime_render_buffer.items);
        return editable_block.composePreeditIntoBuffer(seg_text, insert_offset, self.preeditText(), self.ime_render_buffer.items);
    }

    const ImeVisualGeometry = struct {
        line: text_coordinates.VisualLine,
        insert_offset: usize,
        x: f32 = 0,
    };

    const RichPreedit = struct { segment: live_markdown.Segment, insert: usize };

    fn composeProjectedPreedit(self: *TextareaState, projected: live_markdown.Segment, a: Allocator, lower: usize) !?RichPreedit {
        var upper = lower;
        if (self.ime_replacement) |replacement| {
            // visibleCells has already checked the entire source cell.
            // Keep the mark on its first visual line; the following
            // fragments elide only their share of the replacement.
            if (replacement.start != lower) return null;
            upper = @min(replacement.end, projected.source_end);
        }
        const composed = try projected.withPreedit(a, lower, upper, self.preeditText());
        return .{ .segment = composed.segment, .insert = composed.insert };
    }

    fn cellPreedit(self: *TextareaState, a: Allocator, segment: live_markdown.Segment) !?RichPreedit {
        const lower = self.cursor.offset;
        if (!self.hasImePreedit() or lower < segment.source_start or lower > segment.source_end) return null;
        return self.composeProjectedPreedit(segment, a, lower);
    }

    fn cellPreeditOrigin(self: *TextareaState, rich: RichPreedit, line: text_coordinates.VisualLine, origin: f32, left: f32, right: f32) f32 {
        const target: text_coordinates.TextPosition = .{
            .byte = .{ .value = rich.insert + self.effectiveImeCursorOffset() },
            .affinity = .downstream,
        };
        const stop = (line.positionToCaret(target) catch null) orelse return origin;
        const x = origin + stop.x.value;
        if (right - left <= 4) return origin;
        return origin + std.math.clamp(x, left + 2, right - 2) - x;
    }

    fn richPreedit(self: *TextareaState, a: Allocator, row: usize, start: usize, end: usize, insert: usize) !?RichPreedit {
        const presentation = if (self.markdown) |*value| value else return null;
        const projected = try presentation.segment(a, self.doc, row, start, end) orelse return null;
        const lower = start + insert;
        const upper = if (self.ime_replacement) |replacement| @min(replacement.end, end) else lower;
        const composed = try projected.withPreedit(a, lower, upper, self.preeditText());
        return .{ .segment = composed.segment, .insert = composed.insert };
    }

    fn imeVisualGeometry(self: *TextareaState, geometry: VisualSegment) ?ImeVisualGeometry {
        if (!self.hasImePreedit()) return null;
        const info = self.wrap_map.displayLineInfo(geometry.display_line, self.doc);
        const insert = if (geometry.fragment != null) self.cursor.offset - geometry.start else self.imeInsertOffsetForSegment(info.buffer_line, geometry.start, geometry.end) orelse return null;
        const cx = self.cx_ref orelse return null;
        if (self.markdown) |*presentation| {
            const arena = presentation.geometry.allocator();
            if (geometry.viewport != null) {
                const width = self.wrap_map.wrap_width;
                if (presentation.cells(self.doc, info.buffer_line, width) catch null) |row| {
                    const vp = presentation.viewOf(self.doc, info.buffer_line, row, width);
                    for (row.parts(), 0..) |cell, i| {
                        if (geometry.fragment) |part| if (part != i) continue;
                        const rich = (self.cellPreedit(arena, presentation.cellSegment(self.doc, cell)) catch return null) orelse continue;
                        const line = rich.segment.markedVisualLine(cx, arena) catch return null;
                        const origin = presentation.textOrigin(self.doc, cell, vp);
                        const left = @max(0, cell.left - vp.x);
                        const right = @min(width, cell.left + cell.width - vp.x);
                        return .{ .line = line, .insert_offset = rich.insert, .x = self.cellPreeditOrigin(rich, line, origin, left, right) };
                    }
                }
            }
            if (self.richPreedit(arena, info.buffer_line, geometry.start, geometry.end, insert) catch null) |rich| {
                const line = rich.segment.markedVisualLine(cx, arena) catch return null;
                return .{ .line = line, .insert_offset = rich.insert };
            }
        }
        const text = self.doc.getText();
        const composed = self.composeSegmentWithImeChecked(text[geometry.start..geometry.end], insert) catch return null;
        // OOM in the dynamic composition path returns the unmodified segment;
        // never fabricate preedit offsets outside that source.
        const removed = if (self.ime_replacement) |replacement| replacement.removedInSegment(geometry.start, geometry.end - geometry.start) else 0;
        if (composed.len < geometry.end - geometry.start - removed + self.ime_preedit_len) return null;
        const line = cx.text.visualLine(.{
            .text = composed,
            .font_family = "system",
            .font_size = self.font_size,
            .font_weight = self.font_weight,
        }) catch return null;
        return .{ .line = line, .insert_offset = insert };
    }

    // ===== Blink =====

    pub fn resetBlink(self: *TextareaState) void {
        self.blink.reset(self.io);
    }

    pub fn blinkVisible(self: *TextareaState, now: @import("zenit_time").Instant) bool {
        return self.blink.visible(now);
    }

    fn nextBlinkDelayNs(self: *const TextareaState, now: @import("zenit_time").Instant) u64 {
        return self.blink.nextDelayNs(now);
    }

    // ===== Helpers =====

    fn markDirty(self: *TextareaState) void {
        self.dirty = true;
        self.markPaintDirty();
    }

    fn markPaintDirty(self: *TextareaState) void {
        // cx.render() zero-dirty fast-path skips textareaBeforeRender -> state.dirty never read +
        // VirtualList doesn't refresh -> visual text unchanged (same as password bug before).
        // Mark container layout dirty to fail fast-path.
        if (self.input_container_node) |n| n.markLayoutDirty();
        if (self.cursor_node) |n| n.markRenderDirty();
        if (self.selection_node) |n| n.markRenderDirty();
        if (self.preedit_underline_node) |n| n.markRenderDirty();
    }

    /// An asynchronous parser result or presentation mode changed. Keep native
    /// scroll/focus/selection/IME, invalidate previously derived layout only.
    pub fn invalidateProjection(self: *TextareaState) void {
        self.invalidateProjectionRange(0, self.doc.lineCount());
    }

    /// The producer may know a smaller semantically affected source line
    /// range. Use full invalidation when the grammar/context change is global.
    pub fn invalidateProjectionRange(self: *TextareaState, first: usize, end: usize) void {
        if (first >= end or first >= self.doc.lineCount()) return;
        const p = if (self.markdown) |*v| v else return;
        p.cached_key = null;
        p.row_key = null;
        if (p.provider) |provider| if (provider.is_separator != null or provider.blocks != null or provider.inlines != null) {
            self.structure_changed = true;
        };
        // Keep existing heights until exact wrapping is ready. Parsed layout
        // can arrive asynchronously; invalidation must not reproject the
        // entire document synchronously on the input thread.
        for (first..@min(end, self.doc.lineCount())) |row| self.wrap_map.markInterpolated(row);
        self.markDirty();
    }

    fn deferFullWrap(self: *const TextareaState) bool {
        return if (self.markdown) |p| p.provider != null and (self.doc.lineCount() > 256 or self.doc.totalLength() > 64 * 1024) else false;
    }

    pub fn setReadOnly(self: *TextareaState, yes: bool) void {
        if (self.read_only == yes) return;
        self.read_only = yes;
        if (yes) self.cancelImeComposition();
        if (self.input_container_node) |node| {
            if (node.behavior.interaction.a11y) |*a11y| a11y.readonly = yes;
            node.behavior.interaction.text_input_client = if (yes or self.disabled) null else textareaLiveClient(self);
        }
        self.markDirty();
    }

    pub fn setMarkdownOptions(self: *TextareaState, options: MarkdownOptions) void {
        const presentation = if (self.markdown) |*value| value else return;
        if (std.meta.eql(presentation.options, options)) return;
        const size_changed = self.font_size != options.base_font_size;
        presentation.options = options;
        presentation.row_key = null;
        presentation.cached_key = null;
        self.retained_rows.clearRetainingCapacity();
        self.font_size = options.base_font_size;
        if (size_changed) self.char_width = self.measureSlice("M");
        self.markDirty();
    }

    fn syncMarkdown(self: *TextareaState) void {
        const presentation = if (self.markdown) |*value| value else return;
        const caret = if (self.focused) self.doc.offsetToLineCol(self.cursor.offset).line else null;
        const anchor = if (self.focused) if (self.cursor.anchor) |byte| self.doc.offsetToLineCol(byte).line else null else null;
        const composing: @TypeOf(presentation.composing) = if (self.ime_replacement) |replacement| .{
            .start = self.doc.offsetToLineCol(@min(replacement.start, replacement.end)).line,
            .end = self.doc.offsetToLineCol(@max(replacement.start, replacement.end)).line,
        } else if (self.hasImePreedit()) .{
            .start = self.doc.offsetToLineCol(self.cursor.offset).line,
            .end = self.doc.offsetToLineCol(self.cursor.offset).line,
        } else null;
        const head: ?usize = if (self.focused) self.cursor.offset else null;
        const tail: ?usize = if (self.focused) self.cursor.anchor else null;
        const participants = [_]?usize{ presentation.caret_line, presentation.anchor_line, caret, anchor };
        var previous_hidden: [4]bool = @splat(false);
        var previous_decoration: [4]Projection.Decoration = @splat(.{});
        if (presentation.provider) |provider| if (provider.is_separator != null) {
            for (participants, 0..) |item, i| if (item) |line| {
                previous_hidden[i] = presentation.separator(self.doc, line);
            };
        };
        if (presentation.provider) |provider| if (provider.decoration != null) {
            for (participants, 0..) |item, i| if (item) |line| {
                previous_decoration[i] = presentation.decoration(self.doc, line);
            };
        };
        const moved = presentation.provider != null and (head != presentation.caret or tail != presentation.anchor);
        if (moved or !std.meta.eql(presentation.composing, composing)) {
            for (presentation.inlines(self.doc.revision, self.wrap_map.wrap_width)) |inline_item| {
                const was_raw = live_markdown.Presentation.inlineIsOpen(inline_item, presentation.caret, presentation.anchor, presentation.composing);
                const now_raw = live_markdown.Presentation.inlineIsOpen(inline_item, head, tail, composing);
                if (was_raw == now_raw or inline_item.line >= self.doc.lineCount()) continue;
                self.wrap_map.markInterpolated(inline_item.line);
                self.structure_changed = true;
            }
            for (presentation.blocks(self.doc.revision)) |block| {
                const was_open = live_markdown.Presentation.blockIsOpen(block, presentation.caret, presentation.anchor, presentation.composing);
                const is_open = live_markdown.Presentation.blockIsOpen(block, head, tail, composing);
                if (was_open == is_open or block.first_line >= block.end_line or block.end_line > self.doc.lineCount() or block.end_line - block.first_line > 128) continue;
                for (block.first_line..block.end_line) |line| self.wrap_map.markInterpolated(line);
                self.structure_changed = true;
            }
        }
        if (moved) {
            presentation.caret = head;
            presentation.anchor = tail;
            presentation.cached_key = null;
        }
        if (moved or caret != presentation.caret_line or anchor != presentation.anchor_line) {
            for ([_]?usize{ presentation.caret_line, presentation.anchor_line, caret, anchor }) |maybe| {
                if (maybe) |line| self.wrap_map.markInterpolated(line);
            }
            presentation.caret_line = caret;
            presentation.anchor_line = anchor;
            self.dirty = true;
        }
        if (!std.meta.eql(presentation.composing, composing)) {
            if (presentation.composing) |range| for (range.start..range.end + 1) |line| self.wrap_map.markInterpolated(line);
            if (composing) |range| for (range.start..range.end + 1) |line| self.wrap_map.markInterpolated(line);
            presentation.composing = composing;
            self.dirty = true;
        }
        if (presentation.provider) |provider| if (provider.is_separator != null) {
            for (participants, 0..) |item, i| if (item) |line| {
                if (previous_hidden[i] != presentation.separator(self.doc, line)) self.structure_changed = true;
            };
        };
        if (presentation.provider) |provider| if (provider.decoration != null) {
            for (participants, 0..) |item, i| if (item) |line| {
                if ((moved and previous_decoration[i].wrap_cells) or !std.meta.eql(previous_decoration[i], presentation.decoration(self.doc, line))) self.structure_changed = true;
            };
        };
        presentation.refreshCode(self.doc) catch return;
        if (head) |h| if (caret) |line| if (self.cx_ref) |cx| {
            if (presentation.cells(self.doc, line, self.wrap_map.wrap_width) catch null) |row| {
                if (presentation.follow(self.doc, line, row, self.wrap_map.wrap_width, h, cx)) self.dirty = true;
            }
        };
        if (presentation.code_changed) {
            presentation.code_changed = false;
            self.wrap_map.rebuildAll(self.doc);
            self.dirty = true;
        }
    }

    fn cursorDisplayPoint(self: *const TextareaState) DisplayPoint {
        const lc = self.doc.offsetToLineCol(self.cursor.offset);
        return self.wrap_map.bufferToDisplay(lc.line, lc.col);
    }

    /// Compute text width with real measure function (pixel)
    fn measureSlice(self: *const TextareaState, text: []const u8) f32 {
        if (text.len == 0) return 0;
        if (self.cx_ref) |cx| {
            return cx.text.measureTextWidth(text, self.font_size, self.font_weight, false);
        }
        if (self.measure_fn) |mfn| return mfn(text.ptr, text.len, self.font_size, self.font_weight, false);
        return text_layout.measureTextWidthByFontKind(text, self.font_size, self.font_weight, false, false);
    }

    /// Measure text[0..byte_end] width
    fn measurePrefix(self: *const TextareaState, text: []const u8, byte_end: usize) f32 {
        return self.measureSlice(text[0..@min(byte_end, text.len)]);
    }

    /// Provider-error fallback. It has no fixed boundary buffer and still
    /// returns only extended-grapheme boundaries.
    fn hitTestInSegmentFallback(self: *const TextareaState, text: []const u8, target_x: f32) usize {
        return text_utils.utf8ByteOffsetForMeasuredXCx(null, text, target_x, self.char_width, self.font_size, self.font_weight);
    }

    fn registerMouseDownClickCount(self: *TextareaState, x: f32, y: f32) u8 {
        const dx = x - self.last_mouse_down_pos[0];
        const dy = y - self.last_mouse_down_pos[1];
        const dist_sq = dx * dx + dy * dy;
        var is_multi = false;
        const now_i = @import("zenit_time").Instant.now(self.io) catch null;
        if (now_i) |now| {
            if (self.last_mouse_down_instant) |last| {
                is_multi = text_utils.safeElapsedNs(now, last) < events_mod.multi_click_interval_ns and dist_sq < events_mod.multi_click_slop_sq;
            }
            self.last_mouse_down_instant = now;
        } else self.last_mouse_down_instant = null;
        self.last_mouse_down_pos = .{ x, y };
        if (is_multi) self.consecutive_mouse_downs +|= 1 else self.consecutive_mouse_downs = 1;
        return self.consecutive_mouse_downs;
    }
};

// ============================================================================
// Helper functions
// ============================================================================

fn safeSegRange(doc: *const TextareaDocument, info: DisplayLineInfo) struct { start: usize, end: usize } {
    const ls = doc.getLineStart(info.buffer_line);
    const le = doc.getLineEnd(info.buffer_line);
    const seg_start = @min(ls +| info.byte_start, le);
    const seg_end = if (info.byte_end >= std.math.maxInt(usize) / 2) le else @min(ls +| info.byte_end, le);
    return .{ .start = seg_start, .end = seg_end };
}

fn isImeSelectionSpace(text: []const u8) bool {
    return editable_block.isImeSelectionSpace(text);
}

fn fireOnChange(state: *TextareaState) void {
    if (state.on_change) |h| h.invokeWithStr(state.getText());
}

fn sanitizeText(text: []const u8, out: []u8) []const u8 {
    // Filter control chars, preserve \n
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < text.len and out_len < out.len) {
        const b = text[i];
        if (b == '\n') {
            out[out_len] = '\n';
            out_len += 1;
            i += 1;
            continue;
        }
        if (b == '\r') {
            i += 1;
            if (i < text.len and text[i] == '\n') {
                out[out_len] = '\n';
                out_len += 1;
                i += 1;
            }
            continue;
        }
        // ESC sequences before general control filter (ESC=0x1b < 0x20; put after = dead code.
        // Paste "\x1b[31mred" leaves "[31mred"). CSI: ESC '[' params/intermediates terminator.
        if (b == 0x1b) {
            i += 1;
            if (i < text.len and text[i] == '[') {
                i += 1;
                while (i < text.len and text[i] >= 0x20 and text[i] <= 0x3F) : (i += 1) {}
            }
            if (i < text.len) i += 1; // Terminator / single-char escape
            continue;
        }
        if (b < 0x20 and b != '\t') {
            i += 1;
            continue;
        } // Filter control chars
        out[out_len] = b;
        out_len += 1;
        i += 1;
    }
    return out[0..out_len];
}

/// Fixed-height box + own text (label / helper): `ui.view.text` builds fit-size text node;
/// "boxed text" with fixed height written here on mount with style + content copy.
const BoxText = struct {
    style: core_ui.TextStyle,
    content: []const u8,

    fn apply(self: BoxText, node: *Node, _: *Scope, cx: *Cx) !void {
        var props: core_ui.TextProps = .{};
        _ = self.style.applyTo(&props);
        node.setText(props);
        try node.setTextContent(cx.allocator, self.content);
    }
};

test "textarea sanitizeText: 剥离 ANSI ESC 序列而非只删 ESC 字节" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("red", sanitizeText("\x1b[31mred", &out));
    try std.testing.expectEqualStrings("ab\nc", sanitizeText("a\x1b[1;2Hb\x1b[0m\r\nc", &out));
    try std.testing.expectEqualStrings("xy", sanitizeText("x\x1bMy", &out));
    try std.testing.expectEqualStrings("x", sanitizeText("x\x1b", &out));
}

// ============================================================================
// Event handlers
// ============================================================================

/// Each event is one user edit txn (see TextareaState.beginUserEdit / events.zig
/// inputEventHandler)
pub fn textareaEventHandler(event: Event, context: ?*anyopaque) EventResult {
    const state: *TextareaState = @ptrCast(@alignCast(context orelse return .ignored));
    if (state.disabled) return .ignored;
    state.beginUserEdit();
    defer state.endUserEdit();
    return handleTextareaEvent(state, event);
}

fn handleTextareaEvent(state: *TextareaState, event: Event) EventResult {
    if (state.read_only) switch (event) {
        .text_input, .ime_preedit, .ime_delete_surrounding, .ime_commit => return .handled,
        .key_down => |e| switch (e.key) {
            .delete, .forward_delete, .@"return" => return .handled,
            .z, .y, .x, .v => if (events_mod.primaryModifier(e.modifiers)) return .handled,
            else => {},
        },
        else => {},
    };
    switch (event) {
        .key_down, .mouse_down, .focus, .blur => state.endImePendingCommit(),
        else => {},
    }

    switch (event) {
        .text_input => |e| {
            var input = ImeText.init(state.allocator, e.text) catch return .handled;
            defer input.deinit();
            input.len = sanitizeText(input.text(), input.mutableText()).len;
            const filtered = input.text();
            if (filtered.len == 0) return .handled;

            if (state.imeIsComposing()) {
                if (isImeSelectionSpace(filtered)) {
                    state.markImeSelectionHighlight();
                    return .handled;
                }
                state.handleImeCommitChecked(filtered) catch return .handled;
                fireOnChange(state);
                return .handled;
            }
            if (state.consumeImePostCommitDuplicate(filtered)) return .handled;
            if (std.mem.eql(u8, filtered, " ") and !state.cursor.hasSelection()) {
                if (state.markdown) |*presentation| {
                    if (presentation.completeHeading(state.allocator, state.doc, state.cursor.offset) catch null) |text| {
                        defer state.allocator.free(text);
                        state.insertTextChecked(text) catch return .handled;
                        fireOnChange(state);
                        return .handled;
                    }
                }
            }
            state.insertTextChecked(filtered) catch return .handled;
            fireOnChange(state);
            return .handled;
        },
        .ime_preedit => |e| {
            var input = ImeText.init(state.allocator, e.text) catch return .handled;
            defer input.deinit();
            input.len = sanitizeText(input.text(), input.mutableText()).len;
            const filtered = input.text();
            state.handleImePreeditReplaceChecked(filtered, e.cursor_utf8_offset, e.replace_start_utf8, e.replace_end_utf8) catch return .handled;
            state.setImeAttributes(e.cursor_visible, e.selection_end_utf8);
            return .handled;
        },
        .ime_delete_surrounding => |e| {
            state.handleImeDeleteSurrounding(e.before_bytes, e.after_bytes) catch return .handled;
            fireOnChange(state);
            return .handled;
        },
        .ime_commit => |e| {
            var input = ImeText.init(state.allocator, e.text) catch return .handled;
            defer input.deinit();
            input.len = sanitizeText(input.text(), input.mutableText()).len;
            const filtered = input.text();
            state.handleImeCommitReplaceChecked(filtered, e.replace_start_utf8, e.replace_end_utf8) catch return .handled;
            fireOnChange(state);
            return .handled;
        },
        .key_down => |e| {
            if (state.ime_replacement != null and (e.modifiers.super or e.modifiers.ctrl) and e.key != .z) state.cancelImeComposition();
            // Clipboard
            if (events_mod.primaryModifier(e.modifiers)) {
                if (state.cx_ref) |cx| {
                    if (core_ui.platform_services.clipboardAvailable(cx.system_sdk)) {
                        switch (e.key) {
                            .c => {
                                if (state.getSelectedText()) |sel| {
                                    _ = core_ui.platform_services.clipboardSetText(cx.system_sdk, sel);
                                }
                                return .handled;
                            },
                            .x => {
                                if (state.getSelectedText()) |sel| {
                                    if (core_ui.platform_services.clipboardSetText(cx.system_sdk, sel)) {
                                        const old_len = state.doc.totalLength();
                                        state.doDeleteSelection();
                                        if (state.doc.totalLength() != old_len) fireOnChange(state);
                                    }
                                }
                                return .handled;
                            },
                            .v => {
                                const allocator = state.allocator;
                                // Keep the basic fixed-buffer backend contract when
                                // length queries are not implemented. Native/full
                                // backends read the complete text before filtering.
                                var fallback: [4096]u8 = undefined;
                                var owned: ?[]const u8 = null;
                                defer if (owned) |bytes| allocator.free(bytes);
                                const clip = blk: {
                                    owned = core_ui.platform_services.clipboardGetTextAllocChecked(cx.system_sdk, allocator) catch |err| {
                                        if (err == error.NotSupported) break :blk core_ui.platform_services.clipboardGetText(cx.system_sdk, &fallback) orelse return .handled;
                                        return .handled;
                                    };
                                    break :blk owned orelse return .handled;
                                };
                                const filtered = sanitizeText(clip, @constCast(clip));
                                if (filtered.len > 0) {
                                    state.insertTextChecked(filtered) catch return .handled;
                                    fireOnChange(state);
                                }
                                return .handled;
                            },
                            else => {},
                        }
                    }
                }
            }

            // IME composing
            if (state.imeIsComposing() and !e.modifiers.super and !e.modifiers.ctrl) {
                if (e.key == .escape) state.cancelImeComposition() else if (e.key == .space) state.markImeSelectionHighlight();
                return .handled;
            }

            // Enter
            if (e.key == .@"return" and !e.modifiers.super and !e.modifiers.ctrl) {
                if (!e.modifiers.shift and !e.modifiers.alt and !state.cursor.hasSelection()) {
                    if (state.markdown) |*presentation| {
                        if (presentation.continueMarkup(state.allocator, state.doc, state.cursor.offset) catch null) |edit| {
                            defer state.allocator.free(edit.text);
                            state.replaceRangeChecked(edit.start, edit.end, edit.text) catch return .handled;
                            state.cursor.offset = edit.start + edit.caret;
                            fireOnChange(state);
                            return .handled;
                        }
                    }
                }
                state.insertTextChecked("\n") catch return .handled;
                fireOnChange(state);
                return .handled;
            }

            const len_before = state.doc.totalLength();
            const undo_before = state.undo_count;
            const redo_before = state.redo_count;
            if (state.handleKeyDown(e.key, e.modifiers)) {
                if (state.doc.totalLength() != len_before or state.undo_count != undo_before or state.redo_count != redo_before) fireOnChange(state);
                return .handled;
            }
            return .ignored;
        },
        .mouse_down => |e| {
            state.handleMouseDown(e.x, e.y, .{ .shift = e.modifiers.shift, .alt = e.modifiers.alt, .super = e.modifiers.super, .ctrl = e.modifiers.ctrl });
            return .handled;
        },
        .mouse_up => {
            state.handleMouseUp();
            return .handled;
        },
        .mouse_move => |e| {
            if (state.suspend_drag_until_mouse_up) {
                state.resetBlink();
                return .handled;
            }
            if (state.is_dragging) {
                state.handleMouseDrag(e.x, e.y);
                return .handled;
            }
            return .ignored;
        },
        .click => {
            return .handled;
        },
        .scroll => |scroll| {
            if (state.markdown != null and state.markdown.?.provider != null) {
                const horizontal = if (scroll.modifiers.shift and scroll.dx == 0) scroll.dy else if (@abs(scroll.dx) >= @abs(scroll.dy)) scroll.dx else 0;
                if (horizontal != 0 and state.wrap_map.displayLineCount() > 0) {
                    const sy = if (state.vl_state) |v| v.scroll_state.effectiveScrollY() else 0;
                    const dl = @min(state.rowAtY(@max(0, scroll.y - state.container_y - state.padding_v + sy)), state.wrap_map.displayLineCount() - 1);
                    const source = state.wrap_map.displayLineInfo(@intCast(dl), state.doc).buffer_line;
                    if (state.panRow(source, -horizontal)) return .handled;
                }
            }
            if (state.vl_state) |vl_state| {
                // Priority forward to VirtualList ScrollArea
                if (vl_state.content_node.parent) |sa_container| {
                    if (sa_container.behavior.events.event_context) |ctx| {
                        const r = scroll_area_event.scrollEventHandler(Event{ .scroll = scroll }, ctx);
                        if (r != .ignored) return r;
                    }
                }
                // Fallback: manipulate scroll_state directly
                if (scroll.dy != 0) {
                    const prev_sy = vl_state.scroll_state.scroll_y;
                    const max_sy = vl_state.scroll_state.maxScrollY();
                    vl_state.scroll_state.scroll_y = std.math.clamp(vl_state.scroll_state.scroll_y - scroll.dy, 0, max_sy);
                    if (vl_state.scroll_state.scroll_y == prev_sy) return .ignored;
                    vl_state.content_node.style.translate_y = -vl_state.scroll_state.effectiveScrollY();
                    vl_state.content_node.markCompositePropDirty();
                    return .handled;
                }
            }
            return .ignored;
        },
        else => return .ignored,
    }
}

// ============================================================================
// VirtualList renderItem
// ============================================================================

const RetainedRow = struct {
    // Byte coordinates are mapped on each document edit. Paint inputs are
    // captured when the node is rendered and compared after wrap/Markdown sync.
    source_start: ?usize,
    source_len: usize,
    from: usize,
    to: usize,
    paint: struct {
        kind: @import("../markdown/mod.zig").LiveCode,
        projection_signature: u64 = 0,
        separator: bool = false,
        decoration: TextareaState.Projection.Decoration = .{},
        caret: ?usize = null,
        anchor: ?usize = null,
        reveal: bool,
        composing: bool,
        image: ?LineImage,
        color: Color,
        font_size: f32,
        font_weight: u16,
        line_height: f32,
    },
};

fn mapWholeLine(change: edit_reconcile.Rewrite, next: *const TextareaDocument, start: usize, len: usize) ?usize {
    // A split at column zero can move the entire original line. An empty
    // line at a join belongs to the suffix so two rows never claim one index.
    const mapped = if (start >= change.old_end)
        change.new_end + (start - change.old_end)
    else if (start < change.prefix and start + len <= change.prefix)
        start
    else
        return null;
    const line = next.offsetToLineCol(mapped);
    return if (line.col == 0 and next.getLineLength(line.line) == len) mapped else null;
}

fn mapPresentationLine(old: *const TextareaDocument, next: *const TextareaDocument, change: edit_reconcile.Rewrite, index: ?usize) ?usize {
    const line = index orelse return null;
    const mapped = mapWholeLine(change, next, old.getLineStart(line), old.getLineLength(line)) orelse return null;
    return next.offsetToLineCol(mapped).line;
}

fn textareaRowColor(state: *const TextareaState) Color {
    if (state.doc.totalLength() == 0 and !state.hasImePreedit()) return state.tokens.tokens.color.fg_secondary;
    return if (state.markdown) |presentation| presentation.options.text_color else state.tokens.tokens.color.fg_primary;
}

fn rowLocalPoint(byte: ?usize, start: usize, len: usize) ?usize {
    const point = byte orelse return null;
    return if (point >= start and point - start <= len) point - start else null;
}

fn describeTextareaRow(state: *const TextareaState, index: usize) ?RetainedRow {
    if (state.markdown == null or state.blockAtRow(index) != null or state.inlineAtRow(index) != null) return null;
    const presentation = &@constCast(state).markdown.?;
    if (presentation.revision != state.doc.revision) return null;
    const info = state.wrap_map.displayLineInfo(@intCast(index), state.doc);
    const start = state.doc.getLineStart(info.buffer_line);
    const end = state.doc.getLineEnd(info.buffer_line);
    const seg = safeSegRange(state.doc, info);
    const kind: @import("../markdown/mod.zig").LiveCode = if (presentation.provider != null) .prose else presentation.code.items[info.buffer_line];
    var image = state.imageAtRow(index);
    // Placement can change independently of the rendered texture and size.
    if (image) |*value| value.offset = 0;
    const reveal = if (image != null)
        info.buffer_line == presentation.caret_line or info.buffer_line == presentation.anchor_line
    else
        kind == .prose and presentation.revealsImage(info.buffer_line, state.getText()[start..end]);
    return .{
        .source_start = start,
        .source_len = end - start,
        .from = seg.start - start,
        .to = seg.end - start,
        .paint = .{
            .kind = kind,
            .separator = presentation.separator(state.doc, info.buffer_line),
            .decoration = state.rowDecoration(index),
            .caret = rowLocalPoint(presentation.caret, start, end - start),
            .anchor = rowLocalPoint(presentation.anchor, start, end - start),
            .projection_signature = if (image != null and image.?.texture != null and !reveal) 0 else presentation.paintSignature(state.doc, info.buffer_line, state.wrap_map.wrap_width) catch return null,
            .reveal = reveal,
            .composing = if (presentation.composing) |range| info.buffer_line >= range.start and info.buffer_line <= range.end else false,
            .image = image,
            .color = textareaRowColor(state),
            .font_size = state.font_size,
            .font_weight = state.font_weight,
            .line_height = state.line_height,
        },
    };
}

fn retainTextareaRow(raw: *anyopaque, node: *Node) ?usize {
    const state: *TextareaState = @ptrCast(@alignCast(raw));
    const previous = state.retained_rows.get(node) orelse return null;
    const start = previous.source_start orelse return null;
    const line = state.doc.offsetToLineCol(start).line;
    const index = state.wrap_map.bufferToDisplay(line, previous.from).display_line;
    if (index >= state.wrap_map.displayLineCount()) return null;
    if (state.markdown) |present| if (present.provider) |provider| if (provider.ready) |ready| {
        if (!ready(provider.context, state.doc.revision) and !previous.paint.composing and
            (!state.imeIsComposing() or line != state.doc.offsetToLineCol(state.cursor.offset).line))
        {
            const segment = safeSegRange(state.doc, state.wrap_map.displayLineInfo(@intCast(index), state.doc));
            if (previous.source_len == state.doc.getLineLength(line) and segment.start == start + previous.from and segment.end == start + previous.to and
                previous.paint.caret == rowLocalPoint(present.caret, start, previous.source_len) and previous.paint.anchor == rowLocalPoint(present.anchor, start, previous.source_len))
                return index;
        }
    };
    const next = describeTextareaRow(state, index) orelse return null;
    if (previous.paint.composing or next.paint.composing or !std.meta.eql(previous, next)) return null;
    return index;
}

fn textareaRenderItem(item_node: *Node, index: usize, cx: *Cx, user_context: ?*anyopaque) void {
    const state: *TextareaState = @ptrCast(@alignCast(user_context orelse return));
    _ = state.retained_rows.remove(item_node);
    paintTextareaRow(state, item_node, index, cx) catch {
        state.dirty = true;
        @import("row_text.zig").retry(cx, state.input_container_node orelse item_node);
        return;
    };
    if (describeTextareaRow(state, index)) |row| state.retained_rows.put(state.allocator, item_node, row) catch {};
}

fn paintTextareaRow(state: *TextareaState, item_node: *Node, index: usize, cx: *Cx) !void {
    const decoration = state.rowDecoration(index);
    const row_lh = decoration.line_height orelse state.line_height;
    item_node.meta.ownership.meta.test_id = "textarea.row";
    item_node.setBackground(decoration.background orelse Color.TRANSPARENT);
    const radii: core_ui.CornerRadius = .{ .each = .{ decoration.radius_top, decoration.radius_top, decoration.radius_bottom, decoration.radius_bottom } };
    if (!std.meta.eql(if (item_node.style.ext) |ext| ext.corner_radius else null, @as(?core_ui.CornerRadius, radii))) {
        item_node.setStyle(cx.allocator, .corner_radius, radii);
    }
    if (decoration.hidden) {
        item_node.setText(.{});
        return;
    }
    if (decoration.accent_bar_width > 0) if (decoration.accent_bar_color) |bar_color| {
        const bar = try box(cx, .{
            .position = .absolute,
            .inset = .{ .top = .{ .px = 0 }, .bottom = .{ .px = 0 }, .left = .{ .px = decoration.accent_bar_offset } },
            .width = .{ .px = decoration.accent_bar_width },
            .hit_behavior = .pass_through,
        }, .{});
        errdefer cx.destroyDetached(bar);
        bar.setBackground(bar_color);
        bar.meta.ownership.meta.test_id = "textarea.accent-bar";
        try item_node.appendChild(cx.allocator, bar);
    };
    if (decoration.border_x_width > 0) if (decoration.border_x_color) |bx_color| {
        // A wrapped table row is taller than one soft line: repeat the side
        // edge per soft line so the outer frame has no gap next to wrapped
        // cells. Code block rows keep `wrap_cells` false and paint one edge.
        const full_h = if (decoration.wrap_cells) TextareaState.rowHeight(index, @ptrCast(state)) else row_lh;
        const segments: usize = @intFromFloat(@ceil(full_h / row_lh));
        var segment: usize = 0;
        while (segment < segments) : (segment += 1) {
            const top = row_lh * @as(f32, @floatFromInt(segment));
            const left_edge = try box(cx, .{
                .position = .absolute,
                .inset = .{ .top = .{ .px = top }, .left = .{ .px = 0 } },
                .width = .{ .px = decoration.border_x_width },
                .height = .{ .px = row_lh },
                .hit_behavior = .pass_through,
            }, .{});
            errdefer cx.destroyDetached(left_edge);
            left_edge.setBackground(bx_color);
            left_edge.meta.ownership.meta.test_id = "textarea.border-left";
            try item_node.appendChild(cx.allocator, left_edge);
            const right_edge = try box(cx, .{
                .position = .absolute,
                .inset = .{ .top = .{ .px = top }, .left = .{ .px = @max(0, state.wrap_map.wrap_width - decoration.border_x_width) } },
                .width = .{ .px = decoration.border_x_width },
                .height = .{ .px = row_lh },
                .hit_behavior = .pass_through,
            }, .{});
            errdefer cx.destroyDetached(right_edge);
            right_edge.setBackground(bx_color);
            right_edge.meta.ownership.meta.test_id = "textarea.border-right";
            try item_node.appendChild(cx.allocator, right_edge);
        }
    };
    if (decoration.border_bottom_width > 0) if (decoration.border_bottom_color) |bb_color| {
        const divider = try box(cx, .{
            .position = .absolute,
            .inset = .{ .bottom = .{ .px = 0 }, .left = .{ .px = 0 } },
            .width = .{ .px = @max(0, state.wrap_map.wrap_width) },
            .height = .{ .px = decoration.border_bottom_width },
            .hit_behavior = .pass_through,
        }, .{});
        errdefer cx.destroyDetached(divider);
        divider.setBackground(bb_color);
        divider.meta.ownership.meta.test_id = "textarea.border-bottom";
        try item_node.appendChild(cx.allocator, divider);
    };
    if (decoration.border_top_width > 0) if (decoration.border_top_color) |bt_color| {
        const divider = try box(cx, .{
            .position = .absolute,
            .inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } },
            .width = .{ .px = @max(0, state.wrap_map.wrap_width) },
            .height = .{ .px = decoration.border_top_width },
            .hit_behavior = .pass_through,
        }, .{});
        errdefer cx.destroyDetached(divider);
        divider.setBackground(bt_color);
        divider.meta.ownership.meta.test_id = "textarea.border-top";
        try item_node.appendChild(cx.allocator, divider);
    };
    if (state.inlineAtRow(index)) |inline_row| {
        const row = inline_row.geometry;
        const plan = inline_row.item.plan;
        item_node.setText(.{});
        for (plan.placements[row.placements.start..row.placements.end]) |place| {
            if (place.paint_token >= inline_row.item.shapes.len) return error.InvalidInlineShape;
            const shape = inline_row.item.shapes[@intCast(place.paint_token)];
            if (shape.commands.len == 0) continue;
            const node = try box(cx, .{
                .position = .absolute,
                .inset = .{ .left = .{ .px = place.rect.x }, .top = .{ .px = place.rect.y - row.top } },
                .width = .{ .px = place.rect.width },
                .height = .{ .px = place.rect.height },
                .hit_behavior = .pass_through,
                .background = textareaRowColor(state),
            }, .{});
            errdefer cx.destroyDetached(node);
            node.meta.ownership.meta.test_id = if (place.body == .object) "textarea.inline-formula" else "textarea.inline-text";
            try node.setClonedPathGeometry(cx.allocator, .{
                .commands = shape.commands,
                .fill_rule = .nonzero,
                .bounds = .{ .x = 0, .y = 0, .w = place.rect.width, .h = place.rect.height },
            });
            try item_node.appendChild(cx.allocator, node);
        }
        return;
    }
    if (state.blockAtRow(index)) |block_row| {
        if (block_row.is_body) {
            const block = block_row.block;
            const node = try box(cx, .{
                .position = .absolute,
                .inset = .{ .left = .{ .px = state.blockOriginX(block) }, .top = .{ .px = live_markdown.Presentation.block_padding } },
                .width = .{ .px = block.width },
                .height = .{ .px = block.height },
                .hit_behavior = .pass_through,
                .background = textareaRowColor(state),
            }, .{});
            errdefer cx.destroyDetached(node);
            node.meta.ownership.meta.test_id = "textarea.native-block";
            try node.setClonedPathGeometry(cx.allocator, .{
                .commands = block.commands,
                .fill_rule = .nonzero,
                .bounds = .{ .x = 0, .y = 0, .w = block.width, .h = block.height },
            });
            try item_node.appendChild(cx.allocator, node);
        }
        item_node.setText(.{});
        return;
    }
    const dl: u32 = @intCast(index);
    const info = state.wrap_map.displayLineInfo(dl, state.doc);
    const seg = safeSegRange(state.doc, info);
    if (state.imageAtRow(index) == null and state.markdown != null and seg.start == state.doc.getLineStart(info.buffer_line) and seg.end == state.doc.getLineEnd(info.buffer_line)) {
        const presentation = &state.markdown.?;
        if (presentation.separator(state.doc, info.buffer_line)) {
            item_node.setText(.{});
            const line = try box(cx, .{
                .position = .absolute,
                .inset = .{ .top = .{ .px = decoration.before }, .left = .{ .px = decoration.inset_left }, .right = .{ .px = decoration.inset_right } },
                .height = .{ .px = 1 },
                .hit_behavior = .pass_through,
            }, .{});
            errdefer cx.destroyDetached(line);
            line.setBackground(presentation.options.rule_color);
            line.meta.ownership.meta.test_id = "textarea.separator";
            try item_node.appendChild(cx.allocator, line);
            return;
        }
        if (try presentation.cells(state.doc, info.buffer_line, state.wrap_map.wrap_width)) |row| {
            item_node.setText(.{});
            const ww = state.wrap_map.wrap_width;
            // Cells are absolutely positioned, so a table row has no in-flow
            // content and would collapse to zero width inside the list's
            // content node. The inset-based row borders and the bottom divider
            // resolve their width from this node, so pin it to the cell viewport.
            const row_width: core_ui.Sizing = .{ .px = ww };
            if (ww > 0 and !std.meta.eql(item_node.style.width, row_width)) {
                item_node.setStyle(cx.allocator, .width, row_width);
            }
            const vp = presentation.viewOf(state.doc, info.buffer_line, row, ww);
            var scratch = std.heap.ArenaAllocator.init(cx.allocator);
            defer scratch.deinit();
            const marked_part = if (state.hasImePreedit()) row.partAt(state.cursor.offset, state.cursor_affinity) else null;
            for (row.parts(), 0..) |cell, part_index| {
                const left = @max(0, cell.left - vp.x);
                const right = @min(ww, cell.left + cell.width - vp.x);
                if (right <= left) continue;
                const child = try box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = left }, .top = .{ .px = decoration.before + state.sublineY(@intCast(index), cell.subline) } }, .width = .{ .px = right - left }, .height = .{ .px = row_lh }, .overflow_hidden = true, .hit_behavior = .pass_through }, .{});
                errdefer cx.destroyDetached(child);
                child.meta.ownership.meta.test_id = "textarea.cell";
                if (cell.background) |color| child.setBackground(color);
                const origin = presentation.textOrigin(state.doc, cell, vp);
                var dx = origin - left;
                const base = presentation.cellSegment(state.doc, cell);
                const rich = if (marked_part == part_index) try state.cellPreedit(scratch.allocator(), base) else null;
                var shown = if (rich) |value| value.segment else base;
                if (marked_part) |mark| if (part_index > mark and cell.fragment != null) {
                    if (state.ime_replacement) |range| {
                        if (range.start <= cell.start and cell.start < range.end) {
                            shown = (try base.withPreedit(scratch.allocator(), cell.start, @min(cell.end, range.end), "")).segment;
                        }
                    }
                };
                const width = if (rich) |value| blk: {
                    const line = try shown.markedVisualLine(cx, scratch.allocator());
                    dx = state.cellPreeditOrigin(value, line, origin, left, right) - left;
                    break :blk line.width;
                } else presentation.textWidth(state.doc, cell);
                if (@abs(dx) > 0.01 or width > right - left) {
                    const text = try box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = dx }, .top = .{ .px = 0 } }, .width = .{ .px = @max(1, width + 1) }, .height = .{ .px = row_lh }, .hit_behavior = .pass_through }, .{});
                    errdefer cx.destroyDetached(text);
                    try shown.paint(cx, text, presentation.options.text_color, row_lh);
                    try child.appendChild(cx.allocator, text);
                } else {
                    try shown.paint(cx, child, presentation.options.text_color, row_lh);
                }
                // Paint one divider segment per soft line so a wrapped cell
                // keeps a continuous rule even when its neighbour is shorter.
                // A cell that never wraps still repeats the segment down the
                // full group height so its neighbour's wrapped lines stay
                // enclosed on both sides.
                if (cell.border_right) |br_color| {
                    const full_h = TextareaState.rowHeight(index, @ptrCast(state));
                    const segments: usize = if (cell.fragment == null and row.lines > 1)
                        @intFromFloat(@ceil(full_h / row_lh))
                    else
                        1;
                    var segment: usize = 0;
                    while (segment < segments) : (segment += 1) {
                        const sep = try box(cx, .{
                            .position = .absolute,
                            .inset = .{
                                .top = .{ .px = decoration.before + state.sublineY(@intCast(index), cell.subline) + row_lh * @as(f32, @floatFromInt(segment)) },
                                .left = .{ .px = @max(0, right - 1) },
                            },
                            .width = .{ .px = 1 },
                            .height = .{ .px = row_lh + 1 },
                            .hit_behavior = .pass_through,
                        }, .{});
                        errdefer cx.destroyDetached(sep);
                        sep.setBackground(br_color);
                        sep.meta.ownership.meta.test_id = "textarea.cell-divider";
                        try item_node.appendChild(cx.allocator, sep);
                    }
                }
                try item_node.appendChild(cx.allocator, child);
            }
            return;
        }
    }
    var text_node = item_node;
    if (decoration.before > 0 or decoration.after > 0 or decoration.inset_left > 0 or decoration.inset_right > 0 or decoration.line_height != null) {
        item_node.setText(.{});
        text_node = try box(cx, .{
            .position = .absolute,
            .inset = .{ .top = .{ .px = decoration.before }, .left = .{ .px = decoration.inset_left }, .right = .{ .px = decoration.inset_right } },
            .height = .{ .px = row_lh },
            .hit_behavior = .pass_through,
        }, .{});
        try item_node.appendChild(cx.allocator, text_node);
    }
    if (state.imageAtRow(index)) |image| {
        item_node.setText(.{});
        if (image.texture) |texture| {
            try mountLineImage(cx, item_node, image, texture);
            if (state.markdown) |presentation| {
                const composing = if (presentation.composing) |range| info.buffer_line >= range.start and info.buffer_line <= range.end else false;
                if (info.buffer_line != presentation.caret_line and info.buffer_line != presentation.anchor_line and !composing) return;
            }
        }
        text_node = try mountImageRowText(cx, item_node, image.height, row_lh);
    }
    const txt = state.doc.getText();
    var line_content = if (seg.start <= seg.end and seg.end <= txt.len) txt[seg.start..seg.end] else "";
    if (state.imeInsertOffsetForSegment(info.buffer_line, seg.start, seg.end)) |insert_offset| {
        var scratch = std.heap.ArenaAllocator.init(cx.allocator);
        defer scratch.deinit();
        if (try state.richPreedit(scratch.allocator(), info.buffer_line, seg.start, seg.end, insert_offset)) |rich| {
            try rich.segment.paint(cx, text_node, state.markdown.?.options.text_color, row_lh);
            return;
        }
        line_content = try state.composeSegmentWithImeChecked(line_content, insert_offset);
    } else if (state.ime_replacement != null and
        (state.markdown == null or state.ime_replacement.?.removedInSegment(seg.start, line_content.len) > 0))
    {
        const replacement = state.ime_replacement.?;
        if (state.markdown) |*presentation| {
            var scratch = std.heap.ArenaAllocator.init(cx.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (try presentation.segment(a, state.doc, info.buffer_line, seg.start, seg.end)) |projected| {
                const erased = try projected.withPreedit(a, std.math.clamp(replacement.start, seg.start, seg.end), @min(replacement.end, seg.end), "");
                try erased.segment.paint(cx, text_node, presentation.options.text_color, row_lh);
                return;
            }
        }
        try state.ime_render_buffer.resize(state.allocator, line_content.len);
        line_content = replacement.compose(line_content, seg.start, "", false, state.ime_render_buffer.items);
    } else if (state.markdown) |*presentation| {
        var scratch = std.heap.ArenaAllocator.init(cx.allocator);
        defer scratch.deinit();
        if (try presentation.segment(scratch.allocator(), state.doc, info.buffer_line, seg.start, seg.end)) |segment| {
            try segment.paint(cx, text_node, presentation.options.text_color, row_lh);
            return;
        }
    }
    // A recycled row can previously have held formatted spans.
    if (state.markdown != null) if (text_node.getText()) |old| if (old.spans.len > 0) text_node.setText(.{});
    try @import("row_text.zig").setEditable(text_node, cx, line_content, textareaRowColor(state), state.font_size, state.font_weight, row_lh);
}

fn mountLineImage(cx: *Cx, row: *Node, image: LineImage, texture: u32) !void {
    const node = try box(cx, .{
        .position = .absolute,
        .inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } },
        .width = .{ .px = image.width },
        .height = .{ .px = image.height },
        .hit_behavior = .pass_through,
    }, .{});
    errdefer cx.destroyDetached(node);
    node.meta.ownership.meta.test_id = "textarea.line-image";
    node.setImage(.{ .texture_id = texture });
    try row.appendChild(cx.allocator, node);
}

fn mountImageRowText(cx: *Cx, row: *Node, top: f32, height: f32) !*Node {
    const node = try box(cx, .{
        .position = .absolute,
        .inset = .{ .top = .{ .px = top }, .left = .{ .px = 0 } },
        .width = .fill(),
        .height = .{ .px = height },
    }, .{});
    errdefer cx.destroyDetached(node);
    try row.appendChild(cx.allocator, node);
    return node;
}

// ============================================================================
// beforeRender hook
// ============================================================================

fn textareaA11yScroll(context: *anyopaque, start: u32, end: u32, align_top: bool) bool {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    const text = state.getText();
    if (start > end or end > text.len) return false;
    if ((start < text.len and text[start] & 0xc0 == 0x80) or (end < text.len and text[end] & 0xc0 == 0x80)) return false;
    const first = text_coordinates.clampByteOffset(text, .{ .value = start }, .backward).value;
    const last = text_coordinates.clampByteOffset(text, .{ .value = end }, .forward).value;
    state.a11y_reveal = null;
    state.a11y_scroll_request = .{ .start = @intCast(first), .end = @intCast(last), .align_top = align_top, .text_hash = std.hash.Wyhash.hash(0, text), .caret = state.cursor.offset, .anchor = state.cursor.anchor };
    // A host-issued range reveal can arrive from an after-layout hook. If
    // the native projected target is already precise, use its current
    // geometry now rather than depending on this node entering paint again.
    if (state.markdown != null and state.markdown.?.provider != null) {
        if (state.vl_state) |list| {
            if (list.initialized and list.scroll_state.viewport_height > 0) applyTextareaA11yScroll(state);
        }
    }
    if (state.input_container_node) |node| node.markRenderDirty();
    if (state.a11y_scroll_request != null) if (state.cx_ref) |cx| cx.requestRedraw();
    return true;
}

fn a11yScrollTarget(state: *const TextareaState, request: core_ui.A11yProps.TextScrollRequest) ?usize {
    const text = state.getText();
    if (request.start > request.end or request.end > text.len) return null;
    return if (request.align_top) request.start else if (request.end > request.start) grapheme.prevBoundary(text, request.end) else request.end;
}

fn applyTextareaA11yScroll(state: *TextareaState) void {
    const request = state.a11y_scroll_request orelse return;
    if (state.wrap_map.enabled and state.wrap_map.needs_rebuild) return;
    const text = state.getText();
    if ((state.a11y_reveal == null and request.text_hash != std.hash.Wyhash.hash(0, text)) or request.caret != state.cursor.offset or request.anchor != state.cursor.anchor) {
        state.a11y_scroll_request = null;
        state.a11y_reveal = null;
        return;
    }
    const list = state.vl_state orelse return;
    const offset = a11yScrollTarget(state, request) orelse {
        state.a11y_scroll_request = null;
        return;
    };
    const point = state.doc.offsetToLineCol(offset);
    if (state.wrap_map.enabled and state.wrap_map.has_interpolated_lines) {
        // Native projected documents refine the viewport incrementally. A
        // known target can be revealed before unrelated offscreen lines finish.
        // Legacy input controls retain their fully resolved layout contract.
        if (state.markdown == null or state.markdown.?.provider == null or
            point.line >= state.wrap_map.line_wraps.items.len or state.wrap_map.line_wraps.items[point.line].is_interpolated) return;
    }
    state.a11y_scroll_request = null;
    // Prefix estimates can move this exact target while preceding offscreen
    // rows refine. Keep the source anchor only while refinement is active
    // and only until this window receives fresh user input or document bytes.
    state.a11y_reveal = if (state.wrap_map.enabled and state.wrap_map.has_interpolated_lines and state.cx_ref != null)
        .{ .request = request, .revision = state.doc.revision, .input_epoch = state.cx_ref.?.input_epoch }
    else
        null;
    const row = state.wrap_map.bufferToDisplay(point.line, point.col).display_line;
    state.scrollTextRow(list, row, offset, if (request.align_top) .start else .end);
    if (state.markdown) |*p| if (state.cx_ref) |cx| {
        if (p.cells(state.doc, point.line, state.wrap_map.wrap_width) catch null) |cells| {
            // Scroll the requested AX range, not the current editing selection.
            // Restore the follow marker so another paint cannot undo this pan.
            const follow_key = p.follow_key;
            p.follow_key = null;
            if (p.follow(state.doc, point.line, cells, state.wrap_map.wrap_width, offset, cx)) {
                state.row_pan_changed = true;
                state.markPaintDirty();
            }
            p.follow_key = follow_key;
        }
    };
}

fn textareaA11yLines(context: *anyopaque, allocator: std.mem.Allocator) ![]u32 {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    return @import("textarea_document.zig").displayLineBoundaries(allocator, state.doc, state.wrap_map);
}

fn textareaA11yGeometry(context: *anyopaque, allocator: Allocator) ![]core_ui.A11yProps.TextGeometrySegment {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    if (state.ime_replacement != null or
        (state.wrap_map.enabled and (state.wrap_map.needs_rebuild or state.wrap_map.has_interpolated_lines)))
        return error.AccessibilityLayoutPending;
    var output: std.ArrayListUnmanaged(core_ui.A11yProps.TextGeometrySegment) = .empty;
    errdefer output.deinit(allocator);
    var first: u32 = 0;
    var last: u32 = if (state.wrap_map.enabled) state.wrap_map.displayLineCount() else @intCast(state.doc.lineCount());
    if (state.vl_state) |vl| {
        if (!vl.initialized) return error.AccessibilityLayoutPending;
        first = @intCast(@min(vl.prev_start, last));
        last = @intCast(@min(vl.prev_end, last));
    }
    const scroll_y = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
    var row = first;
    while (row < last) : (row += 1) {
        if (state.blockAtRow(row)) |attachment| {
            if (!attachment.is_body) continue;
            if (output.items.len == core_ui.A11yProps.max_text_geometry_segments) return error.AccessibilityGeometryQuota;
            const block = attachment.block;
            try output.append(allocator, .{ .start = @intCast(block.start), .end = @intCast(block.end), .rect = state.blockFrame(block, scroll_y) });
            continue;
        }
        const span = safeSegRange(state.doc, state.wrap_map.displayLineInfo(row, state.doc));
        if (span.start == span.end) continue;
        const table = state.wrappedRow(row);
        const count = if (table) |t| t.fragments.len else 1;
        for (0..count) |i| {
            const visual = (if (table) |t| state.fragmentVisual(row, t, i) else state.visualLineForSegment(span.start, span.end, row)) orelse return error.AccessibilityLayoutPending;
            var segments = visual.line.selectionSegments();
            while (segments.next()) |segment| {
                if (segment.rect.width <= 0) continue;
                const clipped = visual.clip(segment.rect) orelse continue;
                if (output.items.len == core_ui.A11yProps.max_text_geometry_segments) return error.AccessibilityGeometryQuota;
                const start = visual.start + segment.start.value;
                const end = visual.start + segment.end.value;
                try output.append(allocator, .{
                    .start = @intCast(start),
                    .end = @intCast(end),
                    .rect = state.inlineObjectFrame(row, start, end, scroll_y) orelse .{
                        .x = state.container_x + state.padding_h + state.rowTextOffsetX(row) + clipped.x,
                        .y = state.container_y + state.padding_v + state.textTop(row) + state.sublineY(row, visual.subline) - scroll_y,
                        .width = clipped.width,
                        .height = state.visualTextHeight(row),
                    },
                });
            }
        }
    }
    return output.toOwnedSlice(allocator);
}

fn textareaA11yRows(context: *anyopaque, allocator: Allocator) ![]core_ui.A11yProps.TextRowGeometry {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    if (state.ime_replacement != null or state.input_inner_w <= 0 or
        (state.wrap_map.enabled and (state.wrap_map.needs_rebuild or state.wrap_map.has_interpolated_lines))) return error.AccessibilityLayoutPending;
    var output: std.ArrayListUnmanaged(core_ui.A11yProps.TextRowGeometry) = .empty;
    errdefer output.deinit(allocator);
    var first: u32 = 0;
    var last: u32 = if (state.wrap_map.enabled) state.wrap_map.displayLineCount() else @intCast(state.doc.lineCount());
    if (state.vl_state) |vl| {
        if (!vl.initialized) return error.AccessibilityLayoutPending;
        first = @intCast(@min(vl.prev_start, last));
        last = @intCast(@min(vl.prev_end, last));
    }
    const scroll_y = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
    var row = first;
    while (row < last) : (row += 1) {
        if (state.blockAtRow(row)) |attachment| {
            if (!attachment.is_body) continue;
            if (output.items.len == core_ui.A11yProps.max_text_geometry_segments) return error.AccessibilityGeometryQuota;
            const block = attachment.block;
            const end = block.end + @as(usize, @intFromBool(block.end < state.doc.totalLength() and state.getText()[block.end] == '\n'));
            try output.append(allocator, .{ .start = @intCast(block.start), .end = @intCast(end), .rect = state.blockFrame(block, scroll_y) });
            continue;
        }
        if (output.items.len == core_ui.A11yProps.max_text_geometry_segments) return error.AccessibilityGeometryQuota;
        const span = safeSegRange(state.doc, state.wrap_map.displayLineInfo(row, state.doc));
        const text = state.getText();
        const end = span.end + @as(usize, @intFromBool(span.end < text.len and text[span.end] == '\n'));
        try output.append(allocator, .{ .start = @intCast(span.start), .end = @intCast(end), .rect = .{
            .x = state.container_x + state.padding_h,
            .y = state.container_y + state.padding_v + state.textTop(row) - scroll_y,
            .width = state.input_inner_w,
            .height = if (state.rowDecoration(row).wrap_cells) TextareaState.rowHeight(row, state) else @min(state.visualTextHeight(row), TextareaState.rowHeight(row, state)),
        } });
    }
    return output.toOwnedSlice(allocator);
}

fn textareaA11yCarets(context: *anyopaque, allocator: Allocator) ![]core_ui.A11yProps.TextCaretGeometry {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    if (state.ime_replacement != null or
        (state.wrap_map.enabled and (state.wrap_map.needs_rebuild or state.wrap_map.has_interpolated_lines)))
        return error.AccessibilityLayoutPending;
    var output: std.ArrayListUnmanaged(core_ui.A11yProps.TextCaretGeometry) = .empty;
    errdefer output.deinit(allocator);
    var first: u32 = 0;
    var last: u32 = if (state.wrap_map.enabled) state.wrap_map.displayLineCount() else @intCast(state.doc.lineCount());
    if (state.vl_state) |vl| {
        if (!vl.initialized) return error.AccessibilityLayoutPending;
        first = @intCast(@min(vl.prev_start, last));
        last = @intCast(@min(vl.prev_end, last));
    }
    const scroll_y = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
    var row = first;
    while (row < last) : (row += 1) {
        if (state.blockAtRow(row)) |attachment| {
            if (!attachment.is_body) continue;
            if (output.items.len + 2 > core_ui.A11yProps.max_text_geometry_segments) return error.AccessibilityGeometryQuota;
            const block = attachment.block;
            const rect = state.blockFrame(block, scroll_y);
            try output.append(allocator, .{ .offset = @intCast(block.start), .rect = .{ .x = rect.x, .y = rect.y, .width = 0, .height = rect.height }, .downstream = true });
            try output.append(allocator, .{ .offset = @intCast(block.end), .rect = .{ .x = rect.x + rect.width, .y = rect.y, .width = 0, .height = rect.height }, .downstream = false });
            continue;
        }
        const span = safeSegRange(state.doc, state.wrap_map.displayLineInfo(row, state.doc));
        const table = state.wrappedRow(row);
        const count = if (table) |t| t.fragments.len else 1;
        for (0..count) |i| {
            const visual = (if (table) |t| state.fragmentVisual(row, t, i) else state.visualLineForSegment(span.start, span.end, row)) orelse return error.AccessibilityLayoutPending;
            for (visual.line.caret_stops) |stop| {
                if (visual.viewport) |limit| if (stop.x.value < 0 or stop.x.value > limit) continue;
                if (output.items.len == core_ui.A11yProps.max_text_geometry_segments) return error.AccessibilityGeometryQuota;
                try output.append(allocator, .{
                    .offset = @intCast(visual.start + stop.position.byte.value),
                    .rect = .{
                        .x = state.container_x + state.padding_h + state.rowTextOffsetX(row) + stop.x.value,
                        .y = state.container_y + state.padding_v + state.textTop(row) + state.sublineY(row, visual.subline) - scroll_y,
                        .width = 0,
                        .height = state.visualTextHeight(row),
                    },
                    .downstream = stop.position.affinity == .downstream,
                });
            }
        }
    }
    return output.toOwnedSlice(allocator);
}

fn textareaBeforeRender(node: *Node) void {
    const state: *TextareaState = @ptrCast(@alignCast(node.behavior.events.event_context orelse return));
    if (node.behavior.interaction.a11y) |*a11y| {
        const selection = state.cursor.selection();
        a11y.value_text = state.getText();
        a11y.multiline = true;
        a11y.editable_text = .{
            .context = state,
            .selection_start = @intCast(if (selection) |s| s.start else state.cursor.offset),
            .selection_end = @intCast(if (selection) |s| s.end else state.cursor.offset),
            .caret = @intCast(state.cursor.offset),
            .uniform_format = state.markdown == null,
            .visible_start = textareaVisibleRange(state).start,
            .visible_end = textareaVisibleRange(state).end,
            .set_selection = struct {
                fn set(context: *anyopaque, start_utf8: u32, end_utf8: u32) bool {
                    const textarea: *TextareaState = @ptrCast(@alignCast(context));
                    return textarea.setAccessibilitySelection(start_utf8, end_utf8);
                }
            }.set,
            .set_value = struct {
                fn set(context: *anyopaque, value: []const u8) bool {
                    const textarea: *TextareaState = @ptrCast(@alignCast(context));
                    return textarea.setAccessibilityValue(value);
                }
            }.set,
            .scroll_into_view = textareaA11yScroll,
            .line_boundaries = textareaA11yLines,
            .geometry_segments = textareaA11yGeometry,
            .row_geometry = textareaA11yRows,
            .caret_geometry = textareaA11yCarets,
            .frame_for_range = textareaA11yFrame,
            .range_at_point = textareaA11yRangeAtPoint,
        };
    }

    // Keep wrapping and virtual row pitch in step with programmatic font changes.
    if (state.wrap_map.font_size != state.font_size or state.wrap_map.font_weight != state.font_weight or state.wrap_map.char_width != state.char_width) {
        state.wrap_map.font_size = state.font_size;
        state.wrap_map.font_weight = state.font_weight;
        state.wrap_map.char_width = state.char_width;
        state.wrap_map.rebuildAll(state.doc);
        state.dirty = true;
    }
    if (state.vl_state) |list| if (list.props.item_height != state.line_height) {
        list.props.item_height = state.line_height;
        if (state.markdown != null) {
            state.images_changed = true;
        } else {
            virtual_list.updateItemCount(list, list.item_count);
        }
        state.dirty = true;
    };

    // Metrics sync
    const coords = editable_block.computeRenderCoords(node, state.padding_h, state.padding_v);
    state.container_x = coords.global_x;
    state.container_y = coords.global_y;
    if (state.markdown) |*presentation|
        presentation.native_wrap_cx = if (state.content_gutter_right > 0 and presentation.provider != null) state.cx_ref else null;
    // The wrap width alone is not a paint boundary. VirtualList deliberately
    // allows rows to overflow, so a long run (including raw fallback during
    // async projection) could still draw over an overlay scrollbar. Clip the
    // text subtree at its padded content edge; the scrollbar remains a sibling
    // outside this clip. Ordinary text controls keep their existing overflow.
    if (state.vl_state) |list| {
        const clip_content = state.content_gutter_right > 0;
        if (list.content_node.style.overflow_hidden != clip_content)
            list.content_node.setStyle(state.allocator, .overflow_hidden, clip_content);
    }
    const new_inner_w = @max(@as(f32, 0), node.rectFromWorldOrFallback().w - state.padding_h * 2 - state.content_gutter_right);
    if (new_inner_w > 0 and @abs(new_inner_w - state.input_inner_w) > 0.25) {
        state.input_inner_w = new_inner_w;
        if (state.markdown) |p| if (p.provider) |provider| if (provider.blocks != null or provider.inlines != null) {
            state.structure_changed = true;
        };
        state.wrap_map.setWrapWidth(new_inner_w, state.doc);
        // The visible-range pass below receives the new width in the same
        // frame. Do not shape a large projected document before that pass.
        if (!state.deferFullWrap()) _ = state.wrap_map.rewrapInterpolatedAll(state.doc);
        _ = state.wrap_map.takePendingPatch();
        state.dirty = true;
    }

    state.syncMarkdown();
    if (state.a11y_reveal) |reveal| {
        if (state.doc.revision == reveal.revision and state.cx_ref != null and state.cx_ref.?.input_epoch == reveal.input_epoch) {
            state.a11y_scroll_request = reveal.request;
        } else {
            state.a11y_reveal = null;
        }
    }
    // Background refinement is a paint refresh, not a new caret movement.
    // For ordinary text controls retain their eager wrap/caret behavior.
    const projected = state.markdown != null and state.markdown.?.provider != null;
    const reveal_caret = if (projected) state.dirty and state.a11y_scroll_request == null else state.dirty or state.wrap_map.has_interpolated_lines;

    if (state.wrap_map.enabled and state.wrap_map.has_interpolated_lines) {
        if (state.markdown != null and state.markdown.?.provider != null) {
            if (state.a11y_scroll_request) |request| if (a11yScrollTarget(state, request)) |offset| {
                const source_line = state.doc.offsetToLineCol(offset).line;
                _ = state.wrap_map.rewrapInterpolatedRange(state.doc, source_line, source_line + 1);
            };
            if (state.vl_state) |vl| if (vl.initialized and state.wrap_map.displayLineCount() > 0) {
                const maximum = state.wrap_map.displayLineCount() - 1;
                const first = state.wrap_map.displayLineInfo(@intCast(@min(vl.prev_start, maximum)), state.doc).buffer_line;
                const last = state.wrap_map.displayLineInfo(@intCast(@min(vl.prev_end, maximum)), state.doc).buffer_line;
                _ = state.wrap_map.rewrapInterpolatedRange(state.doc, first, last + 1);
            };
            _ = state.wrap_map.rewrapInterpolated(state.doc, 1200);
        } else {
            _ = state.wrap_map.rewrapInterpolatedAll(state.doc);
        }
        _ = state.wrap_map.takePendingPatch();
        state.dirty = true;
        if (state.wrap_map.has_interpolated_lines) {
            if (state.cx_ref) |cx| cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        }
    }

    // The blink deadline already woke this frame. The caret child paints the
    // new phase below. Dirtying the Textarea hook node here would also ask
    // Zenit for an unnecessary follow-up frame.
    const now = @import("zenit_time").Instant.now(state.io) catch null;
    const blink_visible = (!state.hasImePreedit() or state.ime_cursor_visible) and (if (state.focused and now != null) state.blinkVisible(now.?) else state.focused);
    if (state.focused and now != null) {
        if (state.cx_ref) |cx| cx.scheduleRedrawAfterNs(state.nextBlinkDelayNs(now.?));
    }

    // Only replay this textarea's recorded drag position, never stale Cx mouse coordinates.
    var edge_scrolling = false;
    if (state.is_dragging) {
        if (state.cx_ref) |cx| {
            if (cx.pressed_node == null or !state.focused) {
                state.is_dragging = false;
                state.drag_pointer = null;
            } else if (state.advanceEdgeDrag(cx.frame_time_ms)) {
                edge_scrolling = true;
                cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
            }
        }
    }

    // Wrap changes can move decorations even when the total row count stays fixed.
    const images_changed = state.syncImageRows() or state.structure_changed;
    state.structure_changed = false;
    if (state.dirty or images_changed or state.row_pan_changed) {
        state.row_pan_changed = false;
        state.dirty = false;
        if (state.vl_state) |vl_state| {
            const new_lc = @max(@as(u32, 1), state.wrap_map.displayLineCount());
            if (state.markdown != null) {
                virtual_list.reconcileKnownHeightItems(vl_state, new_lc, images_changed, state, retainTextareaRow);
            } else if (new_lc != vl_state.item_count) {
                // updateItemCount rebuilds nodes, may trigger markRuntimeIndexDirty.
                // Focus on textarea_node (not pool node), shouldn't be lost.
                virtual_list.updateItemCount(vl_state, new_lc);
            } else {
                if (images_changed) virtual_list.invalidateHeights(vl_state);
                virtual_list.refreshRange(vl_state, vl_state.prev_start, vl_state.prev_end);
            }
            const dp = state.cursorDisplayPoint();
            // Autoscroll owns a continuous pixel offset. ensureVisible would
            // round partial bottom rows up every frame and accelerate dragging.
            // fitContent grows the viewport after layout. Do not first scroll
            // against its old height when the entire document will fit.
            const content_will_fit = if (state.fit_content_max_height) |limit|
                vl_state.totalContentHeight() + state.padding_v * 2 <= limit
            else
                false;
            if (reveal_caret and !edge_scrolling and !content_will_fit) state.scrollTextRow(vl_state, dp.display_line, state.cursor.offset, .nearest);
        }
        node.markRenderDirty();
    }

    applyTextareaA11yScroll(state);
    if (node.behavior.interaction.a11y) |*props| if (props.editable_text) |*editable| {
        const visible = textareaVisibleRange(state);
        editable.visible_start = visible.start;
        editable.visible_end = visible.end;
    };

    const container_inner_x = state.padding_h;
    const container_inner_y = state.padding_v;
    // VirtualList scroll offset: overlay absolutely positioned in container,
    // but VL content offset on scroll; cursor/selection need scroll_y compensation
    const scroll_y: f32 = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;

    paintCodeUnderlay(state, scroll_y, node.rectFromWorldOrFallback().h);

    // Caret node
    if (state.cursor_node) |cnode| {
        if (state.focused and !state.hide_caret) {
            const fallback_dp = state.cursorDisplayPoint();
            const geometry = state.visualLineAtOffset(state.cursor.offset);
            const display_line = if (geometry) |g| g.display_line else fallback_dp.display_line;
            const cursor_h = @max(@as(f32, 12.0), state.visualTextHeight(display_line) - 2.0);
            var cursor_x: f32 = 0;
            if (geometry) |g| {
                cursor_x = g.caretX(state.cursor.offset, state.cursor_affinity);
                if (state.imeVisualGeometry(g)) |ime_geometry| {
                    const composed_byte = ime_geometry.insert_offset + state.effectiveImeCursorOffset();
                    const position = text_coordinates.TextPosition{
                        .byte = .{ .value = composed_byte },
                        .affinity = .downstream,
                    };
                    if (ime_geometry.line.positionToCaret(position) catch null) |caret| {
                        cursor_x = ime_geometry.x + caret.x.value;
                    } else {
                        for (ime_geometry.line.caret_stops) |stop| {
                            if (stop.position.byte.value == composed_byte) {
                                cursor_x = ime_geometry.x + stop.x.value;
                                break;
                            }
                        }
                    }
                }
            } else {
                const info = state.wrap_map.displayLineInfo(display_line, state.doc);
                const seg = safeSegRange(state.doc, info);
                const txt = state.doc.getText();
                cursor_x = state.measurePrefix(txt[seg.start..seg.end], state.cursor.offset -| seg.start);
            }
            const cursor_y = state.textTop(display_line) + (if (geometry) |g| state.sublineY(display_line, g.subline) else 0) - scroll_y;
            const row_x_offset = state.rowTextOffsetX(display_line);
            const on_screen = if (geometry) |g| if (g.viewport) |limit| cursor_x >= 0 and cursor_x <= limit else true else true;
            cnode.setLayoutRect(.{ .x = @round(container_inner_x + row_x_offset + cursor_x), .y = @round(container_inner_y + cursor_y), .w = @as(f32, if (on_screen) 1.5 else 0), .h = cursor_h });
            cnode.setBackgroundRaw(if (blink_visible and on_screen) state.tokens.tokens.color.fg_primary else Color.TRANSPARENT);
            cnode.markRenderDirty();

            if (state.cx_ref) |cx| {
                const global = node.globalRect();
                _ = cx.setImeCursorRect(global.x + @round(container_inner_x + row_x_offset + cursor_x), global.y + @round(container_inner_y + cursor_y), 1, cursor_h);
            }
        } else {
            cnode.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
            cnode.setBackgroundRaw(Color.TRANSPARENT);
            cnode.markRenderDirty();
        }
    }

    // Selection node
    if (state.selection_node) |sel| {
        var placements: std.ArrayListUnmanaged(TextareaState.SelectionPlacement) = .empty;
        defer placements.deinit(state.allocator);
        if (state.hasImePreedit() and state.ime_selection_end != null) {
            if (state.visualLineAtOffset(state.cursor.offset)) |geometry| {
                if (state.imeVisualGeometry(geometry)) |ime| {
                    const begin = @min(state.ime_cursor_utf8_offset, state.ime_selection_end.?);
                    const end = @max(state.ime_cursor_utf8_offset, state.ime_selection_end.?);
                    const storage = state.allocator.alloc(text_coordinates.SelectionRect, @max(ime.line.caret_stops.len, 1)) catch null;
                    if (storage) |rects| {
                        defer state.allocator.free(rects);
                        const resolved = ime.line.selectionRects(.{ .value = ime.insert_offset + begin }, .{ .value = ime.insert_offset + end }, rects) catch rects[0..0];
                        for (resolved) |rect| placements.append(state.allocator, .{ .display_line = geometry.display_line, .subline = geometry.subline, .rect = .{ .x = ime.x + rect.x, .width = rect.width } }) catch {};
                    }
                }
            }
        } else state.collectSelectionPlacements(state.allocator, &placements) catch placements.clearRetainingCapacity();
        if (placements.items.len > 0) {
            const sel_bg = if (state.focused or !state.preserve_selection_on_blur) state.tokens.tokens.color.selection_bg else state.tokens.tokens.color.list_selection_bg;
            const first = placements.items[0];
            sel.setLayoutRect(.{
                .x = @round(container_inner_x + state.rowTextOffsetX(first.display_line) + first.rect.x),
                .y = @round(container_inner_y + state.textTop(first.display_line) + state.sublineY(first.display_line, first.subline) - scroll_y),
                .w = @round(first.rect.width),
                .h = state.visualTextHeight(first.display_line),
            });
            sel.setBackgroundRaw(sel_bg);
            ensureExtraSelNodes(state, placements.items.len - 1);
            const available = @min(placements.items.len - 1, state.extra_sel_nodes.items.len);
            for (placements.items[1 .. available + 1], 0..) |placement, i| {
                const extra = state.extra_sel_nodes.items[i];
                extra.setLayoutRect(.{
                    .x = @round(container_inner_x + state.rowTextOffsetX(placement.display_line) + placement.rect.x),
                    .y = @round(container_inner_y + state.textTop(placement.display_line) + state.sublineY(placement.display_line, placement.subline) - scroll_y),
                    .w = @round(placement.rect.width),
                    .h = state.visualTextHeight(placement.display_line),
                });
                extra.setBackgroundRaw(sel_bg);
                extra.markRenderDirty();
            }
            hideExtraSelNodesFrom(state, available);
        } else {
            sel.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
            sel.setBackgroundRaw(Color.TRANSPARENT);
            hideExtraSelNodes(state);
        }
        sel.markRenderDirty();
    }

    // IME underline
    if (state.preedit_underline_node) |line| {
        if (state.hasImePreedit()) {
            const fallback_dp = state.cursorDisplayPoint();
            var display_line = fallback_dp.display_line;
            var y_offset: f32 = 0;
            var rects: std.ArrayListUnmanaged(text_coordinates.SelectionRect) = .empty;
            defer rects.deinit(state.allocator);
            if (state.visualLineAtOffset(state.cursor.offset)) |geometry| {
                display_line = geometry.display_line;
                y_offset = state.sublineY(display_line, geometry.subline);
                if (state.imeVisualGeometry(geometry)) |ime_geometry| {
                    const storage_optional = state.allocator.alloc(text_coordinates.SelectionRect, @max(ime_geometry.line.caret_stops.len, 1)) catch null;
                    if (storage_optional) |storage| {
                        defer state.allocator.free(storage);
                        const resolved = ime_geometry.line.selectionRects(.{ .value = ime_geometry.insert_offset }, .{ .value = ime_geometry.insert_offset + state.ime_preedit_len }, storage) catch storage[0..0];
                        for (resolved) |rect| rects.append(state.allocator, .{ .x = ime_geometry.x + rect.x, .width = rect.width }) catch {};
                    }
                }
            }

            if (rects.items.len == 0) {
                const info = state.wrap_map.displayLineInfo(display_line, state.doc);
                const seg = safeSegRange(state.doc, info);
                const txt = state.doc.getText();
                const seg_text = txt[seg.start..seg.end];
                const local = state.cursor.offset -| seg.start;
                rects.append(state.allocator, .{
                    .x = state.measurePrefix(seg_text, local),
                    .width = @max(state.measureSlice(state.preeditText()), 4),
                }) catch {};
            }

            const marked_height = @max(@as(f32, 12.0), state.visualTextHeight(display_line) - 2);
            const underline_y = container_inner_y + state.textTop(display_line) + y_offset - scroll_y + marked_height - 1;
            const accent = Color.rgba(state.tokens.tokens.color.accent.r, state.tokens.tokens.color.accent.g, state.tokens.tokens.color.accent.b, 220);
            const preedit_x_offset = state.rowTextOffsetX(display_line);
            if (rects.items.len > 0) {
                const first = rects.items[0];
                line.setLayoutRect(.{ .x = @round(container_inner_x + preedit_x_offset + first.x), .y = @round(underline_y), .w = @round(@max(first.width, 1)), .h = 1.0 });
                line.setBackgroundRaw(accent);
                ensureExtraPreeditNodes(state, rects.items.len - 1);
                const available = @min(rects.items.len - 1, state.extra_preedit_nodes.items.len);
                for (rects.items[1 .. available + 1], 0..) |rect, i| {
                    const extra = state.extra_preedit_nodes.items[i];
                    extra.setLayoutRect(.{ .x = @round(container_inner_x + preedit_x_offset + rect.x), .y = @round(underline_y), .w = @round(@max(rect.width, 1)), .h = 1.0 });
                    extra.setBackgroundRaw(accent);
                    extra.markRenderDirty();
                }
                hideExtraPreeditNodesFrom(state, available);
            } else {
                line.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
                line.setBackgroundRaw(Color.TRANSPARENT);
                hideExtraPreeditNodes(state);
            }
        } else {
            line.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
            line.setBackgroundRaw(Color.TRANSPARENT);
            hideExtraPreeditNodes(state);
        }
        line.markRenderDirty();
    }
}

/// One rounded surface per visible fenced block, painted behind the selection
/// and independent of the text rows (including blank and soft-wrapped rows).
fn paintCodeUnderlay(state: *TextareaState, scroll_y: f32, viewport_h: f32) void {
    const host = state.code_underlay_node orelse return;
    const cx = state.cx_ref orelse return;
    const presentation = &state.markdown.?;
    if (presentation.provider != null) return;
    if (presentation.revision != state.doc.revision) return;
    const background = presentation.options.live_code_block_bg orelse presentation.options.code_bg;
    const count = state.wrap_map.displayLineCount();
    var used: usize = 0;
    if (count != 0 and viewport_h > 0) {
        var row = @min(state.rowAtY(@max(0, scroll_y - state.padding_v)), count - 1);
        const end = @min(state.rowAtY(@max(0, scroll_y + viewport_h - state.padding_v)) + 1, count);
        while (row < end) {
            const info = state.wrap_map.displayLineInfo(@intCast(row), state.doc);
            const kind = presentation.code.items[info.buffer_line];
            if (kind == .prose) {
                row += 1;
                continue;
            }
            const first = row;
            const top = kind == .opening_fence and info.wrap_index == 0;
            var bottom = false;
            while (row < end) {
                const current = state.wrap_map.displayLineInfo(@intCast(row), state.doc);
                const current_kind = presentation.code.items[current.buffer_line];
                if (current_kind == .prose or (row != first and current_kind == .opening_fence and current.wrap_index == 0)) break;
                row += 1;
                if (current_kind == .closing_fence and
                    (row == count or state.wrap_map.displayLineInfo(@intCast(row), state.doc).buffer_line != current.buffer_line))
                {
                    bottom = true;
                    break;
                }
            }
            const surface = if (used < host.children.items.len) host.children.items[used] else blk: {
                const child = box(cx, .{ .position = .absolute, .hit_behavior = .pass_through }, .{}) catch break;
                host.appendChild(cx.allocator, child) catch {
                    cx.destroyDetached(child);
                    break;
                };
                break :blk child;
            };
            used += 1;
            const top_radius: f32 = if (top) 6 else 0;
            const bottom_radius: f32 = if (bottom or row == count) 6 else 0;
            const radii: core_ui.CornerRadius = .{ .each = .{ top_radius, top_radius, bottom_radius, bottom_radius } };
            if (!std.meta.eql(if (surface.style.ext) |ext| ext.corner_radius else null, @as(?core_ui.CornerRadius, radii)))
                surface.setStyle(cx.allocator, .corner_radius, radii);
            const y = state.textTop(@intCast(first));
            const rect: core_ui.ComputedRect = .{
                .x = state.padding_h,
                .y = state.padding_v + y - scroll_y,
                .w = state.input_inner_w,
                .h = state.textTop(@intCast(row - 1)) + state.line_height - y,
            };
            if (!std.meta.eql(surface.rectFromWorldOrFallback(), rect)) {
                surface.setLayoutRect(rect);
                surface.markRenderDirty();
            }
            if (!std.meta.eql(surface.getBackground(), background)) {
                surface.setBackgroundRaw(background);
                surface.markRenderDirty();
            }
        }
    }
    for (host.children.items[used..]) |surface| {
        if (surface.rectFromWorldOrFallback().h == 0) continue;
        surface.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
        surface.markRenderDirty();
    }
}

const VisibleRange = struct { start: u32, end: u32 };

fn textareaVisibleRange(state: *const TextareaState) VisibleRange {
    const line_count = @max(state.wrap_map.total_display_lines, 1);
    const scroll_y = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
    const viewport_h = if (state.input_container_node) |node| @max(node.rectFromWorldOrFallback().h - state.padding_v * 2, state.line_height) else state.line_height;
    const first: u32 = @intCast(@min(state.rowAtY(scroll_y), line_count - 1));
    const last: u32 = @intCast(@min(state.rowAtY(scroll_y + @max(0, viewport_h - 0.01)), line_count - 1));
    const first_seg = safeSegRange(state.doc, state.wrap_map.displayLineInfo(@min(first, line_count - 1), state.doc));
    const last_seg = safeSegRange(state.doc, state.wrap_map.displayLineInfo(last, state.doc));
    return .{ .start = @intCast(first_seg.start), .end = @intCast(last_seg.end) };
}

fn textareaA11yFrame(context: *anyopaque, start_utf8: u32, end_utf8: u32, out: *core_ui.A11yRect) bool {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    const text = state.doc.getText();
    const requested_start = @min(@as(usize, start_utf8), text.len);
    const requested_end = @min(@as(usize, end_utf8), text.len);
    const start = core_mod.text_coordinates.clampByteOffset(text, .{ .value = requested_start }, .backward).value;
    const end = if (requested_start == requested_end)
        start
    else
        core_mod.text_coordinates.clampByteOffset(text, .{ .value = requested_end }, .forward).value;
    const range_start = @min(start, end);
    const range_end = @max(start, end);
    const start_lc = state.doc.offsetToLineCol(range_start);
    const end_lc = state.doc.offsetToLineCol(range_end);
    const start_dp = state.wrap_map.bufferToDisplay(start_lc.line, start_lc.col);
    const end_dp = state.wrap_map.bufferToDisplay(end_lc.line, end_lc.col);
    const first_row = @min(start_dp.display_line, end_dp.display_line);
    const last_row = @max(start_dp.display_line, end_dp.display_line);
    const scroll_y = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
    if (state.blockAtRow(first_row)) |attachment| {
        if (range_end <= attachment.block.end) {
            out.* = state.blockFrame(attachment.block, scroll_y);
            return true;
        }
    }
    if (first_row == last_row and range_start < range_end) {
        if (state.inlineObjectFrame(first_row, range_start, range_end, scroll_y)) |frame| {
            out.* = frame;
            return true;
        }
    }
    if (first_row == last_row) if (state.wrappedRow(first_row)) |table| {
        const left = state.container_x + state.padding_h + state.rowTextOffsetX(first_row);
        const top = state.container_y + state.padding_v + state.textTop(first_row) - scroll_y;
        const height = state.visualTextHeight(first_row);
        if (range_start == range_end) {
            const affinity = if (state.cursor.offset == range_start) state.cursor_affinity else .downstream;
            const i = table.partAt(range_start, affinity) orelse return false;
            const geometry = state.fragmentVisual(first_row, table, i) orelse return false;
            const x = geometry.caretX(range_start, affinity);
            if (x < 0 or x > state.wrap_map.wrap_width) return false;
            out.* = .{ .x = left + x, .y = top + state.sublineY(first_row, geometry.subline), .width = 1, .height = height };
            return true;
        }
        var placement: std.ArrayListUnmanaged(TextareaState.SelectionPlacement) = .empty;
        defer placement.deinit(state.allocator);
        state.collectRangePlacements(range_start, range_end, state.allocator, &placement) catch return false;
        if (placement.items.len == 0) return false;
        var min_x = std.math.floatMax(f32);
        var min_y = std.math.floatMax(f32);
        var max_x: f32 = 0;
        var max_y: f32 = 0;
        for (placement.items) |item| {
            const y = state.sublineY(first_row, item.subline);
            min_x = @min(min_x, item.rect.x);
            min_y = @min(min_y, y);
            max_x = @max(max_x, item.rect.x + item.rect.width);
            max_y = @max(max_y, y + height);
        }
        out.* = .{ .x = left + min_x, .y = top + min_y, .width = @max(1, max_x - min_x), .height = max_y - min_y };
        return true;
    };
    const start_seg = safeSegRange(state.doc, state.wrap_map.displayLineInfo(start_dp.display_line, state.doc));
    var range_x: f32 = 0;
    var range_width: f32 = @max(state.input_inner_w, 1);
    if (first_row == last_row) {
        var resolved = false;
        var viewport: ?f32 = null;
        if (state.visualLineForSegment(start_seg.start, start_seg.end, first_row)) |geometry| {
            viewport = geometry.viewport;
            if (range_start == range_end) {
                range_x = geometry.caretX(range_start, .downstream);
                range_width = 1;
                resolved = true;
            } else {
                const storage = state.allocator.alloc(text_coordinates.SelectionRect, @max(geometry.line.caret_stops.len, 1)) catch null;
                if (storage) |rect_storage| {
                    defer state.allocator.free(rect_storage);
                    const rects = geometry.line.selectionRects(.{ .value = range_start -| start_seg.start }, .{ .value = range_end -| start_seg.start }, rect_storage) catch rect_storage[0..0];
                    if (rects.len > 0) {
                        var min_x = rects[0].x;
                        var max_x = rects[0].x + rects[0].width;
                        for (rects[1..]) |rect| {
                            min_x = @min(min_x, rect.x);
                            max_x = @max(max_x, rect.x + rect.width);
                        }
                        range_x = min_x;
                        range_width = @max(max_x - min_x, 1);
                        resolved = true;
                    }
                }
            }
        }
        if (!resolved) {
            // If the shaper is not available, do not invent accessibility
            // geometry by measuring the Markdown delimiters of a native row.
            if (state.markdown) |*p| if (p.cells(state.doc, start_lc.line, state.wrap_map.wrap_width) catch null) |_| return false;
            const segment = text[start_seg.start..start_seg.end];
            const start_x = state.measurePrefix(segment, range_start -| start_seg.start);
            const end_x = state.measurePrefix(segment, range_end -| start_seg.start);
            range_x = @min(start_x, end_x);
            range_width = @max(@abs(end_x - start_x), 1);
        }
        if (viewport) |limit| {
            if (range_x + range_width < 0 or range_x > limit) return false;
            const right = @min(limit, range_x + range_width);
            range_x = @max(0, range_x);
            range_width = @max(0, right - range_x);
        }
    }
    const top = if (state.blockAtRow(first_row)) |block| state.blockFrame(block.block, scroll_y).y else state.container_y + state.padding_v + state.textTop(first_row) - scroll_y;
    const bottom = if (state.blockAtRow(last_row)) |block| blk: {
        const rect = state.blockFrame(block.block, scroll_y);
        break :blk rect.y + rect.height;
    } else state.container_y + state.padding_v + state.textTop(last_row) - scroll_y + @max(state.visualTextHeight(last_row), 1);
    out.* = .{
        .x = state.container_x + state.padding_h + state.rowTextOffsetX(first_row) + range_x,
        .y = top,
        .width = range_width,
        .height = @max(1, bottom - top),
    };
    return true;
}

fn textareaA11yRangeAtPoint(context: *anyopaque, x: f32, y: f32, start_utf8: *u32, end_utf8: *u32) bool {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    const text = state.doc.getText();
    const scroll_y = if (state.vl_state) |vl| vl.scroll_state.effectiveScrollY() else 0;
    const local_y = @max(0, y - state.container_y - state.padding_v + scroll_y);
    const visual_row = state.rowAtY(local_y);
    if (state.inlineAtRow(visual_row)) |inline_row| {
        if (inline_row.editPoint(x - state.container_x - state.padding_h, local_y - state.textTop(@intCast(visual_row)))) |hit| {
            if (hit.object) |source| {
                start_utf8.* = @intCast(inline_row.item.plan.key.line_start + source.start);
                end_utf8.* = @intCast(inline_row.item.plan.key.line_start + source.end);
                return true;
            }
        }
    }
    if (state.blockAtRow(visual_row)) |attachment| {
        const rect = state.blockFrame(attachment.block, scroll_y);
        if (x >= rect.x and x <= rect.x + rect.width and y >= rect.y and y <= rect.y + rect.height) {
            start_utf8.* = @intCast(attachment.block.start);
            end_utf8.* = @intCast(attachment.block.end);
            return true;
        }
    }
    const raw_offset = @min(state.hitTestAt(x, y), text.len);
    const boundary = core_mod.text_coordinates.clampByteOffset(text, .{ .value = raw_offset }, .backward).value;
    const start = if (boundary == text.len and text.len > 0) grapheme.prevBoundary(text, boundary) else boundary;
    const end = if (text.len == 0) 0 else grapheme.nextBoundary(text, start);
    start_utf8.* = @intCast(start);
    end_utf8.* = @intCast(end);
    return true;
}

fn textareaLiveLength(context: *anyopaque) usize {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    return state.doc.totalLength();
}

fn textareaLiveCopy(context: *anyopaque, start_utf8: usize, out: []u8) usize {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    const text = state.doc.getText();
    if (start_utf8 > text.len) return 0;
    const len = @min(out.len, text.len - start_utf8);
    @memcpy(out[0..len], text[start_utf8 .. start_utf8 + len]);
    return len;
}

fn textareaLiveSelection(context: *anyopaque) core_ui.TextInputSelection {
    const state: *TextareaState = @ptrCast(@alignCast(context));
    const selection = state.cursor.selection() orelse return .{
        .start = @intCast(state.cursor.offset),
        .end = @intCast(state.cursor.offset),
        .caret = @intCast(state.cursor.offset),
    };
    return .{
        .start = @intCast(selection.start),
        .end = @intCast(selection.end),
        .caret = @intCast(state.cursor.offset),
    };
}

fn textareaLiveClient(state: *TextareaState) core_ui.TextInputClient {
    return .{
        .context = state,
        .text_len = textareaLiveLength,
        .copy_text = textareaLiveCopy,
        .selection = textareaLiveSelection,
        .is_composing = struct {
            fn read(context: *anyopaque) bool {
                const input: *TextareaState = @ptrCast(@alignCast(context));
                return input.imeIsComposing();
            }
        }.read,
        .set_selection = struct {
            fn set(context: *anyopaque, start_utf8: u32, end_utf8: u32) bool {
                const textarea: *TextareaState = @ptrCast(@alignCast(context));
                return textarea.setAccessibilitySelection(start_utf8, end_utf8);
            }
        }.set,
        .frame_for_range = textareaA11yFrame,
        .range_at_point = textareaA11yRangeAtPoint,
    };
}

fn ensureExtraSelNodes(state: *TextareaState, needed: usize) void {
    const overlay = state.selection_underlay_node orelse return;
    const cx = state.cx_ref orelse return;
    while (state.extra_sel_nodes.items.len < needed) {
        const esel = box(cx, .{ .width = .{ .px = 0 }, .height = .{ .px = 0 } }, .{}) catch return;
        overlay.appendChild(cx.allocator, esel) catch return;
        esel.parent = overlay;
        state.extra_sel_nodes.append(state.allocator, esel) catch return;
    }
}

fn hideExtraSelNodes(state: *TextareaState) void {
    hideExtraSelNodesFrom(state, 0);
}

fn hideExtraSelNodesFrom(state: *TextareaState, start: usize) void {
    for (state.extra_sel_nodes.items[start..]) |esel| {
        esel.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
        esel.setBackgroundRaw(Color.TRANSPARENT);
        esel.markRenderDirty();
    }
}

fn ensureExtraPreeditNodes(state: *TextareaState, needed: usize) void {
    const overlay = state.overlay_node orelse return;
    const cx = state.cx_ref orelse return;
    while (state.extra_preedit_nodes.items.len < needed) {
        const underline = box(cx, .{ .width = .{ .px = 0 }, .height = .{ .px = 0 } }, .{}) catch return;
        overlay.appendChild(cx.allocator, underline) catch return;
        underline.parent = overlay;
        state.extra_preedit_nodes.append(state.allocator, underline) catch return;
    }
}

fn hideExtraPreeditNodes(state: *TextareaState) void {
    hideExtraPreeditNodesFrom(state, 0);
}

fn hideExtraPreeditNodesFrom(state: *TextareaState, start: usize) void {
    for (state.extra_preedit_nodes.items[start..]) |underline| {
        underline.setLayoutRect(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
        underline.setBackgroundRaw(Color.TRANSPARENT);
        underline.markRenderDirty();
    }
}

test "TextareaState: IME preedit text is fused into display segment content" {
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText("abcd");

    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();

    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
    };
    defer state.deinit();
    state.cursor.offset = 2;

    const ni = "\xe4\xbd\xa0";
    state.handleImePreedit(ni, @as(u32, @intCast(ni.len)));

    const insert_offset = state.imeInsertOffsetForSegment(0, 0, 4) orelse unreachable;
    const fused = state.composeSegmentWithIme("abcd", insert_offset);
    try std.testing.expect(std.mem.eql(u8, fused, "ab" ++ ni ++ "cd"));
}

test "TextareaState: IME boundary insertion prefers next wrapped segment" {
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText("abcd");

    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();

    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
    };
    state.cursor.offset = 2;

    const ni = "\xe4\xbd\xa0";
    state.handleImePreedit(ni, @as(u32, @intCast(ni.len)));

    try std.testing.expect(state.imeInsertOffsetForSegment(0, 0, 2) == null);
    const next = state.imeInsertOffsetForSegment(0, 2, 4) orelse unreachable;
    try std.testing.expectEqual(@as(usize, 0), next);
}

test "TextareaState: IME selection highlight keeps cursor at preedit end when offset is zero" {
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText("ab");

    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();

    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
    };

    const preedit = "\xe3\x81\x97\xe3\x82\x85\xe3\x82\x8b"; // しゅる
    state.handleImePreedit(preedit, 0);
    state.markImeSelectionHighlight();
    try std.testing.expectEqual(preedit.len, state.effectiveImeCursorOffset());
}

test "TextareaState: production caret order hit testing and vertical x survive isolates and overrides" {
    var cx = try Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var fonts = try core_ui.FontSystem.init(std.testing.allocator, @import("std").testing.io);
    defer fonts.deinit();
    cx.text.setFontSystem(&fonts);
    defer cx.text.clearFontSystem();

    const line_text = "ab \u{2067}\u{05D0}\u{05D1} \u{2066}12\u{2069}\u{2069} \u{202E}cd\u{202C} 👩‍💻";
    var document_buffer: [256]u8 = undefined;
    const document_text = try std.fmt.bufPrint(&document_buffer, "{s}\n{s}", .{ line_text, line_text });
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText(document_text);
    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(true, &doc);
    wm.setWrapWidth(10000, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);

    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
        .cx_ref = cx,
        .font_size = 16,
        .line_height = 20,
        .padding_h = 0,
        .padding_v = 0,
    };
    defer state.deinit();

    const visual = try cx.text.visualLine(.{ .text = line_text, .font_family = "system", .font_size = 16 });
    try std.testing.expect(visual.caret_stops.len > 8);
    state.cursor.offset = visual.caret_stops[0].position.byte.value;
    state.cursor_affinity = visual.caret_stops[0].position.affinity;
    var saw_logical_reverse = false;
    var i: usize = 1;
    while (i < visual.caret_stops.len) : (i += 1) {
        const previous = state.cursor.offset;
        state.moveCursorRight(false);
        try std.testing.expectEqual(visual.caret_stops[i].position.byte.value, state.cursor.offset);
        try std.testing.expectEqual(visual.caret_stops[i].position.affinity, state.cursor_affinity);
        if (state.cursor.offset < previous) saw_logical_reverse = true;
    }
    try std.testing.expect(saw_logical_reverse);

    // Every physical x maps through the exact same VisualLine authority used
    // for rendering; duplicate bidi carets use xToPosition's affinity rule.
    for (visual.caret_stops) |stop| {
        const expected = visual.xToPosition(stop.x);
        const hit = state.hitTestAt(stop.x.value, 10);
        try std.testing.expectEqual(expected.byte.value, hit);
        try std.testing.expectEqual(expected.affinity, state.cursor_affinity);
    }

    const chosen = visual.caret_stops[visual.caret_stops.len / 3];
    const expected_target = visual.xToPosition(chosen.x);
    state.cursor.offset = chosen.position.byte.value;
    state.cursor_affinity = chosen.position.affinity;
    state.moveCursorDown(false);
    try std.testing.expectEqual(line_text.len + 1 + expected_target.byte.value, state.cursor.offset);
    try std.testing.expectEqual(expected_target.affinity, state.cursor_affinity);
    try std.testing.expectApproxEqAbs(chosen.x.value, state.preferred_visual_x.?, 0.01);
}

test "Textarea accessibility range frame shares mixed-bidi VisualLine geometry" {
    var cx = try Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var fonts = try core_ui.FontSystem.init(std.testing.allocator, @import("std").testing.io);
    defer fonts.deinit();
    cx.text.setFontSystem(&fonts);
    defer cx.text.clearFontSystem();

    const content = "abc \u{05D0}\u{05D1}\u{05D2} 12";
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText(content);
    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(true, &doc);
    wm.setWrapWidth(10_000, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);

    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
        .cx_ref = cx,
        .font_size = 16,
        .line_height = 20,
        .padding_h = 7,
        .padding_v = 5,
        .container_x = 11,
        .container_y = 13,
        .input_inner_w = 500,
    };
    defer state.deinit();

    const range_start: usize = 4;
    const range_end: usize = 10;
    const line = try cx.text.visualLine(.{ .text = content, .font_family = "system", .font_size = 16 });
    const storage = try std.testing.allocator.alloc(text_coordinates.SelectionRect, line.caret_stops.len);
    defer std.testing.allocator.free(storage);
    const rects = try line.selectionRects(.{ .value = range_start }, .{ .value = range_end }, storage);
    try std.testing.expect(rects.len > 0);
    var expected_min = rects[0].x;
    var expected_max = rects[0].x + rects[0].width;
    for (rects[1..]) |rect| {
        expected_min = @min(expected_min, rect.x);
        expected_max = @max(expected_max, rect.x + rect.width);
    }

    var frame: core_ui.A11yRect = undefined;
    try std.testing.expect(textareaA11yFrame(&state, @intCast(range_start), @intCast(range_end), &frame));
    try std.testing.expectApproxEqAbs(state.container_x + state.padding_h + expected_min, frame.x, 0.01);
    try std.testing.expectApproxEqAbs(@max(expected_max - expected_min, 1), frame.width, 0.01);
    try std.testing.expectApproxEqAbs(state.container_y + state.padding_v, frame.y, 0.01);
    try std.testing.expectApproxEqAbs(state.line_height, frame.height, 0.01);

    var placements: std.ArrayListUnmanaged(TextareaState.SelectionPlacement) = .empty;
    defer placements.deinit(std.testing.allocator);
    // Cross the LTR/RTL boundary and keep each visual piece, rather than
    // replacing the result with the enclosing frame used by the IME API.
    const mixed_rects = try line.selectionRects(.{ .value = 2 }, .{ .value = 6 }, storage);
    try state.collectRangePlacements(2, 6, std.testing.allocator, &placements);
    try std.testing.expectEqual(mixed_rects.len, placements.items.len);
    for (mixed_rects, placements.items) |expected, actual| {
        try std.testing.expectEqual(@as(u32, 0), actual.display_line);
        try std.testing.expectEqualDeep(expected, actual.rect);
    }
    try std.testing.expectEqual(@as(usize, 0), state.cursor.offset);
    try std.testing.expect(state.cursor.anchor == null);
}

test "TextareaState: owned accessibility geometry preserves shaped spans and rejects pending layout" {
    const t = std.testing;
    var cx = try Cx.init(t.allocator, std.testing.io);
    defer cx.deinit();
    var fonts = try core_ui.FontSystem.init(t.allocator, @import("std").testing.io);
    defer fonts.deinit();
    cx.text.setFontSystem(&fonts);
    defer cx.text.clearFontSystem();
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    const content = "abc \u{05D0}\u{05D1}\u{05D2} 12\nx";
    try doc.setTextChecked(content);
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(true, &doc);
    wm.setWrapWidth(10000, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator, .cx_ref = cx, .font_size = 16, .line_height = 20, .container_x = 11, .container_y = 13, .padding_h = 7, .padding_v = 5 };
    defer state.deinit();
    const owned = try textareaA11yGeometry(&state, t.allocator);
    defer t.allocator.free(owned);
    var index: usize = 0;
    for (0..wm.displayLineCount()) |row| {
        const span = safeSegRange(&doc, wm.displayLineInfo(@intCast(row), &doc));
        const line = try cx.text.visualLine(.{ .text = content[span.start..span.end], .font_family = "system", .font_size = 16 });
        var segments = line.selectionSegments();
        while (segments.next()) |segment| {
            if (segment.rect.width <= 0) continue;
            try t.expect(index < owned.len);
            const actual = owned[index];
            try t.expectEqual(span.start + segment.start.value, actual.start);
            try t.expectEqual(span.start + segment.end.value, actual.end);
            try t.expectApproxEqAbs(18 + segment.rect.x, actual.rect.x, 0.01);
            try t.expectApproxEqAbs(18 + @as(f32, @floatFromInt(row)) * 20, actual.rect.y, 0.01);
            try t.expectEqual(segment.rect.width, actual.rect.width);
            try t.expectEqual(@as(f32, 20), actual.rect.height);
            index += 1;
        }
    }
    try t.expect(index > 1 and index == owned.len);
    const preserved = owned[0];
    wm.has_interpolated_lines = true;
    try t.expectError(error.AccessibilityLayoutPending, textareaA11yGeometry(&state, t.allocator));
    wm.has_interpolated_lines = false;
    try doc.setTextChecked("replacement");
    wm.rebuildAll(&doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    try t.expectEqualDeep(preserved, owned[0]);
    try t.expectEqual(@as(usize, 0), state.cursor.offset);
    try t.expect(state.cursor.anchor == null);
}

test "TextareaState: selection geometry has no sixteen-line ceiling" {
    var cx = try Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var fonts = try core_ui.FontSystem.init(std.testing.allocator, @import("std").testing.io);
    defer fonts.deinit();
    cx.text.setFontSystem(&fonts);
    defer cx.text.clearFontSystem();

    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    for (0..40) |line_index| {
        try source.appendSlice(std.testing.allocator, "abc \u{05D0}\u{05D1} 12");
        if (line_index + 1 < 40) try source.append(std.testing.allocator, '\n');
    }
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText(source.items);
    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(true, &doc);
    wm.setWrapWidth(10000, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
        .cx_ref = cx,
        .font_size = 16,
    };
    defer state.deinit();
    state.cursor.anchor = 0;
    state.cursor.offset = doc.totalLength();

    var placements: std.ArrayListUnmanaged(TextareaState.SelectionPlacement) = .empty;
    defer placements.deinit(std.testing.allocator);
    try state.collectSelectionPlacements(std.testing.allocator, &placements);
    try std.testing.expect(placements.items.len >= 40);
    for (placements.items) |placement| {
        try std.testing.expect(placement.rect.width >= 0);
        try std.testing.expect(std.math.isFinite(placement.rect.x));
    }
    // Accessibility queries can ask for text unrelated to the live selection.
    // Clearing the cursor must leave arbitrary-range geometry unchanged.
    state.cursor.anchor = null;
    state.cursor.offset = 3;
    var queried: std.ArrayListUnmanaged(TextareaState.SelectionPlacement) = .empty;
    defer queried.deinit(std.testing.allocator);
    try state.collectRangePlacements(0, doc.totalLength(), std.testing.allocator, &queried);
    try std.testing.expectEqualDeep(placements.items, queried.items);
    try std.testing.expectEqual(@as(usize, 3), state.cursor.offset);
    try std.testing.expect(state.cursor.anchor == null);
}

test "TextareaState: arbitrary range geometry respects exclusive wrap ends and scalar bounds" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abcdefgh\nx");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.char_width = 8;
    wm.setEnabled(true, &doc);
    wm.setWrapWidth(32, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    state.cursor.offset = 10;
    state.cursor.anchor = 9;
    var placements: std.ArrayListUnmanaged(TextareaState.SelectionPlacement) = .empty;
    defer placements.deinit(t.allocator);
    try state.collectRangePlacements(0, 4, t.allocator, &placements);
    try t.expectEqual(@as(usize, 1), placements.items.len);
    try t.expectEqual(@as(u32, 0), placements.items[0].display_line);
    placements.clearRetainingCapacity();
    try state.collectRangePlacements(4, 9, t.allocator, &placements);
    try t.expectEqual(@as(usize, 1), placements.items.len);
    try t.expectEqual(@as(u32, 1), placements.items[0].display_line);
    placements.clearRetainingCapacity();
    try state.collectRangePlacements(4, 4, t.allocator, &placements);
    try t.expectEqual(@as(usize, 0), placements.items.len);
    try t.expectError(error.InvalidTextRange, state.collectRangePlacements(4, 3, t.allocator, &placements));
    try t.expectError(error.InvalidTextRange, state.collectRangePlacements(0, 11, t.allocator, &placements));
    try t.expectEqual(@as(usize, 10), state.cursor.offset);
    try t.expectEqual(@as(?usize, 9), state.cursor.anchor);
    try doc.setTextChecked("A中😀B");
    wm.rebuildAll(&doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    try t.expectError(error.InvalidTextRange, state.collectRangePlacements(2, 4, t.allocator, &placements));
    try t.expectError(error.InvalidTextRange, state.collectRangePlacements(1, 6, t.allocator, &placements));
    try t.expectEqual(@as(usize, 0), placements.items.len);
}

test "TextareaState: long IME composition preserves complete graphemes" {
    var long_line: [4096]u8 = @as([4096]u8, @splat('x'));
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    doc.setText(&long_line);
    var wm = TextareaWrapMap.init(std.testing.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state = TextareaState{
        .io = std.testing.io,
        .doc = &doc,
        .wrap_map = &wm,
        .allocator = std.testing.allocator,
    };
    defer state.deinit();
    state.cursor.offset = 3000;
    state.handleImePreedit("👩‍💻", 2);
    try std.testing.expectEqual("👩‍💻".len, state.ime_cursor_utf8_offset);
    const composed = state.composeSegmentWithIme(doc.getText(), state.cursor.offset);
    try std.testing.expectEqual(long_line.len + "👩‍💻".len, composed.len);
    try std.testing.expectEqualStrings("👩‍💻", composed[3000 .. 3000 + "👩‍💻".len]);

    var oversized: [300]u8 = @as([300]u8, @splat('a'));
    const emoji = "👩‍💻";
    @memcpy(oversized[255 .. 255 + emoji.len], emoji);
    state.handleImePreedit(oversized[0 .. 255 + emoji.len], @intCast(255 + emoji.len));
    try std.testing.expectEqual(@as(usize, 255 + emoji.len), state.ime_preedit_len);
    try std.testing.expect(text_coordinates.isGraphemeBoundary(oversized[0 .. 255 + emoji.len], state.ime_preedit_len));
}

// ============================================================================
// Public API: Textarea component
// ============================================================================

pub const TextareaProps = struct {
    /// Text value. Literal = self-held initial; `*Signal([]const u8)` controlled (interaction
    /// writes directly; must be created by `scope.createText`); `ui.split` intercepted by parent.
    /// External write rules same as Input.
    value: Model([]const u8) = .{ .local = "" },
    /// Placeholder / label / helper / error ("" = none; can pass signal)
    placeholder: Source([]const u8) = .{ .value = "" },
    label_text: Source([]const u8) = .{ .value = "" },
    helper: Source([]const u8) = .{ .value = "" },
    error_msg: Source([]const u8) = .{ .value = "" },
    rows: u32 = 4,
    live_markdown: ?MarkdownOptions = null,
    projection: ?TextareaState.Projection = null,
    /// A document editor may keep its source selection while a menu/toolbar owns focus.
    preserve_selection_on_blur: bool = false,
    transactions: ?TextareaState.Transactions = null,
    allow_line_images: bool = false,
    disabled: Source(bool) = .{ .value = false },
    required: bool = false,
    readonly: bool = false,
    /// Omit the field fill, border, and focus ring for an embedded editor.
    /// Focus, caret, selection, accessibility, and IME keep normal behavior.
    borderless: bool = false,
    width: ?f32 = null,
    /// Called after user edit settled (landed value; slice only valid during callback)
    on_change: ?Handler([]const u8) = null,
};

/// Create multiline text box: `W.Textarea(.{ .value = notes, .rows = 5 })`
pub fn Textarea(props: anytype) TextareaBuilder {
    return .{ .props = reactive.props.coerce(TextareaProps, props) };
}

pub const TextareaResult = struct {
    wrapper: *Node,
    input: *Node,
    /// Edit state (read cursor / composition etc interaction detail; write text via `value`)
    state: *TextareaState,
    /// Text value signal (`ui.split` is null)
    value: ?*Signal([]const u8),

    /// Fit short blocks into their document flow. Long blocks retain native
    /// scrolling and virtual rows within the supplied viewport budget.
    pub fn fitContent(self: TextareaResult, max_height: f32) bool {
        self.state.fit_content_max_height = @max(self.state.line_height, max_height);
        const rows = @max(self.state.wrap_map.displayLineCount(), 1);
        const list = self.state.vl_state;
        const has_variable = if (self.state.markdown) |*p| p.blocks(self.state.doc.revision).len > 0 or p.inlines(self.state.doc.revision, self.state.wrap_map.wrap_width).len > 0 else false;
        const content_height = if (list != null and list.?.hasLedger() and (self.state.line_images.items.len > 0 or has_variable))
            list.?.totalContentHeight()
        else
            self.state.line_height * @as(f32, @floatFromInt(rows));
        const natural = content_height + self.state.padding_v * 2;
        const height = @min(natural, @max(self.state.line_height, max_height));
        if (self.input.style.height == .px and @abs(self.input.style.height.px - height) < 0.25) return false;
        const size: @TypeOf(self.input.style.height) = .{ .px = height };
        self.wrapper.setStyle(self.state.allocator, .height, size);
        self.input.parent.?.setStyle(self.state.allocator, .height, size);
        self.input.setStyle(self.state.allocator, .height, size);
        if (self.state.focused) self.state.markDirty();
        return true;
    }

    /// `ui.view` hookup: `v.capture(&st.ta, W.Textarea(...))` grab edit state,
    /// `.parts = .{ .input = "id" }` mark input.
    pub fn viewParts(self: TextareaResult) core_ui.ViewParts {
        return .{ .root = self.wrapper };
    }
};

/// Textarea value binding (see binding.zig)
pub const TextareaBinding = binding_mod.TextBinding(TextareaState);

const label_row_h: f32 = 22;
const helper_row_h: f32 = 20;

/// Surrounding dynamics (all-static doesn't build effect): label / helper+error / placeholder /
/// disabled
const TextareaChrome = struct {
    state: *TextareaState,
    cx: *Cx,
    tokens: *const ThemeTokens,
    label: Source([]const u8),
    helper: Source([]const u8),
    error_msg: Source([]const u8),
    placeholder: Source([]const u8),
    disabled: Source(bool),
    wrapper: *Node,
    textarea_node: *Node,
    field_h: f32,
    label_node: ?*Node = null,
    helper_node: ?*Node = null,
    placeholder_copy: []u8 = &.{},
    shown_disabled: bool = false,

    fn effect(self: *TextareaChrome) void {
        self.apply(true) catch |err| std.log.err("[Textarea] updating chrome failed: {}", .{err});
    }

    fn apply(self: *TextareaChrome, comptime tracked: bool) !void {
        const a = self.cx.allocator;
        var height = self.field_h;
        if (self.label_node) |ln| {
            const text = self.label.read(tracked);
            if (!std.mem.eql(u8, ln.getText().?.content, text)) try ln.setTextContent(a, text);
            ln.setDisplay(if (text.len > 0) .flex else .none);
            if (text.len > 0) height += label_row_h;
            if (self.textarea_node.behavior.interaction.a11y) |*attrs| attrs.label = ln.getText().?.content;
        }
        if (!self.placeholder.isStatic()) {
            const ph = self.placeholder.read(tracked);
            if (!std.mem.eql(u8, self.placeholder_copy, ph)) {
                const copy = try a.dupe(u8, ph);
                a.free(self.placeholder_copy);
                self.placeholder_copy = copy;
                self.state.placeholder_text = if (copy.len > 0) copy else null;
                if (self.textarea_node.behavior.interaction.a11y) |*attrs| attrs.placeholder = self.state.placeholder_text;
                self.state.markDirty();
            }
        }
        const err_text = self.error_msg.read(tracked);
        const help_text = self.helper.read(tracked);
        const has_error = err_text.len > 0;
        if (has_error != self.state.has_error) {
            self.state.has_error = has_error;
            if (!self.state.borderless and !self.state.focused) self.textarea_node.setBorderColor(self.restingBorder());
            if (self.textarea_node.behavior.interaction.a11y) |*attrs| attrs.invalid = has_error;
            self.textarea_node.markRenderDirty();
        }
        if (self.helper_node) |hn| {
            const shown = if (has_error) err_text else help_text;
            if (!std.mem.eql(u8, hn.getText().?.content, shown)) try hn.setTextContent(a, shown);
            var txt = hn.getText().?;
            txt.color = styles.textareaHelperStyle(self.tokens, has_error).color;
            hn.setText(txt);
            hn.setDisplay(if (shown.len > 0) .flex else .none);
            if (shown.len > 0) height += helper_row_h;
            hn.markRenderDirty();
        }
        self.wrapper.style.height = .{ .px = height };
        self.wrapper.markLayoutDirty();
        const disabled = self.disabled.read(tracked);
        if (disabled != self.shown_disabled) self.applyDisabled(disabled);
    }

    fn restingBorder(self: *const TextareaChrome) Color {
        return styles.textareaInitialBorderColor(self.tokens, self.state.has_error, self.state.disabled);
    }

    fn applyDisabled(self: *TextareaChrome, disabled: bool) void {
        self.shown_disabled = disabled;
        self.state.disabled = disabled;
        const node = self.textarea_node;
        // Blur first (dispatch blur, run original on_blur cleanup) then set unfocusable
        if (disabled) {
            self.state.cancelImeComposition();
            if (self.cx.focus_manager.getFocused() == node) self.cx.clearFocus();
        }
        node.setBackground(if (self.state.borderless) Color.TRANSPARENT else styles.textareaBackground(self.tokens, disabled));
        if (!self.state.borderless) node.setBorderColor(self.restingBorder());
        node.style.cursor = if (disabled) .default else .text;
        node.setFocusable(!disabled);
        if (node.behavior.interaction.a11y) |*attrs| attrs.disabled = disabled;
        node.markRenderDirty();
    }

    fn destroy(ptr: *anyopaque, alloc: Allocator) void {
        const self: *TextareaChrome = @ptrCast(@alignCast(ptr));
        self.cx.allocator.free(self.placeholder_copy);
        alloc.destroy(self);
    }
};

pub const TextareaBuilder = struct {
    props: TextareaProps,

    pub fn mount(self: TextareaBuilder, scope: *Scope, cx: *Cx) !*Node {
        return (try self.mountResult(scope, cx)).wrapper;
    }

    /// `ui.view` hookup (see TextareaResult.viewParts).
    pub fn viewMount(self: TextareaBuilder, scope: *Scope, cx: *Cx) !TextareaResult {
        return self.mountResult(scope, cx);
    }

    /// Mount and return edit state + value signal
    pub fn mountResult(self: TextareaBuilder, scope: *Scope, cx: *Cx) !TextareaResult {
        cx.owner.enterMount();
        defer cx.owner.exitMount();
        const my_scope = try scope.childScope();
        var scope_bound = false;
        errdefer if (!scope_bound) my_scope.dispose();
        const allocator = cx.allocator;
        const t = cx.tokens;
        const p = self.props;
        if (p.projection != null and p.live_markdown == null) return error.ProjectionOptionsRequired;
        reactive.checkBorrow(my_scope, p.placeholder);
        reactive.checkBorrow(my_scope, p.label_text);
        reactive.checkBorrow(my_scope, p.helper);
        reactive.checkBorrow(my_scope, p.error_msg);
        reactive.checkBorrow(my_scope, p.disabled);
        const has_error = p.error_msg.peek().len > 0;
        const disabled0 = p.disabled.peek();
        // Static disable as-is: disabled look, no event handler; dynamic by TextareaChrome gate
        const static_disabled = p.disabled.isStatic() and disabled0;
        const chrome_dynamic = !p.label_text.isStatic() or !p.helper.isStatic() or !p.error_msg.isStatic() or
            !p.placeholder.isStatic() or !p.disabled.isStatic();
        const line_height: f32 = if (p.live_markdown != null) 26 else 20;
        const font_size: f32 = if (p.live_markdown) |options| options.base_font_size else 13;
        const char_width: f32 = 7.8;
        const pad: f32 = if (p.live_markdown != null) 0 else 8;

        const value = try reactive.resolveTextModel(my_scope, p.value);

        const doc = try my_scope.allocator.create(TextareaDocument);
        doc.* = TextareaDocument.initFallible(my_scope.allocator) catch |err| {
            my_scope.allocator.destroy(doc);
            return err;
        };
        try my_scope.adoptResource(@ptrCast(doc), struct {
            fn d(ptr: *anyopaque, alloc: Allocator) void {
                const dd: *TextareaDocument = @ptrCast(@alignCast(ptr));
                dd.deinit();
                alloc.destroy(dd);
            }
        }.d);
        const initial_value = value.peek();
        if (initial_value.len > 0) try doc.setTextChecked(initial_value);

        // Measure through this window's Cx; the legacy context-free callback
        // can otherwise select a different live window's FontSelector.
        const mfn = cx.text.measure_fn;
        const measured_char_width = cx.text.measureTextWidth("M", font_size, 400, false);
        const real_char_width = if (measured_char_width > 0) measured_char_width else char_width;

        // WrapMap
        const wm = try my_scope.allocator.create(TextareaWrapMap);
        wm.* = TextareaWrapMap.init(my_scope.allocator, cx.io);
        wm.measure_ctx_fn = Cx.measureTextWidthCallback;
        wm.measure_ctx = cx;
        wm.char_width = real_char_width;
        wm.precise_wrap = true;
        wm.font_size = font_size;
        try my_scope.adoptResource(@ptrCast(wm), struct {
            fn d(ptr: *anyopaque, alloc: Allocator) void {
                const w: *TextareaWrapMap = @ptrCast(@alignCast(ptr));
                w.deinit();
                alloc.destroy(w);
            }
        }.d);

        // Static placeholder borrows caller literal; dynamic held by TextareaChrome copy
        const placeholder0: ?[]const u8 = if (p.placeholder.isStatic() and p.placeholder.peek().len > 0) p.placeholder.peek() else null;

        // TextareaState
        const state = try my_scope.allocator.create(TextareaState);
        state.* = TextareaState{
            .io = cx.io,
            .doc = doc,
            .wrap_map = wm,
            .allocator = my_scope.allocator,
            .measure_fn = mfn,
            .char_width = real_char_width,
            .font_size = font_size,
            .line_height = line_height,
            .padding_h = pad,
            .padding_v = pad,
            .placeholder_text = placeholder0,
            .cx_ref = cx,
            .tokens = t,
            .has_error = has_error,
            .disabled = disabled0,
            .transactions = p.transactions,
            .read_only = p.readonly,
            .preserve_selection_on_blur = p.preserve_selection_on_blur,
            .borderless = p.borderless,
        };
        if (initial_value.len > 0) state.cursor.offset = doc.totalLength();
        if (p.live_markdown) |options| {
            state.markdown = .{
                .options = options,
                .provider = p.projection,
                .geometry = std.heap.ArenaAllocator.init(allocator),
                .projection = std.heap.ArenaAllocator.init(allocator),
            };
            wm.project_context = &state.markdown.?;
            wm.project_wrap = struct {
                fn project(raw: *anyopaque, a: Allocator, document: *const TextareaDocument, line: usize, source: []const u8, width: f32) anyerror!?[]u32 {
                    const presentation: *live_markdown.Presentation = @ptrCast(@alignCast(raw));
                    return presentation.breaks(a, document, line, source, width);
                }
            }.project;
        }
        try my_scope.adoptResource(@ptrCast(state), struct {
            fn d(ptr: *anyopaque, alloc: Allocator) void {
                const s: *TextareaState = @ptrCast(@alignCast(ptr));
                s.deinit();
                alloc.destroy(s);
            }
        }.d);

        // Value binding: edit outlet / composition cancel both go through it
        const binding = try my_scope.allocator.create(TextareaBinding);
        binding.* = .{ .state = state, .value = value, .on_change = p.on_change };
        try my_scope.adoptResource(@ptrCast(binding), TextareaBinding.destroy);
        if (p.transactions == null) binding.install();

        // Initialize wrap.
        // WrapMap width initialized on first beforeRender frame by actual container width (layout
        // not done at mount)
        if (p.width) |w| {
            const inner_w = @max(@as(f32, 0), w - pad * 2);
            state.input_inner_w = inner_w;
            wm.setWrapWidth(inner_w, doc);
        }
        wm.setEnabled(true, doc);
        if (state.deferFullWrap()) {
            _ = wm.rewrapInterpolatedRange(doc, 0, @min(doc.lineCount(), @as(usize, p.rows) + 4));
        } else _ = wm.rewrapInterpolatedAll(doc);
        _ = wm.takePendingPatch();

        const textarea_height = line_height * @as(f32, @floatFromInt(p.rows));
        const label0 = p.label_text.peek();
        const helper0 = if (has_error) p.error_msg.peek() else p.helper.peek();
        const build_label = !p.label_text.isStatic() or label0.len > 0;
        const build_helper = !p.helper.isStatic() or !p.error_msg.isStatic() or helper0.len > 0;
        var wrapper_height: f32 = textarea_height;
        if (label0.len > 0) wrapper_height += label_row_h;
        if (helper0.len > 0) wrapper_height += helper_row_h;

        const field_radius: f32 = 8;
        const textarea_bg = if (p.borderless) Color.TRANSPARENT else styles.textareaBackground(t, disabled0);
        const border_color = styles.textareaInitialBorderColor(t, has_error, disabled0);
        const fill_inset: core_ui.Inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 }, .right = .{ .px = 0 }, .bottom = .{ .px = 0 } };
        const zero_box: core_ui.BoxStyle = .{ .width = .{ .px = 0 }, .height = .{ .px = 0 } };
        const layer_style: core_ui.BoxStyle = .{
            .width = .{ .grow = .{} },
            .height = .{ .grow = .{} },
            .position = .absolute,
            .inset = fill_inset,
            .hit_behavior = .pass_through,
        };

        // Node tree (wrapper kept to return, disposedScope bound to it)
        const Parts = struct {
            label: ?*Node = null,
            field_shell: *Node = undefined,
            textarea: *Node = undefined,
            underlay: *Node = undefined,
            code_underlay: *Node = undefined,
            selection: *Node = undefined,
            helper: ?*Node = null,
        };
        var parts: Parts = .{};
        const wrapper = try view.render(my_scope, cx, view.col(.{ .style = core_ui.BoxStyle{
            .width = if (p.width) |w| .{ .px = w } else .{ .grow = .{} },
            .height = .{ .px = wrapper_height },
            .gap = 4,
        } }, .{
            // Label (dynamic always built, hidden when empty): fixed-height box + own text
            if (build_label) view.capture(&parts.label, view.setup(view.box(.{
                .style = .{ .height = .{ .px = 18 } },
                .visible = label0.len > 0,
            }, {}), BoxText{ .style = styles.textareaLabelStyle(t), .content = label0 }, BoxText.apply)) else null,
            view.capture(&parts.field_shell, view.col(.{ .style = core_ui.BoxStyle{
                .width = .{ .grow = .{} },
                .height = .{ .px = textarea_height },
                .border = .{ .radius = field_radius },
            } }, .{
                view.capture(&parts.textarea, view.box(.{
                    .style = core_ui.BoxStyle{
                        .width = .{ .grow = .{} },
                        .height = .{ .px = textarea_height },
                        .background = textarea_bg,
                        .border = .{ .width = if (p.borderless) 0 else 1, .color = if (p.borderless) Color.TRANSPARENT else border_color, .radius = field_radius },
                        .overflow_hidden = true,
                        .hit_shape = .{ .rounded_rect = field_radius },
                        .clip_shape = .{ .rounded_rect = field_radius },
                        // Explicitly declared scroll target to prevent wheel steal by outer
                        // ScrollArea.
                        .hit_roles = .{ .pointer = true, .scroll = true, .inspect = true },
                        .cursor = if (!disabled0) .text else null,
                    },
                    .focusable = !disabled0,
                }, .{
                    if (p.live_markdown != null) view.capture(&parts.code_underlay, view.box(.{ .style = layer_style }, .{})) else null,
                    // Selection underlay, append before text (vl.container):
                    // selection color blocks glyphs when after. Before, selection was in overlay
                    // after text,
                    // paint order inverted, selected text buried.
                    view.capture(&parts.underlay, view.box(.{ .style = layer_style }, .{
                        view.capture(&parts.selection, view.box(.{ .style = zero_box }, {})),
                    })),
                })),
            })),
            // Helper / error text (dynamic always built, hidden when empty): fixed-height + own
            // text
            if (build_helper) view.capture(&parts.helper, view.setup(view.box(.{
                .style = .{ .height = .{ .px = 16 } },
                .visible = helper0.len > 0,
            }, {}), BoxText{ .style = styles.textareaHelperStyle(t, has_error), .content = helper0 }, BoxText.apply)) else null,
        }));
        errdefer cx.freeNode(wrapper);
        wrapper.meta.ownership.meta.component_name = "Textarea";
        wrapper.frame_state.state_bits.flags.disable_render_cache = true;
        try core_ui.bindScopeToNode(my_scope, wrapper);
        scope_bound = true;
        wrapper.addDebugState(@ptrCast(state));

        const label_text_node = parts.label;
        const field_shell = parts.field_shell;
        const textarea_node = parts.textarea;
        // view doesn't declare node tag: edit area is semantic input node
        textarea_node.tag = .input;
        textarea_node.behavior.interaction.a11y = .{
            .role = .textarea,
            // Keep an unlabeled editor unlabeled; its value is exposed through
            // AXValue, not recycled as a changing accessible name.
            .label = if (label_text_node) |ln| ln.getText().?.content else "",
            .placeholder = placeholder0,
            .disabled = disabled0,
            .required = p.required,
            .readonly = p.readonly,
            .invalid = has_error,
            .multiline = true,
        };
        if (!static_disabled and !p.readonly) {
            textarea_node.behavior.interaction.text_input_client = textareaLiveClient(state);
        }
        state.focus_ring_host = if (p.borderless) null else field_shell;
        state.input_container_node = textarea_node;
        if (!p.borderless) textarea_node.applyTransition(allocator, &comptime recipe_mod.transition("border-color 150ms"));
        if (p.live_markdown != null) state.code_underlay_node = parts.code_underlay;
        state.selection_underlay_node = parts.underlay;
        state.selection_node = parts.selection;

        // VirtualList (callback component: rows built on-demand by textareaRenderItem;
        // container appended ready). Existing node skips view.mount: it has ambiguous cleanup
        // responsibility for *Node children (see Input's shell.node).
        const initial_lc = @max(@as(u32, 1), wm.displayLineCount());
        const vl = try virtual_list.VirtualList(.{
            .item_count = initial_lc,
            .item_height = line_height,
            .item_height_fn = @as(?*const fn (usize, ?*anyopaque) f32, if (p.allow_line_images or (p.projection != null and (p.projection.?.is_separator != null or p.projection.?.blocks != null or p.projection.?.inlines != null))) TextareaState.rowHeight else null),
            .item_height_context = @as(?*anyopaque, state),
            .allow_zero_height = p.projection != null and p.projection.?.decoration != null,
            .estimate_item_height = line_height,
            .overscan = 3,
        }).mountWithContext(my_scope, cx, @ptrCast(state), null, textareaRenderItem);
        _ = try core_ui.adoptChild(cx, allocator, textarea_node, vl.container);
        vl.container.style.width = .{ .grow = .{} };
        vl.container.style.height = .{ .grow = .{} };
        vl.container.style.padding = Padding.all(pad);
        const vl_ext = try vl.container.style.ensureExtFallible(allocator);
        const textarea_inner_shadow_alpha: u8 = if (t.tokens.color.input_bg.r <= 64 and t.tokens.color.input_bg.g <= 64 and t.tokens.color.input_bg.b <= 64) 84 else 40;
        vl_ext.overflow_fade = .{
            .size = 10,
            .color = Color.rgba(0, 0, 0, textarea_inner_shadow_alpha),
            .edges = .{ .top = true, .bottom = true, .left = false, .right = false },
        };
        var overlay: *Node = undefined;
        var preedit_underline: *Node = undefined;
        var cursor_node: *Node = undefined;
        try view.mount(my_scope, cx, textarea_node, .{
            // Overlay (IME underline + cursor, both above text)
            view.capture(&overlay, view.box(.{ .style = layer_style }, .{
                view.capture(&preedit_underline, view.box(.{ .style = zero_box }, {})),
                view.capture(&cursor_node, view.box(.{ .style = zero_box }, {})),
            })),
        });
        state.vl_state = vl.state;
        state.overlay_node = overlay;
        state.preedit_underline_node = preedit_underline;
        state.cursor_node = cursor_node;
        textarea_node.meta.per_frame.hooks.before_render.main = textareaBeforeRender;

        // Events (dynamic disable also installs, entry gated by state.disabled)
        if (!static_disabled and (!p.readonly or p.transactions != null or p.projection != null)) {
            textarea_node.behavior.events.on_event = textareaEventHandler;
            textarea_node.behavior.events.event_context = state;

            const state_opaque: *anyopaque = state;
            textarea_node.behavior.events.on_focus = .{
                .callback = struct {
                    fn h(c: *anyopaque) void {
                        const s: *TextareaState = @ptrCast(@alignCast(c));
                        s.focused = true;
                        if (s.markdown != null) s.markDirty();
                        if (!s.borderless and !s.has_error) if (s.input_container_node) |cn| {
                            cn.setBorderColor(styles.borderColor(s.tokens, s.tokens.tokens.color.input_border, false, true, false));
                            cn.style.border.width = 1.5;
                            cn.markRenderDirty();
                        };
                        if (s.focus_ring_host) |host| if (host.behavior.events.on_focus) |h2| h2.invoke();
                    }
                }.h,
                .context = state_opaque,
            };
            textarea_node.behavior.events.on_blur = .{
                .callback = struct {
                    fn h(c: *anyopaque) void {
                        const s: *TextareaState = @ptrCast(@alignCast(c));
                        s.focused = false;
                        s.cancelImeComposition();
                        if (!s.preserve_selection_on_blur) s.cursor.anchor = null;
                        if (s.markdown != null) s.markDirty();
                        s.is_dragging = false;
                        s.drag_pointer = null;
                        s.suspend_drag_until_mouse_up = false;
                        s.consecutive_mouse_downs = 0;
                        s.last_mouse_down_instant = null;
                        if (!s.borderless and !s.has_error) {
                            const hovered = if (s.hover_signal) |hs| hs.get() else false;
                            if (s.input_container_node) |cn| {
                                cn.setBorderColor(styles.borderColor(s.tokens, s.tokens.tokens.color.input_border, hovered, false, false));
                                cn.style.border.width = 1;
                                cn.markRenderDirty();
                            }
                        }
                        if (s.focus_ring_host) |host| if (host.behavior.events.on_blur) |h2| h2.invoke();
                    }
                }.h,
                .context = state_opaque,
            };

            const is_hovered = try hooks.useHover(my_scope, textarea_node);
            state.hover_signal = is_hovered;
            try my_scope.createEffect(.{ .textarea = textarea_node, .is_hovered = is_hovered, .state = state, .tokens = t }, struct {
                fn u(c: anytype) void {
                    const hovered = c.is_hovered.get();
                    if (!c.state.borderless and !c.state.disabled and styles.hoverBorderApplies(c.state.focused, c.state.has_error))
                        c.textarea.setBorderColor(styles.borderColor(c.tokens, c.tokens.tokens.color.input_border, hovered, false, false));
                }
            }.u);
            if (!p.borderless) try hooks.useFocusRing(my_scope, cx, if (t.tokens.color.focus_ring.a == 0) textarea_node else field_shell, .{ .offset = 0 });
        }

        const helper_text_node = parts.helper;

        if (chrome_dynamic) {
            const chrome = try my_scope.allocator.create(TextareaChrome);
            chrome.* = .{
                .state = state,
                .cx = cx,
                .tokens = t,
                .label = p.label_text,
                .helper = p.helper,
                .error_msg = p.error_msg,
                .placeholder = p.placeholder,
                .disabled = p.disabled,
                .wrapper = wrapper,
                .textarea_node = textarea_node,
                .field_h = textarea_height,
                .label_node = label_text_node,
                .helper_node = helper_text_node,
                .shown_disabled = disabled0,
            };
            try my_scope.adoptResource(@ptrCast(chrome), TextareaChrome.destroy);
            // First sync apply (fail exits), then effect follows
            try chrome.apply(false);
            try my_scope.createEffect(chrome, TextareaChrome.effect);
        }

        // value is Model: external write enters doc via effect (first run same as initial,
        // short-circuit)
        if (p.transactions == null) try my_scope.createEffect(binding, TextareaBinding.valueEffect);

        return .{ .wrapper = wrapper, .input = textarea_node, .state = state, .value = value.asSignal() };
    }
};

test "textarea 用户编辑事务：压栈脱离重做栈后同一事务内撤销不泄漏" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    state.insertText("a");
    state.insertText("b");
    state.undo();
    try t.expectEqual(@as(u8, 1), state.redo_count);
    state.beginUserEdit();
    state.insertText("c");
    try t.expectEqual(@as(u8, 0), state.redo_count);
    state.undo();
    state.endUserEdit();
    try t.expect(state.undo_stash.isEmpty());
}

test "textarea 用户编辑事务：事务内历史被整体清空后，拒绝还原不会复活清空前的重做条目" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    state.insertText("a");
    state.insertText("b");
    state.undo();
    try t.expectEqual(@as(u8, 1), state.redo_count);
    state.beginUserEdit();
    state.insertText("c");
    try state.applyExternalText("x");
    try state.reconcileUserEdit("x", true);
    state.endUserEdit();
    try t.expectEqual(@as(u8, 0), state.redo_count);
    try t.expectEqual(@as(u8, 0), state.undo_count);
}

test "textarea 用户编辑事务：同一事务内先有一次已落地的编辑，后一次被拒只回滚它自己" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    state.insertText("x");
    state.insertText("y");
    state.undo();
    try t.expectEqual(@as(u8, 1), state.redo_count);
    state.beginUserEdit();
    state.insertText("a");
    state.settleUserEdit();
    state.insertText("b");
    try state.reconcileUserEdit("xa", true);
    state.endUserEdit();
    try t.expectEqualStrings("xa", state.getText());
    try t.expectEqual(@as(usize, 2), state.cursor.offset);
    try t.expectEqual(@as(u8, 2), state.undo_count);
    try t.expectEqual(@as(u8, 0), state.redo_count);
}

test "textarea 用户编辑事务：不经值绑定的事务结束时暂存清空，之后被拒还原不复活旧重做条目" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    state.insertText("x");
    state.insertText("y");
    state.undo();
    state.beginUserEdit();
    state.insertText("a");
    state.endUserEdit();
    try t.expect(state.undo_stash.isEmpty());
    state.beginUserEdit();
    state.insertText("b");
    try state.reconcileUserEdit("xa", true);
    state.endUserEdit();
    try t.expectEqual(@as(u8, 0), state.redo_count);
}

test "textarea event route commits complete long IME input once" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    const value = (@as([("中\n").len * (300)]u8, @bitCast(@as([300][("中\n").len]u8, @splat(("中\n").*)))) ++ "");
    _ = textareaEventHandler(.{ .ime_commit = .{ .text = value } }, &state);
    _ = textareaEventHandler(.{ .text_input = .{ .text = value } }, &state);
    try t.expectEqualStrings(value, state.getText());
}

test "textarea failed IME replacement retains document selection and undo history" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var doc = TextareaDocument.init(failing.allocator());
    defer doc.deinit();
    doc.setText("keep\nline");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = failing.allocator() };
    defer state.deinit();
    state.cursor.offset = doc.totalLength();
    state.cursor.anchor = 0;
    failing.fail_index = failing.alloc_index;
    state.handleImeCommit((@as([("x").len * (1000)]u8, @bitCast(@as([1000][("x").len]u8, @splat(("x").*)))) ++ ""));
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqualStrings("keep\nline", state.getText());
    try t.expectEqual(@as(?usize, 0), state.cursor.anchor);
    try t.expectEqual(@as(u8, 0), state.undo_count);
}

test "textarea IME insertion preserves composition model and history through every allocation failure" {
    const t = std.testing;
    for ([_]bool{ false, true }) |fail_model| {
        var succeeded = false;
        for (0..200) |failure| {
            var failing = t.FailingAllocator.init(t.allocator, .{});
            var doc = TextareaDocument.init(if (fail_model) failing.allocator() else t.allocator);
            defer doc.deinit();
            doc.setText("keep tail");
            var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
            defer wm.deinit();
            var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = if (fail_model) t.allocator else failing.allocator() };
            defer s.deinit();
            s.cursor.offset = doc.totalLength();
            s.insertText("!");
            s.undo();
            s.cursor.offset = 4;
            s.cursor.anchor = 0;
            s.handleImePreedit("候选", 6);
            try t.expectEqual(@as(?usize, 0), s.cursor.anchor);
            const old_text = doc.text.items.ptr;
            const old_lines = doc.line_starts.items.ptr;
            const old_undo = s.undo_count;
            const old_redo = s.redo_count;
            const value = (@as([("中\n").len * (300)]u8, @bitCast(@as([300][("中\n").len]u8, @splat(("中\n").*)))) ++ "");
            failing.fail_index = failing.alloc_index + failure;
            failing.resize_fail_index = failing.resize_index;
            const result = s.handleImeCommitChecked(value);
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            if (result) |_| {
                succeeded = true;
            } else |_| {
                try t.expect(failing.has_induced_failure);
                try t.expectEqualStrings("keep tail", s.getText());
                try t.expectEqual(old_text, doc.text.items.ptr);
                try t.expectEqual(old_lines, doc.line_starts.items.ptr);
                try t.expectEqual(old_undo, s.undo_count);
                try t.expectEqual(old_redo, s.redo_count);
                try t.expectEqual(@as(usize, 4), s.cursor.offset);
                try t.expectEqual(@as(?usize, 0), s.cursor.anchor);
                try t.expect(s.imeIsComposing());
                try t.expectEqualStrings("候选", s.preeditText());
                try s.handleImeCommitChecked(value);
            }
            try t.expectEqualStrings(value ++ " tail", s.getText());
            try t.expectEqual(@as(usize, 301), doc.lineCount());
            try t.expect(s.consumeImePostCommitDuplicate(value));
            try t.expect(!s.consumeImePostCommitDuplicate(value));
            s.undo();
            try t.expectEqualStrings("keep tail", s.getText());
            s.redo();
            try t.expectEqualStrings(value ++ " tail", s.getText());
            if (succeeded) break;
        }
        try t.expect(succeeded);
    }
}

test "textarea failed deletion retains selected text and redo history" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    doc.setText("keep\ntail");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = failing.allocator() };
    defer s.deinit();
    s.cursor.offset = doc.totalLength();
    s.insertText("!");
    s.undo();
    s.cursor.anchor = 0;
    s.cursor.offset = 4;
    const undo_count = s.undo_count;
    const redo_count = s.redo_count;
    failing.fail_index = failing.alloc_index;
    s.deleteBackward();
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqualStrings("keep\ntail", s.getText());
    try t.expectEqual(undo_count, s.undo_count);
    try t.expectEqual(redo_count, s.redo_count);
    try t.expectEqual(@as(?usize, 0), s.cursor.anchor);
    try t.expectEqual(@as(usize, 4), s.cursor.offset);
}

test "textarea set and history restore survive every allocation failure" {
    const t = std.testing;
    for ([_]bool{ false, true }) |fail_model| {
        for (0..3) |operation| {
            var succeeded = false;
            for (0..100) |failure| {
                var failing = t.FailingAllocator.init(t.allocator, .{});
                var doc = TextareaDocument.init(if (fail_model) failing.allocator() else t.allocator);
                defer doc.deinit();
                const original = (@as([("keep\n").len * (80)]u8, @bitCast(@as([80][("keep\n").len]u8, @splat(("keep\n").*)))) ++ "");
                try doc.setTextChecked(original);
                var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
                defer wm.deinit();
                var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = if (fail_model) t.allocator else failing.allocator() };
                defer s.deinit();
                s.cursor.offset = original.len;
                s.cursor.anchor = 0;
                try s.insertTextChecked("x");
                if (operation == 2) s.undo();
                const old_text = try t.allocator.dupe(u8, doc.getText());
                defer t.allocator.free(old_text);
                const text_ptr = doc.text.items.ptr;
                const lines_ptr = doc.line_starts.items.ptr;
                const old_cursor = s.cursor.offset;
                const old_anchor = s.cursor.anchor;
                const old_undo = s.undo_count;
                const old_redo = s.redo_count;
                failing.fail_index = failing.alloc_index + failure;
                failing.resize_fail_index = failing.resize_index;
                switch (operation) {
                    0 => {
                        _ = s.setAccessibilityValue((@as([("new\n").len * (120)]u8, @bitCast(@as([120][("new\n").len]u8, @splat(("new\n").*)))) ++ ""));
                    },
                    1 => s.undo(),
                    2 => s.redo(),
                    else => unreachable,
                }
                failing.fail_index = std.math.maxInt(usize);
                failing.resize_fail_index = std.math.maxInt(usize);
                succeeded = s.undo_count != old_undo or s.redo_count != old_redo;
                if (!succeeded) {
                    try t.expect(failing.has_induced_failure);
                    try t.expectEqualStrings(old_text, doc.getText());
                    try t.expectEqual(text_ptr, doc.text.items.ptr);
                    try t.expectEqual(lines_ptr, doc.line_starts.items.ptr);
                    try t.expectEqual(old_cursor, s.cursor.offset);
                    try t.expectEqual(old_anchor, s.cursor.anchor);
                    switch (operation) {
                        0 => {
                            try t.expect(s.setAccessibilityValue((@as([("new\n").len * (120)]u8, @bitCast(@as([120][("new\n").len]u8, @splat(("new\n").*)))) ++ "")));
                        },
                        1 => s.undo(),
                        2 => s.redo(),
                        else => unreachable,
                    }
                }
                const expected = switch (operation) {
                    0 => (@as([("new\n").len * (120)]u8, @bitCast(@as([120][("new\n").len]u8, @splat(("new\n").*)))) ++ ""),
                    1 => original,
                    2 => "x",
                    else => unreachable,
                };
                try t.expectEqualStrings(expected, doc.getText());
                try t.expectEqual(@as(usize, if (operation == 0) 121 else if (operation == 1) 81 else 1), doc.lineCount());
                if (operation == 1) s.redo() else s.undo();
                try t.expectEqualStrings(old_text, doc.getText());
                if (succeeded) break;
            }
            try t.expect(succeeded);
        }
    }
}

test "textarea events notify same length history changes and keep failed edits silent" {
    const t = std.testing;
    const Observer = struct {
        calls: usize = 0,
        fn notify(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
    };
    var observer: Observer = .{};
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("old");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = failing.allocator(), .on_change = .{ .callback = Observer.notify, .context = &observer } };
    defer s.deinit();
    try t.expect(s.setAccessibilityValue("new"));
    try t.expectEqual(@as(usize, 1), observer.calls);
    _ = textareaEventHandler(.{ .key_down = .{ .key = .z, .modifiers = .{ .super = true } } }, &s);
    try t.expectEqualStrings("old", s.getText());
    try t.expectEqual(@as(usize, 2), observer.calls);
    failing.fail_index = failing.alloc_index;
    _ = textareaEventHandler(.{ .key_down = .{ .key = .z, .modifiers = .{ .super = true, .shift = true } } }, &s);
    _ = textareaEventHandler(.{ .key_down = .{ .key = .@"return" } }, &s);
    _ = textareaEventHandler(.{ .key_down = .{ .key = .delete } }, &s);
    try t.expect(!s.setAccessibilityValue("failed"));
    try t.expectEqualStrings("old", s.getText());
    try t.expectEqual(@as(usize, 2), observer.calls);
    failing.fail_index = std.math.maxInt(usize);
    _ = textareaEventHandler(.{ .key_down = .{ .key = .z, .modifiers = .{ .super = true, .shift = true } } }, &s);
    try t.expectEqualStrings("new", s.getText());
    try t.expectEqual(@as(usize, 3), observer.calls);
}

test "textarea deletion variants require history allocation and no op preserves redo" {
    const t = std.testing;
    const operations = [_]*const fn (*TextareaState) void{
        TextareaState.deleteBackward,     TextareaState.deleteForward,
        TextareaState.deleteWordBackward, TextareaState.deleteWordForward,
        TextareaState.deleteToLineStart,
    };
    for (operations) |operation| {
        var failing = t.FailingAllocator.init(t.allocator, .{});
        var doc = TextareaDocument.init(t.allocator);
        defer doc.deinit();
        try doc.setTextChecked("keep\ntail");
        var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
        defer wm.deinit();
        var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = failing.allocator() };
        defer s.deinit();
        s.cursor.offset = 4;
        s.cursor.anchor = 0;
        failing.fail_index = failing.alloc_index;
        operation(&s);
        try t.expectEqualStrings("keep\ntail", s.getText());
        try t.expectEqual(@as(u8, 0), s.undo_count);
        try t.expectEqual(@as(?usize, 0), s.cursor.anchor);
        failing.fail_index = std.math.maxInt(usize);
        operation(&s);
        try t.expectEqualStrings("\ntail", s.getText());
        try t.expectEqual(@as(u8, 1), s.undo_count);
        s.undo();
        try t.expectEqualStrings("keep\ntail", s.getText());
        s.cursor.anchor = null;
        s.cursor.offset = 0;
        s.deleteBackward();
        s.deleteWordBackward();
        s.deleteToLineStart();
        s.cursor.offset = doc.totalLength();
        s.deleteForward();
        s.deleteWordForward();
        try t.expectEqual(@as(u8, 0), s.undo_count);
        try t.expectEqual(@as(u8, 1), s.redo_count);
        s.redo();
        try t.expectEqualStrings("\ntail", s.getText());
    }
}

test "textarea frame retries pending wrap without a width change" {
    const t = std.testing;
    const Doc = @import("textarea_document.zig").TextareaDocument;
    const Map = @import("text_core").wrap_map.WrapMap(Doc);
    var doc = Doc.init(t.allocator);
    defer doc.deinit();
    doc.setText((@as([("abcdefgh").len * (8)]u8, @bitCast(@as([8][("abcdefgh").len]u8, @splat(("abcdefgh").*)))) ++ ""));
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var wm = Map.init(failing.allocator(), @import("std").testing.io);
    defer wm.deinit();
    wm.char_width = 8;
    wm.wrap_width = 64;
    wm.setEnabled(true, &doc);
    wm.rebuildAll(&doc);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    wm.rebuildAll(&doc);
    try t.expect(wm.has_interpolated_lines);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator, .input_inner_w = 64 };
    defer state.deinit();
    var node: Node = .{ .id = 1, .tag = .box, .style = .{}, .children = .empty };
    node.setLayoutRect(.{ .x = 0, .y = 0, .w = 80, .h = 100 });
    node.behavior.events.event_context = &state;
    textareaBeforeRender(&node);
    try t.expectEqual(@as(f32, 64), state.input_inner_w);
    try t.expect(!wm.has_interpolated_lines);
    try t.expect(!wm.needs_rebuild);
    try t.expectEqual(@as(u32, 8), wm.total_display_lines);
}

test "textarea events honor reconversion range for preedit and commit" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    doc.setText("x漢字y");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer s.deinit();
    s.cursor.offset = 8;
    _ = textareaEventHandler(.{ .ime_preedit = .{ .text = "かんじ", .cursor_utf8_offset = 9, .replace_start_utf8 = 1, .replace_end_utf8 = 7 } }, &s);
    try t.expectEqualStrings("x漢字y", s.getText());
    _ = textareaEventHandler(.{ .ime_commit = .{ .text = "感じ" } }, &s);
    try t.expectEqualStrings("x感じy", s.getText());
    s.undo();
    try t.expectEqualStrings("x漢字y", s.getText());
}

test "textarea reconversion commit preserves candidate and both histories through allocation failure" {
    const t = std.testing;
    for ([_]bool{ false, true }) |fail_model| {
        var completed = false;
        for (0..150) |failure| {
            var failing = t.FailingAllocator.init(t.allocator, .{});
            var doc = TextareaDocument.init(if (fail_model) failing.allocator() else t.allocator);
            defer doc.deinit();
            doc.setText("x漢字y");
            var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
            defer wm.deinit();
            var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = if (fail_model) t.allocator else failing.allocator() };
            defer s.deinit();
            s.cursor.offset = 8;
            s.insertText("!");
            s.undo();
            s.cursor.offset = 8;
            s.cursor.anchor = null;
            s.handleImePreeditReplace("候选", 6, 1, 7);
            const old_undo = s.undo_count;
            const old_redo = s.redo_count;
            const value = (@as([("新").len * (200)]u8, @bitCast(@as([200][("新").len]u8, @splat(("新").*)))) ++ "");
            failing.fail_index = failing.alloc_index + failure;
            failing.resize_fail_index = failing.resize_index;
            const result = s.handleImeCommitReplaceChecked(value, std.math.maxInt(u32), std.math.maxInt(u32));
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            if (result) |_| {
                completed = true;
            } else |_| {
                try t.expect(failing.has_induced_failure);
                try t.expectEqualStrings("x漢字y", s.getText());
                try t.expectEqual(old_undo, s.undo_count);
                try t.expectEqual(old_redo, s.redo_count);
                try t.expect(s.ime_replacement != null);
                try t.expect(s.imeIsComposing());
                try t.expectEqualStrings("候选", s.preeditText());
                try t.expectEqual(@as(usize, 1), s.cursor.offset);
                try t.expectEqual(@as(?usize, 7), s.cursor.anchor);
                try s.handleImeCommitReplaceChecked(value, std.math.maxInt(u32), std.math.maxInt(u32));
            }
            try t.expectEqualStrings("x" ++ value ++ "y", s.getText());
            try t.expect(s.ime_replacement == null);
            try t.expect(s.consumeImePostCommitDuplicate(value));
            s.undo();
            try t.expectEqualStrings("x漢字y", s.getText());
            s.redo();
            try t.expectEqualStrings("x" ++ value ++ "y", s.getText());
            if (completed) break;
        }
        try t.expect(completed);
    }
}

test "textarea reconversion cancel display empty commit and explicit commit range" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    doc.setText("x漢字y");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer s.deinit();
    s.cursor.offset = 8;
    s.cursor.anchor = 7;
    s.handleImePreeditReplace("かんじ", 9, 1, 7);
    try t.expectEqualStrings("xかんじy", s.composeSegmentWithIme(doc.getText(), 1));
    s.handleImePreedit("", 0);
    try t.expectEqualStrings("x漢字y", s.getText());
    try t.expectEqual(@as(usize, 8), s.cursor.offset);
    try t.expectEqual(@as(?usize, 7), s.cursor.anchor);
    s.handleImePreeditReplace("候", 3, 2, 6);
    try s.handleImeCommitChecked("");
    try t.expectEqualStrings("xy", s.getText());
    s.undo();
    try t.expectEqualStrings("x漢字y", s.getText());
    try s.handleImeCommitReplaceChecked("Q", 1, 7);
    try t.expectEqualStrings("xQy", s.getText());
    s.undo();
    try t.expectEqualStrings("x漢字y", s.getText());
    try s.handleImeCommitReplaceChecked("", 1, 7);
    try t.expectEqualStrings("xy", s.getText());
    s.undo();
    try t.expectEqualStrings("x漢字y", s.getText());
}

test "IME rendered rows retain independent bytes across reconversion and model updates" {
    const t = std.testing;
    const Doc = @import("textarea_document.zig").TextareaDocument;
    const Map = @import("text_core").wrap_map.WrapMap(Doc);
    var cx = try Cx.init(t.allocator, std.testing.io);
    defer cx.deinit();
    const root = try core_ui.box(cx, .{}, .{});
    cx.root = root;
    const first = try core_ui.box(cx, .{}, .{});
    try root.appendChild(t.allocator, first);
    const second = try core_ui.box(cx, .{}, .{});
    try root.appendChild(t.allocator, second);
    var doc = Doc.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abc\ndefgh");
    var wm = Map.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(false, &doc);
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer s.deinit();
    s.cursor.offset = doc.totalLength();
    s.handleImePreeditReplace("候选", 6, 1, 8);
    textareaRenderItem(first, 0, cx, &s);
    try t.expectEqualStrings("a候选", first.getText().?.content);
    textareaRenderItem(second, 1, cx, &s);
    try t.expectEqualStrings("h", second.getText().?.content);
    try t.expectEqualStrings("a候选", first.getText().?.content);
    s.cancelImeComposition();
    textareaRenderItem(first, 0, cx, &s);
    textareaRenderItem(second, 1, cx, &s);
    try t.expectEqualStrings("abc", first.getText().?.content);
    try t.expectEqualStrings("defgh", second.getText().?.content);
    // Growing composition scratch must not invalidate a previously rendered row.
    s.handleImePreedit("候", 3);
    _ = try s.composeSegmentWithImeChecked((@as([("x").len * (6000)]u8, @bitCast(@as([6000][("x").len]u8, @splat(("x").*)))) ++ ""), 0);
    try t.expectEqualStrings("abc", first.getText().?.content);
    s.cancelImeComposition();
    // Retained nodes must not borrow canonical document memory either.
    try doc.setTextChecked((@as([("replacement").len * (600)]u8, @bitCast(@as([600][("replacement").len]u8, @splat(("replacement").*)))) ++ ""));
    try t.expectEqualStrings("abc", first.getText().?.content);
    try t.expectEqualStrings("defgh", second.getText().?.content);
}

test "IME row allocation failure retains text and schedules retry without another edit" {
    const t = std.testing;
    const Doc = @import("textarea_document.zig").TextareaDocument;
    const Map = @import("text_core").wrap_map.WrapMap(Doc);
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var cx = try Cx.init(failing.allocator(), std.testing.io);
    defer cx.deinit();
    const row = try core_ui.box(cx, .{}, .{});
    cx.root = row;
    var doc = Doc.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abc");
    var wm = Map.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(false, &doc);
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer s.deinit();
    s.cursor.offset = 3;
    textareaRenderItem(row, 0, cx, &s);
    const old_ptr = row.getText().?.content.ptr;
    s.handleImePreedit("候选", 6);
    s.dirty = false;
    failing.fail_index = failing.alloc_index;
    textareaRenderItem(row, 0, cx, &s);
    try t.expect(failing.has_induced_failure);
    try t.expectEqualStrings("abc", row.getText().?.content);
    try t.expectEqual(old_ptr, row.getText().?.content.ptr);
    try t.expectEqualStrings("abc", s.getText());
    try t.expect(s.imeIsComposing());
    try t.expect(s.dirty);
    try t.expect(cx.next_redraw_delay_ns.? <= 16 * std.time.ns_per_ms);
    failing.fail_index = std.math.maxInt(usize);
    textareaRenderItem(row, 0, cx, &s);
    try t.expectEqualStrings("abc候选", row.getText().?.content);
    const new_ptr = row.getText().?.content.ptr;
    // Repeated frames and style-only changes reuse the owned bytes.
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    s.font_size = 18;
    textareaRenderItem(row, 0, cx, &s);
    try t.expectEqual(allocations, failing.alloc_index);
    try t.expectEqual(new_ptr, row.getText().?.content.ptr);
    try t.expectEqual(@as(f32, 18), row.getText().?.font_size);
    failing.fail_index = std.math.maxInt(usize);
}

test "textarea composition allocation failure preserves the retained row for retry" {
    const t = std.testing;
    var cx = try Cx.init(t.allocator, std.testing.io);
    defer cx.deinit();
    const row = try core_ui.box(cx, .{}, .{});
    cx.root = row;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abc");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.setEnabled(false, &doc);
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var s: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = failing.allocator() };
    defer s.deinit();
    s.cursor.offset = 3;
    s.handleImePreedit("候选", 6);
    textareaRenderItem(row, 0, cx, &s);
    try t.expectEqualStrings("abc候选", row.getText().?.content);
    try doc.setTextChecked((@as([("x").len * (6000)]u8, @bitCast(@as([6000][("x").len]u8, @splat(("x").*)))) ++ ""));
    s.dirty = false;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    textareaRenderItem(row, 0, cx, &s);
    try t.expect(failing.has_induced_failure);
    try t.expectEqualStrings("abc候选", row.getText().?.content);
    try t.expect(s.dirty);
    try t.expect(cx.next_redraw_delay_ns.? <= 16 * std.time.ns_per_ms);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    textareaRenderItem(row, 0, cx, &s);
    try t.expectEqualStrings("xxx候选" ++ (@as([("x").len * (5997)]u8, @bitCast(@as([5997][("x").len]u8, @splat(("x").*)))) ++ ""), row.getText().?.content);
    try t.expectEqualStrings((@as([("x").len * (6000)]u8, @bitCast(@as([6000][("x").len]u8, @splat(("x").*)))) ++ ""), s.getText());
}

test "independent textarea preserves long preedit and its grapheme cursor" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("xyz");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = @import("std").testing.io, .allocator = t.allocator, .doc = &doc, .wrap_map = &wm };
    defer s.deinit();
    s.cursor.offset = 1;
    const candidate = (@as([("漢").len * (1000)]u8, @bitCast(@as([1000][("漢").len]u8, @splat(("漢").*)))) ++ "") ++ "👩‍💻";
    s.handleImePreedit(candidate, candidate.len - 1);
    try t.expectEqual(candidate.len, s.ime_preedit_len);
    try t.expectEqual(candidate.len, s.ime_cursor_utf8_offset);
    const display = try s.composeSegmentWithImeChecked("xyz", 1);
    try t.expectEqualStrings("x" ++ candidate ++ "yz", display);
    try t.expectEqualStrings("xyz", s.getText());
    s.cancelImeComposition();
    try t.expectEqualStrings("xyz", s.getText());
}

test "independent long preedit failure preserves reconversion and commits owned input once" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var doc = TextareaDocument.init(failing.allocator());
    defer doc.deinit();
    try doc.setTextChecked("x漢字y");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = @import("std").testing.io, .allocator = failing.allocator(), .doc = &doc, .wrap_map = &wm };
    defer s.deinit();
    s.cursor.offset = 8;
    s.cursor.anchor = 7;
    try s.handleImePreeditReplaceChecked("旧", 3, 1, 7);
    failing.fail_index = failing.alloc_index;
    const candidate = (@as([("漢").len * (1000)]u8, @bitCast(@as([1000][("漢").len]u8, @splat(("漢").*)))) ++ "");
    try t.expectError(error.OutOfMemory, s.handleImePreeditReplaceChecked(candidate, candidate.len, 0, 8));
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqualStrings("旧", s.preeditText());
    try t.expectEqual(@as(usize, 1), s.cursor.offset);
    try t.expectEqual(@as(?usize, 7), s.cursor.anchor);
    try t.expectEqual(@as(usize, 1), s.ime_replacement.?.start);
    try s.handleImePreeditReplaceChecked(candidate, candidate.len, 0, 8);
    try s.handleImePreeditChecked(s.preeditText()[3..], candidate.len - 3);
    try t.expectEqualStrings(candidate[3..], s.preeditText());
    try s.handleImeCommitChecked(s.preeditText());
    try t.expectEqualStrings(candidate[3..], s.getText());
    try t.expect(s.consumeImePostCommitDuplicate(candidate[3..]));
    s.undo();
    try t.expectEqualStrings("x漢字y", s.getText());
    s.redo();
    try t.expectEqualStrings(candidate[3..], s.getText());
}

// ========== Value binding & surrounding dynamics (docs/SIGNAL_API_DESIGN.md @4.8) ==========

const TaEnv = struct {
    cx: *Cx,
    scope: *Scope,

    fn init() !TaEnv {
        const cx = try Cx.init(std.testing.allocator, std.testing.io);
        errdefer cx.deinit();
        cx.root = try box(cx, .{ .width = .{ .px = 600 }, .height = .{ .px = 400 } }, .{});
        return .{ .cx = cx, .scope = try Scope.init(std.testing.allocator, null, cx.owner) };
    }

    fn deinit(self: TaEnv) void {
        self.scope.dispose();
        self.cx.deinit();
    }

    fn send(r: TextareaResult, ev: Event) EventResult {
        return textareaEventHandler(ev, @ptrCast(r.state));
    }
};

test "Textarea reconciles moved Markdown rows and repaints changed fence context" {
    const t = std.testing;
    const env = try TaEnv.init();
    defer env.deinit();
    const source = "# Lead\n\n```\n**literal**\n```\n# Tail";
    const r = try Textarea(.{ .value = source, .rows = 10, .live_markdown = @as(MarkdownOptions, .{}) }).mountResult(env.scope, env.cx);
    try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
    const Probe = struct {
        fn frame(cx: *Cx) void {
            for (0..3) |_| {
                cx.advanceFrameClock();
                cx.layout();
                _ = cx.render();
            }
        }
        fn row(list: *VirtualListState, index: usize) !*Node {
            for (list.pool_bindings, list.pool_nodes) |binding, node| {
                if (binding == index) return node;
            }
            return error.TestExpectedEqual;
        }
    };
    Probe.frame(env.cx);
    const list = r.state.vl_state.?;
    const lead = try Probe.row(list, 0);
    const lead_text = lead.getText().?.content.ptr;
    const tail = try Probe.row(list, 5);
    const tail_text = tail.getText().?.content.ptr;
    try t.expectEqualStrings("Tail", tail.getText().?.content);

    _ = r.state.setAccessibilitySelection(0, 0);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .@"return", .modifiers = .{} } });
    Probe.frame(env.cx);
    try t.expectEqual(tail, try Probe.row(list, 6));
    try t.expectEqual(tail_text, tail.getText().?.content.ptr);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .delete, .modifiers = .{} } });
    Probe.frame(env.cx);
    try t.expectEqual(tail, try Probe.row(list, 5));
    try t.expectEqual(tail_text, tail.getText().?.content.ptr);
    try t.expectEqual(lead, try Probe.row(list, 0));
    try t.expectEqual(lead_text, lead.getText().?.content.ptr);

    // A longer opening fence leaves the old closing fence inside code.
    try r.state.replaceRangeChecked("# Lead\n\n".len, "# Lead\n\n".len, "`");
    Probe.frame(env.cx);
    try t.expectEqualStrings("# Tail", (try Probe.row(list, 5)).getText().?.content);
    try t.expectEqual(lead_text, lead.getText().?.content.ptr);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .z, .modifiers = .{ .super = true } } });
    Probe.frame(env.cx);
    try t.expectEqualStrings("Tail", (try Probe.row(list, 5)).getText().?.content);
    try t.expectEqual(lead_text, lead.getText().?.content.ptr);
}

test "Textarea line images survive edits before the host refreshes decorations" {
    const env = try TaEnv.init();
    defer env.deinit();
    const r = try Textarea(.{ .value = "before\n![pic](asset.png)\nafter", .allow_line_images = true }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);
    const s = r.state;
    _ = try s.setLineImages(&.{.{ .offset = 7, .texture = 42, .width = 240, .height = 160 }});
    _ = s.syncImageRows();

    // No host setLineImages call between the edit and the first layout pass.
    _ = s.setAccessibilitySelection(0, 0);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .@"return", .modifiers = .{} } });
    _ = s.syncImageRows();
    try std.testing.expectEqual(@as(usize, 1), s.line_images.items.len);
    try std.testing.expectEqual(@as(usize, 8), s.line_images.items[0].offset);
    try std.testing.expectEqual(@as(?u32, 42), s.imageAtRow(2).?.texture);
    try std.testing.expectEqual(@as(f32, 180), TextareaState.rowHeight(2, s));

    _ = TaEnv.send(r, .{ .key_down = .{ .key = .delete, .modifiers = .{} } });
    _ = s.syncImageRows();
    try std.testing.expectEqual(@as(usize, 7), s.line_images.items[0].offset);
    try std.testing.expectEqual(@as(?u32, 42), s.imageAtRow(1).?.texture);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .z, .modifiers = .{ .super = true } } });
    _ = s.syncImageRows();
    try std.testing.expectEqual(@as(?u32, 42), s.imageAtRow(2).?.texture);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .z, .modifiers = .{ .super = true, .shift = true } } });
    _ = s.syncImageRows();
    try std.testing.expectEqual(@as(?u32, 42), s.imageAtRow(1).?.texture);

    // Editing the image reference must not retain the old texture.
    try s.replaceRangeChecked(14, 19, "other");
    _ = s.syncImageRows();
    try std.testing.expectEqual(@as(usize, 0), s.line_images.items.len);
}

test "Textarea value: 打字写回 signal；外部写入进文档且不可撤销；组字中推迟" {
    const env = try TaEnv.init();
    defer env.deinit();
    const Spy = struct {
        n: usize = 0,
        fn f(self: *@This(), _: []const u8) void {
            self.n += 1;
        }
    };
    var spy = Spy{};
    const v = try env.scope.createText("a", .{});
    const r = try Textarea(.{ .value = v, .on_change = env.cx.on(Spy, &spy, Spy.f) }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);
    try std.testing.expectEqualStrings("a", r.state.getText());

    _ = TaEnv.send(r, .{ .text_input = .{ .text = "b" } });
    try std.testing.expectEqualStrings("ab", v.peek());
    try std.testing.expectEqual(@as(usize, 1), spy.n);

    v.set("line1\nline2");
    try std.testing.expectEqualStrings("line1\nline2", r.state.getText());
    try std.testing.expectEqual(@as(usize, 1), spy.n);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .z, .modifiers = .{ .super = true } } });
    try std.testing.expectEqualStrings("line1\nline2", v.peek());

    _ = TaEnv.send(r, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
    v.set("external");
    try std.testing.expectEqualStrings("line1\nline2", r.state.getText());
    _ = TaEnv.send(r, .{ .ime_preedit = .{ .text = "", .cursor_utf8_offset = 0 } });
    try std.testing.expectEqualStrings("external", r.state.getText());

    _ = TaEnv.send(r, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
    v.set("lost");
    _ = TaEnv.send(r, .{ .ime_commit = .{ .text = "你" } });
    try std.testing.expectEqualStrings("external你", r.state.getText());
    try std.testing.expectEqualStrings("external你", v.peek());
}

test "Textarea value: ui.split 拒绝时文档退回数据源" {
    const env = try TaEnv.init();
    defer env.deinit();
    const Parent = struct {
        sig: *Signal([]const u8),
        fn write(_: *@This(), _: []const u8) void {}
    };
    var parent = Parent{ .sig = try env.scope.createText("keep", .{}) };
    const r = try Textarea(.{ .value = reactive.split(parent.sig, env.cx.on(Parent, &parent, Parent.write)) }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "x" } });
    try std.testing.expectEqualStrings("keep", r.state.getText());
}

// ---------- User edit rewritten/rejected by ui.split: fix in place (binding.zig onBufferChanged)
// ----------

const TaUpperParent = struct {
    sig: *Signal([]const u8),
    accept: bool = true,
    reject_lower: bool = false,
    buf: [256]u8 = undefined,
    fn write(self: *@This(), x: []const u8) void {
        if (!self.accept) return;
        if (self.reject_lower) {
            for (x) |c| if (std.ascii.isLower(c)) return;
        }
        const n = @min(x.len, self.buf.len);
        for (x[0..n], 0..) |c, i| self.buf[i] = std.ascii.toUpper(c);
        self.sig.set(self.buf[0..n]);
    }
};

const ta_undo_key = Event{ .key_down = .{ .key = .z, .modifiers = .{ .super = true } } };
const ta_redo_key = Event{ .key_down = .{ .key = .z, .modifiers = .{ .super = true, .shift = true } } };

fn expectTaCaret(r: TextareaResult, text: []const u8, cursor: usize, anchor: ?usize) !void {
    try std.testing.expectEqualStrings(text, r.state.getText());
    try std.testing.expectEqual(cursor, r.state.cursor.offset);
    try std.testing.expectEqual(anchor, r.state.cursor.anchor);
}

test "Textarea value: split 大写化中间插入——光标留在插入点后，撤销回到编辑前（batch 内外）" {
    inline for (.{ false, true }) |batched| {
        const env = try TaEnv.init();
        defer env.deinit();
        var parent = TaUpperParent{ .sig = try env.scope.createText("AB\nCD", .{}) };
        const r = try Textarea(.{ .value = reactive.split(parent.sig, env.cx.on(TaUpperParent, &parent, TaUpperParent.write)) }).mountResult(env.scope, env.cx);
        defer env.cx.freeNode(r.wrapper);
        r.state.cursor.offset = 1;

        if (batched) env.cx.owner.beginBatch();
        _ = TaEnv.send(r, .{ .text_input = .{ .text = "x" } });
        try expectTaCaret(r, "AXB\nCD", 2, null);
        _ = TaEnv.send(r, .{ .key_down = .{ .key = .@"return" } });
        _ = TaEnv.send(r, .{ .text_input = .{ .text = "yz" } });
        try expectTaCaret(r, "AX\nYZB\nCD", 5, null);
        if (batched) env.cx.owner.endBatch();
        try expectTaCaret(r, "AX\nYZB\nCD", 5, null);
        try std.testing.expectEqualStrings("AX\nYZB\nCD", parent.sig.peek());
        try std.testing.expectEqual(@as(u8, 3), r.state.undo_count);

        _ = TaEnv.send(r, ta_undo_key);
        try expectTaCaret(r, "AX\nB\nCD", 3, null);
        try std.testing.expectEqualStrings("AX\nB\nCD", parent.sig.peek());
        _ = TaEnv.send(r, ta_undo_key);
        _ = TaEnv.send(r, ta_undo_key);
        try expectTaCaret(r, "AB\nCD", 1, null);
        _ = TaEnv.send(r, ta_redo_key);
        try expectTaCaret(r, "AXB\nCD", 2, null);
        try std.testing.expectEqualStrings("AXB\nCD", parent.sig.peek());
    }
}

test "Textarea value: split 拒绝——选区回到编辑前、不留撤销条目；被拒的撤销把栈还原（batch 内外）" {
    inline for (.{ false, true }) |batched| {
        const env = try TaEnv.init();
        defer env.deinit();
        var parent = TaUpperParent{ .sig = try env.scope.createText("AB\nC", .{}), .reject_lower = true };
        const r = try Textarea(.{ .value = reactive.split(parent.sig, env.cx.on(TaUpperParent, &parent, TaUpperParent.write)) }).mountResult(env.scope, env.cx);
        defer env.cx.freeNode(r.wrapper);

        if (batched) env.cx.owner.beginBatch();
        r.state.cursor.offset = 1;
        _ = TaEnv.send(r, .{ .text_input = .{ .text = "x" } });
        try expectTaCaret(r, "AB\nC", 1, null);
        try std.testing.expectEqual(@as(u8, 0), r.state.undo_count);
        r.state.cursor.anchor = 1;
        r.state.cursor.offset = 4;
        _ = TaEnv.send(r, .{ .text_input = .{ .text = "q" } });
        try expectTaCaret(r, "AB\nC", 4, 1);
        try std.testing.expectEqual(@as(u8, 0), r.state.undo_count);
        r.state.cursor.anchor = null;
        _ = TaEnv.send(r, .{ .text_input = .{ .text = "D" } });
        try expectTaCaret(r, "AB\nCD", 5, null);
        if (batched) env.cx.owner.endBatch();
        try std.testing.expectEqualStrings("AB\nCD", parent.sig.peek());
        try std.testing.expectEqual(@as(u8, 1), r.state.undo_count);

        parent.accept = false;
        _ = TaEnv.send(r, .{ .key_down = .{ .key = .delete } });
        try expectTaCaret(r, "AB\nCD", 5, null);
        try std.testing.expectEqual(@as(u8, 1), r.state.undo_count);
        _ = TaEnv.send(r, ta_undo_key);
        try expectTaCaret(r, "AB\nCD", 5, null);
        try std.testing.expectEqual(@as(u8, 1), r.state.undo_count);
        try std.testing.expectEqual(@as(u8, 0), r.state.redo_count);
        parent.accept = true;
        _ = TaEnv.send(r, ta_undo_key);
        try expectTaCaret(r, "AB\nC", 4, null);
    }
}

test "Textarea value: 组字中有推迟的外部写入时，AX 写值以 AX 的值为准" {
    inline for (.{ false, true }) |batched| {
        const env = try TaEnv.init();
        defer env.deinit();
        const v = try env.scope.createText("old", .{});
        const r = try Textarea(.{ .value = v }).mountResult(env.scope, env.cx);
        defer env.cx.freeNode(r.wrapper);
        _ = TaEnv.send(r, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
        v.set("external");
        try std.testing.expectEqualStrings("old", r.state.getText());
        if (batched) env.cx.owner.beginBatch();
        try std.testing.expect(r.state.setAccessibilityValue("typed\nline"));
        try std.testing.expectEqualStrings("typed\nline", r.state.getText());
        if (batched) env.cx.owner.endBatch();
        try std.testing.expectEqualStrings("typed\nline", r.state.getText());
        try std.testing.expectEqualStrings("typed\nline", v.peek());
        try std.testing.expect(!r.state.imeIsComposing());
        _ = TaEnv.send(r, ta_undo_key);
        try std.testing.expectEqualStrings("old", r.state.getText());
        try std.testing.expectEqualStrings("old", v.peek());
    }
}

test "Textarea value: split 拒绝——重做栈与栈满淘汰的撤销条目完整还原" {
    const env = try TaEnv.init();
    defer env.deinit();
    var parent = TaUpperParent{ .sig = try env.scope.createText("A", .{}), .reject_lower = true };
    const r = try Textarea(.{ .value = reactive.split(parent.sig, env.cx.on(TaUpperParent, &parent, TaUpperParent.write)) }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);
    const s = r.state;
    s.cursor.offset = 1;

    _ = TaEnv.send(r, .{ .text_input = .{ .text = "B" } });
    _ = TaEnv.send(r, ta_undo_key);
    try expectTaCaret(r, "A", 1, null);
    try std.testing.expectEqual(@as(u8, 1), s.redo_count);
    const redo_ptr = s.redo_stack[0].text.?.ptr;
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "c" } });
    try expectTaCaret(r, "A", 1, null);
    try std.testing.expectEqual(@as(u8, 1), s.redo_count);
    try std.testing.expectEqual(redo_ptr, s.redo_stack[0].text.?.ptr);
    _ = TaEnv.send(r, ta_redo_key);
    try expectTaCaret(r, "AB", 2, null);

    while (s.undo_count < 32) _ = TaEnv.send(r, .{ .text_input = .{ .text = "X" } });
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "X" } });
    const bottom_ptr = s.undo_stack[0].text.?.ptr;
    const top_ptr = s.undo_stack[31].text.?.ptr;
    const len_before = s.getText().len;
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "z" } });
    try std.testing.expectEqual(len_before, s.getText().len);
    try std.testing.expectEqual(@as(u8, 32), s.undo_count);
    try std.testing.expectEqual(bottom_ptr, s.undo_stack[0].text.?.ptr);
    try std.testing.expectEqual(top_ptr, s.undo_stack[31].text.?.ptr);
    try std.testing.expect(s.undo_stash.isEmpty());

    // Accepted edit clears redo stack, later rejected edits can't revive old redo entries
    _ = TaEnv.send(r, ta_undo_key);
    try std.testing.expectEqual(@as(u8, 1), s.redo_count);
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "Q" } });
    try std.testing.expectEqual(@as(u8, 0), s.redo_count);
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "q" } });
    try std.testing.expectEqual(@as(u8, 0), s.redo_count);
}

test "Textarea value: IME 提交被大写化光标在提交后；外部写入语义不变；AX 写值被改写" {
    const env = try TaEnv.init();
    defer env.deinit();
    var parent = TaUpperParent{ .sig = try env.scope.createText("AB", .{}) };
    const r = try Textarea(.{ .value = reactive.split(parent.sig, env.cx.on(TaUpperParent, &parent, TaUpperParent.write)) }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);

    r.state.cursor.offset = 1;
    env.cx.owner.beginBatch();
    _ = TaEnv.send(r, .{ .ime_preedit = .{ .text = "x", .cursor_utf8_offset = 1 } });
    _ = TaEnv.send(r, .{ .ime_commit = .{ .text = "xy" } });
    try expectTaCaret(r, "AXYB", 3, null);
    env.cx.owner.endBatch();
    try std.testing.expectEqual(@as(u8, 1), r.state.undo_count);

    parent.sig.set("one\ntwo");
    try expectTaCaret(r, "one\ntwo", 7, null);
    try std.testing.expectEqual(@as(u8, 0), r.state.undo_count);

    try std.testing.expect(r.state.setAccessibilityValue("three"));
    try expectTaCaret(r, "THREE", 5, null);
    try std.testing.expectEqualStrings("THREE", parent.sig.peek());
    try std.testing.expectEqual(@as(u8, 1), r.state.undo_count);
    r.state.undo();
    try std.testing.expectEqualStrings("one\ntwo", r.state.getText());
}

test "Textarea chrome: 标签 / 错误 / 禁用来自 signal" {
    const env = try TaEnv.init();
    defer env.deinit();
    const label = try env.scope.createText("Notes", .{});
    const err = try env.scope.createText("", .{});
    const d = try env.scope.createSignal(bool, false);
    const v = try env.scope.createText("", .{});
    const r = try Textarea(.{ .value = v, .label_text = label, .error_msg = err, .disabled = d, .rows = 3 }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);
    const a11y = &r.input.behavior.interaction.a11y.?;
    try std.testing.expectEqualStrings("Notes", a11y.label.?);
    const h0 = r.wrapper.style.height.px;

    err.set("Required");
    try std.testing.expect(r.state.has_error and a11y.invalid);
    try std.testing.expectEqual(h0 + helper_row_h, r.wrapper.style.height.px);
    label.set("");
    try std.testing.expectEqual(h0 + helper_row_h - label_row_h, r.wrapper.style.height.px);

    d.set(true);
    try std.testing.expect(a11y.disabled);
    try std.testing.expectEqual(EventResult.ignored, TaEnv.send(r, .{ .text_input = .{ .text = "x" } }));
    try std.testing.expectEqualStrings("", v.peek());
    d.set(false);
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "x" } });
    try std.testing.expectEqualStrings("x", v.peek());
}

test "textarea: mount 在任意分配点失败时不泄漏（sweep）" {
    try @import("../oom_sweep.zig").sweepMount("textarea", struct {
        fn m(scope: *Scope, cx: *Cx) anyerror!?*Node {
            return (try Textarea(.{ .value = "hello\nworld", .label_text = "Notes", .helper = "h", .width = 300 }).mountResult(scope, cx)).wrapper;
        }
    }.m);
}

test "textarea(dynamic): mount 在任意分配点失败时不泄漏（sweep）" {
    try @import("../oom_sweep.zig").sweepMount("textarea(dynamic)", struct {
        fn m(scope: *Scope, cx: *Cx) anyerror!?*Node {
            const v = try scope.createText("a\nb", .{});
            const label = try scope.createText("L", .{});
            const ph = try scope.createText("type", .{});
            const d = try scope.createSignal(bool, true);
            return (try Textarea(.{ .value = v, .label_text = label, .placeholder = ph, .disabled = d }).mountResult(scope, cx)).wrapper;
        }
    }.m);
}

test "textarea CRLF End and Delete keep the physical newline atomic without projection" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abc\r\nnext");
    var wrap = TextareaWrapMap.init(t.allocator, t.io);
    defer wrap.deinit();
    wrap.setEnabled(true, &doc);
    wrap.setWrapWidth(200, &doc);
    _ = wrap.rewrapInterpolatedAll(&doc);
    var state: TextareaState = .{ .io = t.io, .doc = &doc, .wrap_map = &wrap, .allocator = t.allocator };
    defer state.deinit();
    state.moveToLineEnd(false);
    try t.expectEqual(@as(usize, 3), state.cursor.offset);
    state.moveCursorRight(false);
    try t.expectEqual(@as(usize, 5), state.cursor.offset);
    state.moveCursorLeft(false);
    try t.expectEqual(@as(usize, 3), state.cursor.offset);
    state.deleteForward();
    try t.expectEqualStrings("abcnext", state.getText());
    state.undo();
    try t.expectEqual(@as(usize, 3), state.cursor.offset);
    try t.expectEqualStrings("abc\r\nnext", state.getText());
    // Guard against a stale or manually constructed selection bisecting CRLF.
    state.cursor.offset = 4;
    state.deleteBackward();
    try t.expectEqualStrings("abcnext", state.getText());
}

test "textarea CRLF boundary guards leave LF and intermediate soft-wrap End unchanged" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abc\nnext");
    var wrap = TextareaWrapMap.init(t.allocator, t.io);
    defer wrap.deinit();
    wrap.char_width = 8;
    wrap.setEnabled(true, &doc);
    wrap.setWrapWidth(200, &doc);
    _ = wrap.rewrapInterpolatedAll(&doc);
    var state: TextareaState = .{ .io = t.io, .doc = &doc, .wrap_map = &wrap, .allocator = t.allocator };
    defer state.deinit();
    state.moveToLineEnd(false);
    try t.expectEqual(@as(usize, 3), state.cursor.offset);
    state.moveCursorRight(false);
    try t.expectEqual(@as(usize, 4), state.cursor.offset);
    try state.setTextChecked("abcdefgh\r\nnext");
    wrap.setWrapWidth(32, &doc);
    _ = wrap.rewrapInterpolatedAll(&doc);
    state.moveToDocStart(false);
    state.moveToLineEnd(false);
    try t.expectEqual(@as(usize, 4), state.cursor.offset);
}

test "textarea accessibility lines use current wrapping and reject pending layout" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("abcdefgh\nx");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.char_width = 8;
    wm.setEnabled(true, &doc);
    wm.setWrapWidth(32, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator };
    defer state.deinit();
    const wrapped = try textareaA11yLines(&state, t.allocator);
    defer t.allocator.free(wrapped);
    try t.expectEqualSlices(u32, &.{ 0, 4, 9, 10 }, wrapped);
    wm.setWrapWidth(64, &doc);
    _ = wm.rewrapInterpolatedAll(&doc);
    const wide = try textareaA11yLines(&state, t.allocator);
    defer t.allocator.free(wide);
    try t.expectEqualSlices(u32, &.{ 0, 9, 10 }, wide);
    wm.has_interpolated_lines = true;
    try t.expectError(error.AccessibilityLayoutPending, textareaA11yLines(&state, t.allocator));
    wm.has_interpolated_lines = false;
    wm.setEnabled(false, &doc);
    try doc.setTextChecked("");
    const empty = try textareaA11yLines(&state, t.allocator);
    defer t.allocator.free(empty);
    try t.expectEqualSlices(u32, &.{0}, empty);
}

test "textarea accessibility teardown keeps scroll cells alive through owned scope disposal" {
    const allocator = std.testing.allocator;
    const cx = try Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(320, 240);
    const root = try box(cx, .{ .width = .{ .px = 320 }, .height = .{ .px = 240 } }, .{});
    cx.root = root;
    const scope = try Scope.init(allocator, null, cx.owner);
    cx.root_scope = scope;
    const mounted = try Textarea(.{ .value = "hello wrapped world", .width = 100 }).mountResult(scope, cx);
    try root.appendChild(allocator, mounted.wrapper);
    try std.testing.expect(cx.scroll_ctx_cells.items.len > 0);
    // Cx owns scope teardown. External scope.dispose() before Cx.deinit()
    // does not exercise this lifetime order and previously hid the VM crash.
}

test "accessibility caret geometry Textarea retains blank and terminal rows" {
    const t = std.testing;
    const cx = try Cx.init(t.allocator, std.testing.io);
    defer cx.deinit();
    var fonts = try core_ui.FontSystem.init(t.allocator, @import("std").testing.io);
    defer fonts.deinit();
    cx.text.setFontSystem(&fonts);
    defer cx.text.clearFontSystem();
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("A\n\n");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.rebuildAll(&doc);
    var state: TextareaState = .{ .io = @import("std").testing.io, .doc = &doc, .wrap_map = &wm, .allocator = t.allocator, .cx_ref = cx, .font_size = 16, .line_height = 20, .container_x = 11, .container_y = 13, .padding_h = 7, .padding_v = 5 };
    defer state.deinit();
    const owned = try textareaA11yCarets(&state, t.allocator);
    defer t.allocator.free(owned);
    try t.expectEqual(@as(usize, 4), owned.len);
    try t.expectEqual(@as(u32, 2), owned[2].offset);
    try t.expectEqual(@as(u32, 3), owned[3].offset);
    try t.expectEqual(@as(f32, 38), owned[2].rect.y);
    try t.expectEqual(@as(f32, 58), owned[3].rect.y);
    try t.expectEqual(@as(f32, 18), owned[2].rect.x);
    try t.expectEqual(@as(f32, 0), owned[3].rect.width);
    try t.expectEqual(@as(f32, 20), owned[3].rect.height);
    const boxes = try textareaA11yGeometry(&state, t.allocator);
    defer t.allocator.free(boxes);
    try t.expectEqual(@as(usize, 1), boxes.len);
    try t.expectEqual(@as(u32, 0), boxes[0].start);
    try t.expectEqual(@as(u32, 1), boxes[0].end);
    state.wrap_map.enabled = true;
    state.wrap_map.has_interpolated_lines = true;
    try t.expectError(error.AccessibilityLayoutPending, textareaA11yCarets(&state, t.allocator));
}

test "a11y row geometry Textarea preserves blank terminal and wrapped spans" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.setTextChecked("A\n\n");
    var map = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer map.deinit();
    var state: TextareaState = .{ .io = @import("std").testing.io, .allocator = t.allocator, .doc = &doc, .wrap_map = &map, .container_x = 11, .container_y = 13, .padding_h = 7, .padding_v = 5, .input_inner_w = 70, .line_height = 20 };
    const rows = try textareaA11yRows(&state, t.allocator);
    defer t.allocator.free(rows);
    try t.expectEqual(@as(usize, 3), rows.len);
    try t.expectEqual(@as(u32, 2), rows[1].start);
    try t.expectEqual(@as(u32, 3), rows[1].end);
    try t.expectEqual(@as(u32, 3), rows[2].start);
    try t.expectEqual(rows[2].start, rows[2].end);
    try t.expectEqual(@as(f32, 18), rows[1].rect.x);
    try t.expectEqual(@as(f32, 38), rows[1].rect.y);
    try t.expectEqual(@as(f32, 70), rows[1].rect.width);
    try doc.setTextChecked("abcdefgh\nx");
    map.char_width = 8;
    map.setEnabled(true, &doc);
    map.setWrapWidth(32, &doc);
    _ = map.rewrapInterpolatedAll(&doc);
    const wrapped = try textareaA11yRows(&state, t.allocator);
    defer t.allocator.free(wrapped);
    try t.expectEqual(@as(usize, 3), wrapped.len);
    try t.expectEqual(@as(u32, 0), wrapped[0].start);
    try t.expectEqual(@as(u32, 4), wrapped[0].end);
    try t.expectEqual(@as(u32, 4), wrapped[1].start);
    try t.expectEqual(@as(u32, 9), wrapped[1].end);
    try t.expectEqual(@as(u32, 9), wrapped[2].start);
    try t.expectEqual(@as(u32, 10), wrapped[2].end);
    map.has_interpolated_lines = true;
    try t.expectError(error.AccessibilityLayoutPending, textareaA11yRows(&state, t.allocator));
}

test "Textarea Home End navigation retains shift anchor and UTF8 offsets" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    doc.setText("abc\n你de\nxyz");
    var wm = TextareaWrapMap.init(t.allocator, @import("std").testing.io);
    defer wm.deinit();
    wm.rebuildAll(&doc);
    var state: TextareaState = .{ .io = @import("std").testing.io, .allocator = t.allocator, .doc = &doc, .wrap_map = &wm };
    defer state.deinit();
    state.cursor.offset = 7;
    try t.expect(state.handleKeyDown(.home, .{}));
    try t.expectEqual(@as(usize, 4), state.cursor.offset);
    try t.expect(state.handleKeyDown(.end, .{ .shift = true }));
    try t.expectEqual(@as(usize, 9), state.cursor.offset);
    try t.expectEqual(@as(?usize, 4), state.cursor.anchor);
    try t.expect(state.handleKeyDown(.home, .{ .ctrl = true, .shift = true }));
    try t.expectEqual(@as(usize, 0), state.cursor.offset);
    try t.expectEqual(@as(?usize, 4), state.cursor.anchor);
    try t.expect(state.handleKeyDown(.end, .{ .ctrl = true }));
    try t.expectEqual(doc.totalLength(), state.cursor.offset);
    try t.expectEqual(@as(?usize, null), state.cursor.anchor);
}

test "IME textarea surrounding deletion preserves selected bytes and cursor direction" {
    const t = std.testing;
    var doc = TextareaDocument.init(t.allocator);
    defer doc.deinit();
    try doc.insertAt(0, "A你SEL好Z");
    var wrap = TextareaWrapMap.init(t.allocator, t.io);
    defer wrap.deinit();
    var state: TextareaState = .{ .io = t.io, .allocator = t.allocator, .doc = &doc, .wrap_map = &wrap };
    defer state.deinit();
    state.cursor.offset = 4;
    state.cursor.anchor = 7;
    try state.handleImeDeleteSurrounding(3, 3);
    try t.expectEqualStrings("ASELZ", state.getText());
    try t.expectEqual(@as(usize, 1), state.cursor.offset);
    try t.expectEqual(@as(?usize, 4), state.cursor.anchor);
    try state.handleImeDeleteSurrounding(2, 0);
    try t.expectEqualStrings("ASELZ", state.getText());
    state.handleImePreedit("你好吗", 3);
    state.setImeAttributes(false, 6);
    try t.expect(!state.ime_cursor_visible);
    try t.expectEqual(@as(usize, 3), state.effectiveImeCursorOffset());
    state.clearImePreedit();
    try t.expect(state.ime_cursor_visible);
}

test "native editor bridge owns keyboard IME AX undo and rejection without a second snapshot" {
    const t = std.testing;
    const env = try TaEnv.init();
    defer env.deinit();
    const T = TextareaState.Transactions;
    const Spy = struct {
        edits: usize = 0,
        reject: bool = false,
        undos: usize = 0,
        redos: usize = 0,
        before: T.Selection = .{ .head = 0, .anchor = 0 },
        fn edit(raw: *anyopaque, e: T.Edit) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.reject) return error.StaleLease;
            self.edits += 1;
            self.before = e.before;
        }
        fn committed(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.reject) return error.StaleLease;
        }
        fn history(raw: *anyopaque, s: *TextareaState, redo: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (redo) {
                try s.applyHistory(&.{.{ .start = 1, .end = 4, .text = "字" }}, .{ .anchor = 4, .head = 4 }, raw, committed);
                self.redos += 1;
            } else {
                try s.applyHistory(&.{.{ .start = 1, .end = 4, .text = "汉" }}, self.before, raw, committed);
                self.undos += 1;
            }
        }
    };
    var spy = Spy{};
    const options = T{ .context = &spy, .replace = Spy.edit, .history = Spy.history };
    const signal = try env.scope.createText("a汉b", .{});
    const r = try Textarea(.{ .value = signal, .transactions = options }).mountResult(env.scope, env.cx);
    defer env.cx.freeNode(r.wrapper);
    const s = r.state;
    try t.expect(s.setAccessibilitySelection(5, 1));
    _ = TaEnv.send(r, .{ .ime_preedit = .{ .text = "zi", .cursor_utf8_offset = 2, .replace_start_utf8 = 1, .replace_end_utf8 = 4 } });
    try t.expectEqual(@as(usize, 0), spy.edits);
    try t.expectEqualStrings("a汉b", s.getText());
    _ = TaEnv.send(r, .{ .ime_commit = .{ .text = "字", .replace_start_utf8 = 1, .replace_end_utf8 = 4 } });
    try t.expectEqual(@as(usize, 1), spy.edits);
    try t.expectEqual(T.Selection{ .anchor = 5, .head = 1 }, spy.before);
    try t.expectEqualStrings("a字b", s.getText());
    try t.expectEqualStrings("a汉b", signal.peek());
    try t.expectEqual(@as(u8, 0), s.undo_count);
    _ = TaEnv.send(r, ta_undo_key);
    try expectTaCaret(r, "a汉b", 1, 5);
    _ = TaEnv.send(r, ta_redo_key);
    try expectTaCaret(r, "a字b", 4, null);
    try t.expectEqual(@as(usize, 1), spy.undos);
    try t.expectEqual(@as(usize, 1), spy.redos);
    const rev = s.doc.revision;
    spy.reject = true;
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .delete } });
    _ = TaEnv.send(r, ta_undo_key);
    try t.expect(!s.setAccessibilityValue("denied"));
    try t.expectEqual(rev, s.doc.revision);
    try expectTaCaret(r, "a字b", 4, null);
    spy.reject = false;
    s.setReadOnly(true);
    _ = TaEnv.send(r, .{ .text_input = .{ .text = "no" } });
    _ = TaEnv.send(r, ta_undo_key);
    try t.expect(!s.setAccessibilityValue("no"));
    try t.expect(s.setAccessibilitySelection(0, 1));
    try t.expectEqualStrings("a", s.getSelectedText().?);
    try t.expectEqual(@as(usize, 1), spy.edits);
    try t.expectEqual(rev, s.doc.revision);
    s.setReadOnly(false);
    try s.replaceRangeWithSelection(0, 1, "AB", .{ .anchor = 2, .head = 0 });
    try expectTaCaret(r, "AB字b", 0, 2);
    try t.expectEqual(@as(usize, 2), spy.edits);
    try t.expectEqual(@as(u8, 0), s.undo_count);
}

test "native editor bridge batch deltas preserve line geometry and reject before publication" {
    const T = TextareaState.Transactions;
    const Hooks = struct {
        fail: bool = false,
        fn edit(_: *anyopaque, _: T.Edit) !void {}
        fn hist(_: *anyopaque, _: *TextareaState, _: bool) !void {}
        fn accept(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail) return error.Denied;
        }
    };
    var owner = Hooks{};
    var doc = TextareaDocument.init(std.testing.allocator);
    defer doc.deinit();
    try doc.setTextChecked("a\r\nbc\n丁d\n");
    var wm = TextareaWrapMap.init(std.testing.allocator, std.testing.io);
    defer wm.deinit();
    var s: TextareaState = .{ .io = std.testing.io, .doc = &doc, .wrap_map = &wm, .allocator = std.testing.allocator, .transactions = .{ .context = &owner, .replace = Hooks.edit, .history = Hooks.hist } };
    defer s.deinit();
    const edits = [_]T.Replacement{ .{ .start = 0, .end = 1, .text = "AB" }, .{ .start = 4, .end = 6, .text = "\n\n" } };
    const after: T.Selection = .{ .anchor = 2, .head = 0 };
    owner.fail = true;
    try std.testing.expectError(error.Denied, s.applyHistory(&edits, after, &owner, Hooks.accept));
    try std.testing.expectEqualStrings("a\r\nbc\n丁d\n", doc.getText());
    owner.fail = false;
    try s.applyHistory(&edits, after, &owner, Hooks.accept);
    try std.testing.expectEqualStrings("AB\r\nb\n\n丁d\n", doc.getText());
    try std.testing.expectEqualSlices(usize, &.{ 0, 4, 6, 7, 12 }, doc.line_starts.items);
    const rev = doc.revision;
    try std.testing.expectError(error.InvalidReplacement, s.replaceRangeChecked(8, 9, "x"));
    try std.testing.expectError(error.InvalidSelection, s.replaceRangeWithSelection(0, 0, "", .{ .anchor = 8, .head = 8 }));
    try std.testing.expectEqual(rev, doc.revision);
}

test "native editor bridge renders supplied line with native caret, raw source and no second parser" {
    const t = std.testing;
    const env = try TaEnv.init();
    defer env.deinit();
    var fonts = try core_ui.FontSystem.init(t.allocator, t.io);
    defer fonts.deinit();
    env.cx.text.setFontSystem(&fonts);
    defer env.cx.text.clearFontSystem();
    const Hook = struct {
        raw: bool = false,
        calls: usize = 0,
        fn project(ctx: *anyopaque, _: Allocator, req: TextareaState.Projection.Line) !?@import("../markdown/mod.zig").LiveLine {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.raw or !std.mem.eql(u8, req.raw, "[ab]") or req.caret == req.start + 1) return null;
            return .{ .text = "ab", .spans = &.{}, .font_size = req.options.base_font_size, .edits = &.{
                .{ .source_start = 0, .source_end = 1, .display_start = 0, .display_end = 0 },
                .{ .source_start = 3, .source_end = 4, .display_start = 2, .display_end = 2 },
            } };
        }
        fn frame(cx: *Cx) void {
            for (0..3) |_| {
                cx.advanceFrameClock();
                cx.layout();
                _ = cx.render();
            }
        }
        fn row(s: *TextareaState, index: usize) ![]const u8 {
            const list = s.vl_state.?;
            for (list.pool_bindings, list.pool_nodes) |binding, node| {
                if (binding == index) return node.getText().?.content;
            }
            return error.RowMissing;
        }
    };
    var hook = Hook{};
    const provider = TextareaState.Projection{ .context = &hook, .project = Hook.project };
    const r = try Textarea(.{ .value = "[ab]\n**literal**", .rows = 8, .live_markdown = @as(MarkdownOptions, .{}), .projection = provider }).mountResult(env.scope, env.cx);
    try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
    Hook.frame(env.cx);
    try t.expect(hook.calls > 0);
    try t.expectEqualStrings("ab", try Hook.row(r.state, 0));
    try t.expectEqualStrings("**literal**", try Hook.row(r.state, 1));
    const visual = r.state.visualLineForSegment(0, 4, 0) orelse return error.MissingGeometry;
    try t.expect(visual.line.width > 0);
    try t.expectEqual(@as(usize, 1), visual.line.caret_stops[0].position.byte.value);
    r.state.focused = true;
    _ = r.state.setAccessibilitySelection(1, 1);
    Hook.frame(env.cx);
    try t.expectEqualStrings("[ab]", try Hook.row(r.state, 0));
    _ = r.state.setAccessibilitySelection(2, 2);
    Hook.frame(env.cx);
    try t.expectEqualStrings("ab", try Hook.row(r.state, 0));
    hook.raw = true;
    r.state.invalidateProjection();
    Hook.frame(env.cx);
    try t.expectEqualStrings("[ab]", try Hook.row(r.state, 0));
    try t.expectEqualStrings("[ab]\n**literal**", r.state.getText());
    try t.expectEqual(@as(usize, 2), r.state.cursor.offset);
}

test "native editor bridge structural cell nodes share aligned pointer and accessibility geometry" {
    const t = std.testing;
    const P = TextareaState.Projection;
    const env = try TaEnv.init();
    defer env.deinit();
    var fonts = try core_ui.FontSystem.init(t.allocator, t.io);
    defer fonts.deinit();
    env.cx.text.setFontSystem(&fonts);
    defer env.cx.text.clearFontSystem();
    const Hooks = struct {
        raw: bool = false,
        fn project(_: *anyopaque, _: Allocator, _: P.Line) !?@import("../markdown/mod.zig").LiveLine {
            return null;
        }
        fn row(ctx: *anyopaque, a: Allocator, req: P.Line, _: f32) !?P.Row {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.raw or req.index != 0) return null;
            const cells = try a.dupe(P.Cell, &.{
                .{ .start = req.start + 1, .end = req.start + 4, .left = 12, .width = 80 },
                .{ .start = req.start + 5, .end = req.start + 9, .left = 108, .width = 96, .alignment = .right },
            });
            return .{ .cells = cells };
        }
        fn divider(ctx: *anyopaque, req: P.Line) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return !self.raw and req.index == 1;
        }
        fn frames(cx: *Cx) void {
            for (0..3) |_| {
                cx.advanceFrameClock();
                cx.layout();
                _ = cx.render();
            }
        }
        fn item(s: *TextareaState, i: usize) !*Node {
            const vl = s.vl_state.?;
            for (vl.pool_bindings, vl.pool_nodes) |bound, n| if (bound == i) return n;
            return error.NoRow;
        }
    };
    var h = Hooks{};
    const source = "|cat|字Z|\n|---|---|\nend";
    const proj = P{ .context = &h, .project = Hooks.project, .row = Hooks.row, .is_separator = Hooks.divider };
    const r = try Textarea(.{ .value = source, .projection = proj, .live_markdown = @as(MarkdownOptions, .{}), .rows = 6, .width = @as(f32, 500) }).mountResult(env.scope, env.cx);
    try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
    const s = r.state;
    Hooks.frames(env.cx);
    const row = try Hooks.item(s, 0);
    try t.expectEqual(@as(usize, 2), row.children.items.len);
    try t.expectEqualStrings("cat", row.children.items[0].getText().?.content);
    const second = row.children.items[1].children.items[0];
    try t.expectEqualStrings("字Z", second.getText().?.content);
    try t.expectApproxEqAbs(@as(f32, 1), s.vl_state.?.itemHeight(1), 0.01);
    try t.expectEqualStrings("textarea.separator", (try Hooks.item(s, 1)).children.items[0].meta.ownership.meta.test_id.?);
    const visual = s.visualLineForSegment(0, 10, 0) orelse return error.MissingGeometry;
    const x = visual.caretX(5, .downstream);
    try t.expect(x > 108 and x < 204);
    const screen_x = s.container_x + s.padding_h + x;
    const screen_y = s.container_y + s.padding_v + s.line_height / 2;
    try t.expectApproxEqAbs(screen_x, second.globalRect().x, 0.51);
    try t.expectEqual(@as(usize, 5), s.hitTestAt(screen_x, screen_y));
    var ax: core_ui.A11yRect = undefined;
    try t.expect(textareaA11yFrame(s, 5, 5, &ax));
    try t.expectApproxEqAbs(screen_x, ax.x, 0.51);
    s.focused = true;
    _ = s.setAccessibilitySelection(12, 12);
    Hooks.frames(env.cx);
    try t.expectApproxEqAbs(s.line_height, s.vl_state.?.itemHeight(1), 0.01);
    try t.expectEqualStrings("|---|---|", (try Hooks.item(s, 1)).getText().?.content);
    h.raw = true;
    s.invalidateProjection();
    Hooks.frames(env.cx);
    try t.expectEqualStrings("|cat|字Z|", (try Hooks.item(s, 0)).getText().?.content);
    try t.expectEqualStrings(source, s.getText());
    try t.expectEqual(@as(usize, 12), s.cursor.offset);
}

test "native editor bridge pans only the projected group and keyboard follows offscreen source" {
    const t = std.testing;
    const P = TextareaState.Projection;
    const env = try TaEnv.init();
    defer env.deinit();
    var fonts = try core_ui.FontSystem.init(t.allocator, t.io);
    defer fonts.deinit();
    env.cx.text.setFontSystem(&fonts);
    defer env.cx.text.clearFontSystem();
    const Hooks = struct {
        fn project(_: *anyopaque, _: Allocator, _: P.Line) !?@import("../markdown/mod.zig").LiveLine {
            return null;
        }
        fn row(_: *anyopaque, a: Allocator, l: P.Line, _: f32) !?P.Row {
            if (l.raw.len < 1 or l.raw[0] != '|') return null;
            if (l.index == 2) return .{ .group = 0, .cells = try a.dupe(P.Cell, &.{.{ .start = l.start + 1, .end = l.start + 5, .left = 10, .width = 65 }}) };
            if (l.raw.len < 10) return null;
            return .{ .group = 0, .cells = try a.dupe(P.Cell, &.{
                .{ .start = l.start + 1, .end = l.start + 5, .left = 10, .width = 86 },
                .{ .start = l.start + 6, .end = l.start + l.raw.len - 1, .left = 420, .width = 96 },
            }) };
        }
        fn frames(cx: *Cx) void {
            for (0..3) |_| {
                cx.advanceFrameClock();
                cx.layout();
                _ = cx.render();
            }
        }
        fn node(s: *TextareaState, n: usize) !*Node {
            const vl = s.vl_state.?;
            for (vl.pool_bindings, vl.pool_nodes) |idx, item| if (idx == n) return item;
            return error.MissingRow;
        }
        fn viewport(s: *TextareaState, index: usize) !live_markdown.Presentation.Pan {
            const p = &s.markdown.?;
            const row_ = (try p.cells(s.doc, index, s.wrap_map.wrap_width)) orelse return error.MissingProjection;
            return p.viewOf(s.doc, index, row_, s.wrap_map.wrap_width);
        }
    };
    var ctx: u8 = 0;
    const raw = "|left|right|\n|east|south-long-cell-at-the-end-of-this-wide-column|\n|tiny|\nordinary";
    const r = try Textarea(.{ .value = raw, .projection = P{ .context = &ctx, .project = Hooks.project, .row = Hooks.row }, .live_markdown = @as(MarkdownOptions, .{}), .rows = 6, .width = @as(f32, 260) }).mountResult(env.scope, env.cx);
    try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
    const s = r.state;
    Hooks.frames(env.cx);
    try t.expectEqual(@as(usize, 1), (try Hooks.node(s, 0)).children.items.len);
    try t.expectEqualStrings("left", (try Hooks.node(s, 0)).children.items[0].getText().?.content);
    var ax: core_ui.A11yRect = undefined;
    try t.expect(!textareaA11yFrame(s, 6, 6, &ax));
    const sy = s.container_y + s.padding_v + s.line_height / 2;
    // A real gesture over the table scrolls *all its rows*, not the document.
    const old_rev = s.doc.revision;
    const old_head = s.cursor.offset;
    try t.expectEqual(EventResult.handled, TaEnv.send(r, .{ .scroll = .{ .dx = -1000, .dy = 0, .x = s.container_x + s.padding_h + 40, .y = sy } }));
    Hooks.frames(env.cx);
    const pan = (try Hooks.viewport(s, 0)).x;
    try t.expect(pan > 100);
    try t.expectApproxEqAbs(pan, (try Hooks.viewport(s, 1)).x, 0.01);
    try t.expectEqual(@as(usize, 1), (try Hooks.node(s, 0)).children.items.len);
    const col = (try Hooks.node(s, 0)).children.items[0];
    try t.expectEqualStrings("right", col.getText().?.content);
    try t.expectEqual(@as(usize, 6), s.hitTestAt(col.globalRect().x + 0.5, sy));
    try t.expect(textareaA11yFrame(s, 6, 6, &ax));
    try t.expectApproxEqAbs(col.globalRect().x, ax.x, 0.55);
    try t.expectEqual(old_head, s.cursor.offset);
    try t.expectEqual(old_rev, s.doc.revision);
    try t.expect(!s.panRow(3, 100));
    // A short row stays in the same world even when all of it is offscreen.
    try t.expectApproxEqAbs(pan, (try Hooks.viewport(s, 2)).x, 0.01);
    try t.expectEqual(@as(usize, 0), (try Hooks.node(s, 2)).children.items.len);
    try t.expect(s.panRow(2, -15));
    try t.expectApproxEqAbs(pan - 15, (try Hooks.viewport(s, 0)).x, 0.01);
    s.focused = true;
    _ = s.setAccessibilitySelection(5, 5);
    Hooks.frames(env.cx);
    const first = (try Hooks.viewport(s, 0)).x;
    try t.expect(first < pan);
    _ = TaEnv.send(r, .{ .key_down = .{ .key = .right } });
    Hooks.frames(env.cx);
    try t.expectEqual(@as(usize, 6), s.cursor.offset);
    try t.expect((try Hooks.viewport(s, 0)).x > first);
    // A long cell additionally pans its own clipped contents. End caret remains
    // inside the viewport, and no text/cursor bytes are consumed by pan state.
    const tail = std.mem.indexOf(u8, raw, "|\n|tiny|").?;
    _ = s.setAccessibilitySelection(@intCast(tail), @intCast(tail));
    Hooks.frames(env.cx);
    try t.expect((try Hooks.viewport(s, 1)).cell_x > 20);
    try t.expect(textareaA11yFrame(s, @intCast(tail), @intCast(tail), &ax));
    try t.expect(ax.x >= s.container_x + s.padding_h);
    try t.expect(ax.x <= s.container_x + s.padding_h + s.wrap_map.wrap_width);
    try t.expectEqualStrings(raw, s.getText());
    try t.expectEqual(old_rev, s.doc.revision);
    // VoiceOver scrolls its examined range independently of editing focus.
    try t.expect(textareaA11yScroll(s, 1, 1, true));
    Hooks.frames(env.cx);
    try t.expect(textareaA11yFrame(s, 1, 1, &ax));
    try t.expectEqual(tail, s.cursor.offset);
    try t.expectEqual(old_rev, s.doc.revision);
}

test "native editor bridge opt-in menu blur preserves reversed selection without changing ordinary inputs" {
    const t = std.testing;
    const env = try TaEnv.init();
    defer env.deinit();
    inline for (.{ true, false }) |keep| {
        const r = try Textarea(.{ .value = "a字c", .preserve_selection_on_blur = keep }).mountResult(env.scope, env.cx);
        try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
        const n = r.state.input_container_node.?;
        n.behavior.events.on_focus.?.invoke();
        try t.expect(r.state.setAccessibilitySelection(4, 1));
        const head = r.state.cursor.offset;
        const anchor = r.state.cursor.anchor.?;
        const rev = r.state.doc.revision;
        n.behavior.events.on_blur.?.invoke();
        try t.expect(!r.state.focused);
        try t.expectEqual(if (keep) @as(?usize, anchor) else null, r.state.cursor.anchor);
        n.behavior.events.on_focus.?.invoke();
        try t.expect(r.state.focused);
        try t.expectEqual(head, r.state.cursor.offset);
        try t.expectEqual(if (keep) @as(?usize, anchor) else null, r.state.cursor.anchor);
        try t.expectEqual(rev, r.state.doc.revision);
    }
}

test "native editor bridge large document mount defers offscreen projection" {
    const t = std.testing;
    const env = try TaEnv.init();
    defer env.deinit();
    const Hooks = struct {
        calls: usize = 0,
        fn project(raw: *anyopaque, _: Allocator, _: TextareaState.Projection.Line) !?@import("../markdown/mod.zig").LiveLine {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return null;
        }
    };
    var h = Hooks{};
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(t.allocator);
    for (0..2048) |_| try source.appendSlice(t.allocator, "sample row\n");
    const r = try Textarea(.{ .value = source.items, .rows = 6, .width = @as(f32, 400), .live_markdown = @as(MarkdownOptions, .{}), .projection = TextareaState.Projection{ .context = &h, .project = Hooks.project } }).mountResult(env.scope, env.cx);
    try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
    try t.expect(r.state.wrap_map.has_interpolated_lines);
    try t.expect(h.calls <= 16);
    try t.expectEqual(@as(usize, 2049), r.state.doc.lineCount());
    try t.expectEqualStrings(source.items, r.state.getText());
}

test "native editor bridge AX reveal refines the requested offscreen row independently" {
    const t = std.testing;
    const env = try TaEnv.init();
    defer env.deinit();
    const Project = struct {
        fn line(_: *anyopaque, _: Allocator, _: TextareaState.Projection.Line) !?@import("../markdown/mod.zig").LiveLine {
            return null;
        }
    };
    const row_source = "A wide line with Chinese 字 and enough source to wrap on several visual rows.\n";
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(t.allocator);
    for (0..2048) |_| try source.appendSlice(t.allocator, row_source);
    var provider: u8 = 0;
    const r = try Textarea(.{
        .value = source.items,
        .rows = 6,
        .width = @as(f32, 360),
        .live_markdown = @as(MarkdownOptions, .{}),
        .projection = .{ .context = &provider, .project = Project.line },
    }).mountResult(env.scope, env.cx);
    try env.cx.root.?.appendChild(env.cx.allocator, r.wrapper);
    const s = r.state;
    const target: usize = 1600 * row_source.len + "A wide line ".len;
    const physical_line = s.doc.offsetToLineCol(target).line;
    try t.expect(s.wrap_map.line_wraps.items[physical_line].is_interpolated);
    try t.expect(s.setAccessibilitySelection(11, 2));
    try t.expect(textareaA11yScroll(s, @intCast(target), @intCast(target), true));
    applyTextareaA11yScroll(s);
    try t.expect(s.a11y_scroll_request != null);
    for (0..3) |_| {
        env.cx.advanceFrameClock();
        env.cx.layout();
        _ = env.cx.render();
    }
    try t.expect(s.a11y_scroll_request == null);
    try t.expect(!s.wrap_map.line_wraps.items[physical_line].is_interpolated);
    try t.expectEqual(@as(?usize, 11), s.cursor.anchor);
    try t.expectEqual(@as(usize, 2), s.cursor.offset);
    var frame: core_ui.A11yRect = undefined;
    try t.expect(textareaA11yFrame(s, @intCast(target), @intCast(target), &frame));
    const viewport = r.input.globalRect();
    if (frame.y < viewport.y - 1 or frame.y >= viewport.y + viewport.h) {
        const list = s.vl_state.?;
        std.debug.print("projected AX reveal frame={any}, viewport={any}, visible={any}, scroll={d}, max={d}, map={any}\n", .{ frame, viewport, list.visibleRange(), list.scroll_state.scroll_y, list.scroll_state.maxScrollY(), s.wrap_map.bufferToDisplay(physical_line, 0) });
        return error.TestUnexpectedResult;
    }
}
