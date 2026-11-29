//! Editable Markdown source. Byte offsets refer to the original UTF-8, never to
//! rendered text. The gap and its line index follow the edit cursor. Adjacent
//! typing does not copy the document, renumber subsequent lines, or snapshot it.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_bytes = 8 * 1024 * 1024;
pub const max_edits_per_action = 4096;
const max_history_actions = 64;
const max_history_bytes = 2 * max_bytes;

pub const Scope = struct {
    library_id: [16]u8,
    note_id: [16]u8,
    session_id: u64,
    session_generation: u64,
    lease_epoch: u64,

    pub fn fromLease(lease: anytype) Scope {
        return .{ .library_id = lease.key.library_id.bytes, .note_id = lease.key.note_id.bytes, .session_id = @backingInt(lease.owner.session_id), .session_generation = lease.owner.generation, .lease_epoch = lease.epoch };
    }
};
pub const Stamp = struct { scope: Scope, revision: u64 };
pub const Range = struct { start: usize, end: usize };
pub const Selection = struct {
    anchor: usize,
    head: usize,

    pub fn caret(at: usize) Selection {
        return .{ .anchor = at, .head = at };
    }
    pub fn ordered(self: Selection) Range {
        return .{ .start = @min(self.anchor, self.head), .end = @max(self.anchor, self.head) };
    }
};
pub const Replacement = struct { range: Range, text: []const u8 };
pub const Position = struct { line: usize, byte_column: usize };
pub const Line = struct { content: Range, ending: Range };
pub const Change = struct {
    before: Stamp,
    after: Stamp,
    old_range: Range,
    new_range: Range,
    selection: Selection,

    pub fn changed(self: Change) bool {
        return self.before.revision != self.after.revision;
    }
};

/// Read immediately, not across calls which may edit/reserve. No allocation.
pub const Slices = struct {
    first: []const u8,
    second: []const u8,

    pub fn copyTo(self: Slices, dest: []u8) void {
        std.debug.assert(dest.len == self.first.len + self.second.len);
        @memcpy(dest[0..self.first.len], self.first);
        @memcpy(dest[self.first.len..], self.second);
    }
    pub fn eql(self: Slices, other: []const u8) bool {
        return self.first.len + self.second.len == other.len and
            std.mem.eql(u8, self.first, other[0..self.first.len]) and std.mem.eql(u8, self.second, other[self.first.len..]);
    }
};

pub const Metrics = struct {
    text_bytes_moved: u64 = 0,
    line_markers_moved: u64 = 0,
    line_bytes_examined: u64 = 0,
    snapshot_calls: u64 = 0,
    linear_read_moves: u64 = 0,
    snapshot_bytes: u64 = 0,
};

const Operation = struct { old_start: usize, new_start: usize, bytes_at: usize, old_len: usize, new_len: usize };
const Record = struct {
    ops: []Operation,
    bytes: []u8,
    before: Selection,
    after: Selection,

    fn deinit(self: Record, a: Allocator) void {
        a.free(self.ops);
        a.free(self.bytes);
    }
    fn cost(self: Record) usize {
        return self.bytes.len + self.ops.len * @sizeOf(Operation);
    }
};

/// Borrowed until the next text transaction. Replacements are in the current
/// document's coordinates and sorted ascending. For a batch, stage all changes
/// before publishing, or apply them right-to-left. Treat this as one user action.
pub const HistoryPreview = struct {
    record: *const Record,
    reverse: bool,

    pub fn count(self: HistoryPreview) usize {
        return self.record.ops.len;
    }
    pub fn replacement(self: HistoryPreview, i: usize) Replacement {
        const o = self.record.ops[i];
        const old = self.record.bytes[o.bytes_at..][0..o.old_len];
        const new = self.record.bytes[o.bytes_at + o.old_len ..][0..o.new_len];
        return if (self.reverse)
            .{ .range = .{ .start = o.new_start, .end = o.new_start + new.len }, .text = old }
        else
            .{ .range = .{ .start = o.old_start, .end = o.old_start + old.len }, .text = new };
    }
    pub fn opposite(self: HistoryPreview) HistoryPreview {
        return .{ .record = self.record, .reverse = !self.reverse };
    }
    /// Carry an untouched anchor through these edits. A zero-width anchor
    /// sticks to the left at a coincident insertion; edits THROUGH it cancel it.
    pub fn mapUntouched(self: HistoryPreview, original: Range) ?Range {
        var r = original;
        var i = self.count();
        while (i > 0) {
            i -= 1;
            const e = self.replacement(i);
            if (r.end <= e.range.start) continue;
            if (r.start < e.range.end) return null;
            const after = e.range.start + e.text.len;
            r = .{ .start = after + (r.start - e.range.end), .end = after + (r.end - e.range.end) };
        }
        return r;
    }
    pub fn selection(self: HistoryPreview) Selection {
        return if (self.reverse) self.record.before else self.record.after;
    }
};

const MarkedText = struct { range: Range, text: []u8, selection: Selection };
pub const Preedit = struct { range: Range, text: []const u8, selection: Selection };

/// For newline markers on the right, store distance from EOF, not an absolute
/// offset. Inserting at the caret therefore never walks all following lines.
fn Gap(comptime T: type) type {
    return struct {
        data: []T = &.{},
        lo: usize = 0,
        hi: usize = 0,

        fn len(g: @This()) usize {
            return g.lo + (g.data.len - g.hi);
        }
        fn reserve(g: *@This(), a: Allocator, need: usize, limit: usize) !usize {
            if (g.data.len >= need) return 0;
            const cap = @min(limit, @max(need, g.data.len + g.data.len / 2 + 32));
            const next = try a.alloc(T, cap);
            const suffix = g.data[g.hi..];
            @memcpy(next[0..g.lo], g.data[0..g.lo]);
            @memcpy(next[cap - suffix.len ..], suffix);
            const copied = g.len();
            a.free(g.data);
            g.data = next;
            g.hi = cap - suffix.len;
            return copied;
        }
    };
}

pub const Document = struct {
    allocator: Allocator,
    scope: Scope,
    revision: u64,
    selection: Selection = .{ .anchor = 0, .head = 0 },
    text: Gap(u8) = .{},
    marks: Gap(u32) = .{},
    history: std.ArrayList(Record) = .empty,
    history_cursor: usize = 0,
    history_cost: usize = 0,
    marked: ?MarkedText = null,
    metrics: Metrics = .{},

    /// The supplied revision is the draft's body generation, not a title edit
    /// counter. A remounted/replaced lease gets its own instance, never old undo.
    pub fn init(a: Allocator, scope: Scope, revision: u64, source: []const u8) !Document {
        if (revision == 0) return error.InvalidRevision;
        if (source.len > max_bytes) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        var self: Document = .{ .allocator = a, .scope = scope, .revision = revision };
        errdefer self.deinit();
        _ = try self.text.reserve(a, source.len, max_bytes);
        @memcpy(self.text.data[self.text.data.len - source.len ..], source);
        self.text.hi = self.text.data.len - source.len;
        var count: usize = 0;
        for (source, 0..) |b, i| if (endsLine(b, if (i + 1 == source.len) null else source[i + 1])) {
            count += 1;
        };
        _ = try self.marks.reserve(a, count, max_bytes);
        self.marks.hi = self.marks.data.len - count;
        var at = self.marks.hi;
        for (source, 0..) |b, i| if (endsLine(b, if (i + 1 == source.len) null else source[i + 1])) {
            self.marks.data[at] = @intCast(source.len - 1 - i);
            at += 1;
        };
        return self;
    }
    pub fn deinit(self: *Document) void {
        self.discardMarked();
        for (self.history.items) |rec| rec.deinit(self.allocator);
        self.history.deinit(self.allocator);
        self.allocator.free(self.text.data);
        self.allocator.free(self.marks.data);
        self.* = undefined;
    }
    pub fn stamp(self: *const Document) Stamp {
        return .{ .scope = self.scope, .revision = self.revision };
    }
    fn check(self: *const Document, expected: Stamp) !void {
        if (!std.meta.eql(self.scope, expected.scope)) return error.WrongDocument;
        if (self.revision != expected.revision) return error.StaleRevision;
    }
    pub fn len(self: *const Document) usize {
        return self.text.len();
    }
    pub fn byteAt(self: *const Document, pos: usize) ?u8 {
        if (pos >= self.len()) return null;
        return self.text.data[if (pos < self.text.lo) pos else self.text.hi + (pos - self.text.lo)];
    }
    pub fn isBoundary(self: *const Document, pos: usize) bool {
        return pos <= self.len() and (pos == self.len() or !continuation(self.byteAt(pos).?));
    }
    fn checkRange(self: *const Document, r: Range) !void {
        if (r.start > r.end or r.end > self.len()) return error.InvalidRange;
        if (!self.isBoundary(r.start) or !self.isBoundary(r.end)) return error.InvalidUtf8Boundary;
    }
    pub fn slices(self: *const Document, r: Range) !Slices {
        try self.checkRange(r);
        return self.sliceRaw(r.start, r.end);
    }
    fn sliceRaw(self: *const Document, start: usize, end: usize) Slices {
        const g = &self.text;
        return .{ .first = g.data[@min(start, g.lo)..@min(end, g.lo)], .second = g.data[g.hi + (start -| g.lo) .. g.hi + (end -| g.lo)] };
    }
    /// Explicit contiguous borrow for older, read-only consumers. No second
    /// body or per-revision cache; move the shorter side only when necessary.
    /// Other borrowed segments expire. Typing and metadata paths use slices().
    pub fn borrowText(self: *Document) []const u8 {
        if (self.text.lo != 0 and self.text.hi != self.text.data.len) {
            self.moveTo(if (self.text.lo <= self.text.data.len - self.text.hi) 0 else self.len());
            self.metrics.linear_read_moves +|= 1;
        }
        return if (self.text.lo != 0) self.text.data[0..self.text.lo] else self.text.data[self.text.hi..];
    }
    /// A deliberate ownership boundary for persistence or revision-tagged
    /// background parsing. A stable contiguous copy is never made by apply().
    pub fn snapshot(self: *Document, a: Allocator) ![]u8 {
        const out = try a.alloc(u8, self.len());
        self.sliceRaw(0, self.len()).copyTo(out);
        self.metrics.snapshot_calls +|= 1;
        self.metrics.snapshot_bytes +|= out.len;
        return out;
    }
    pub fn setSelection(self: *Document, expected: Stamp, s: Selection) !void {
        try self.check(expected);
        try self.checkRange(s.ordered());
        self.selection = s;
    }

    pub fn lineCount(self: *const Document) usize {
        return self.marks.len() + 1;
    }
    fn markAt(self: *const Document, index: usize) usize {
        const m = &self.marks;
        if (index < m.lo) return m.data[index];
        return self.len() - 1 - m.data[m.hi + (index - m.lo)];
    }
    pub fn line(self: *const Document, index: usize) !Line {
        if (index >= self.lineCount()) return error.InvalidLine;
        const start = if (index == 0) 0 else self.markAt(index - 1) + 1;
        if (index == self.marks.len()) return .{ .content = .{ .start = start, .end = self.len() }, .ending = .{ .start = self.len(), .end = self.len() } };
        const last = self.markAt(index);
        const term = if (last > start and self.byteAt(last) == '\n' and self.byteAt(last - 1) == '\r') last - 1 else last;
        return .{ .content = .{ .start = start, .end = term }, .ending = .{ .start = term, .end = last + 1 } };
    }
    pub fn offsetToPosition(self: *const Document, off: usize) !Position {
        try self.checkRange(.{ .start = off, .end = off });
        var lo: usize = 0;
        var hi = self.marks.len();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.markAt(mid) < off) lo = mid + 1 else hi = mid;
        }
        return .{ .line = lo, .byte_column = off - (if (lo == 0) 0 else self.markAt(lo - 1) + 1) };
    }
    /// Byte columns intentionally preserve the position between CR and LF.
    pub fn positionToOffset(self: *const Document, p: Position) !usize {
        const l = try self.line(p.line);
        const last = if (l.ending.end > l.ending.start) l.ending.end - 1 else l.content.end;
        if (p.byte_column > last - l.content.start) return error.InvalidColumn;
        const off = l.content.start + p.byte_column;
        if (!self.isBoundary(off)) return error.InvalidUtf8Boundary;
        return off;
    }

    pub fn getPreedit(self: *const Document) ?Preedit {
        const m = self.marked orelse return null;
        return .{ .range = m.range, .text = m.text, .selection = m.selection };
    }
    /// 'selection' is the UTF-8 byte selection *inside* the transient marked
    /// string. Native UTF-16 conversion is the platform adapter's responsibility.
    pub fn setPreedit(self: *Document, expected: Stamp, r: Range, text: []const u8, selection: Selection) !void {
        try self.check(expected);
        try self.checkRange(r);
        if (text.len > max_bytes - (self.len() - (r.end - r.start))) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (!sliceBoundary(text, selection.anchor) or !sliceBoundary(text, selection.head)) return error.InvalidSelection;
        const owned = try self.allocator.dupe(u8, text);
        self.discardMarked();
        self.marked = .{ .range = r, .text = owned, .selection = selection };
    }
    fn discardMarked(self: *Document) void {
        if (self.marked) |m| self.allocator.free(m.text);
        self.marked = null;
    }
    pub fn cancelPreedit(self: *Document, expected: Stamp) !void {
        try self.check(expected);
        self.discardMarked();
    }
    pub fn commitPreedit(self: *Document, expected: Stamp, committed: []const u8, after: Selection) !Change {
        try self.check(expected);
        const m = self.marked orelse return error.NoPreedit;
        return self.apply(expected, .{ .range = m.range, .text = committed }, after);
    }

    pub fn apply(self: *Document, expected: Stamp, edit: Replacement, after: Selection) !Change {
        return self.applyWithSelection(expected, edit, self.selection, after);
    }
    pub fn applyWithSelection(self: *Document, expected: Stamp, edit: Replacement, before: Selection, after: Selection) !Change {
        return self.applyBatch(expected, &.{edit}, before, after);
    }
    /// Non-overlapping replacements in ascending ORIGINAL coordinates. Multiple
    /// insertions at the same offset preserve argument order. A single action
    /// produces one revision and undo entry. Any failure leaves the logical
    /// document, revision, history, cursor and composition unchanged.
    pub fn applyBatch(self: *Document, expected: Stamp, edits: []const Replacement, before: Selection, after: Selection) !Change {
        try self.check(expected);
        try self.checkRange(before.ordered());
        if (edits.len > max_edits_per_action) return error.TooManyEdits;
        var prior: usize = 0;
        var op_count: usize = 0;
        var payload_len: usize = 0;
        var old_total: usize = 0;
        var new_total: usize = 0;
        for (edits) |e| {
            try self.checkRange(e.range);
            if (e.range.start < prior) return error.OverlappingEdits;
            prior = e.range.end;
            if (e.text.len > max_bytes - new_total) return error.DocumentTooLarge;
            new_total += e.text.len;
            old_total += e.range.end - e.range.start;
            if (!std.unicode.utf8ValidateSlice(e.text)) return error.InvalidUtf8;
            const delta = self.trimUnchanged(e);
            if (delta.range.start != delta.range.end or delta.text.len != 0) {
                op_count += 1;
                payload_len += delta.range.end - delta.range.start + delta.text.len;
            }
        }
        if (new_total > max_bytes - (self.len() - old_total)) return error.DocumentTooLarge;
        if (!self.resultBoundary(edits, after.anchor) or !self.resultBoundary(edits, after.head)) return error.InvalidSelection;
        if (op_count == 0) {
            self.selection = after;
            self.discardMarked();
            const r = after.ordered();
            return .{ .before = expected, .after = expected, .old_range = r, .new_range = r, .selection = after };
        }
        const rev = try nextRevision(self.revision);
        const a = self.allocator;
        const ops = try a.alloc(Operation, op_count);
        errdefer a.free(ops);
        const bytes = try a.alloc(u8, payload_len);
        errdefer a.free(bytes);
        var src_cursor: usize = 0;
        var dst_cursor: usize = 0;
        var data_cursor: usize = 0;
        var i: usize = 0;
        for (edits) |input| {
            const e = self.trimUnchanged(input);
            if (e.range.start == e.range.end and e.text.len == 0) continue;
            const old_len = e.range.end - e.range.start;
            const new_start = dst_cursor + (e.range.start - src_cursor);
            ops[i] = .{ .old_start = e.range.start, .new_start = new_start, .bytes_at = data_cursor, .old_len = old_len, .new_len = e.text.len };
            self.sliceRaw(e.range.start, e.range.end).copyTo(bytes[data_cursor..][0..old_len]);
            data_cursor += old_len;
            @memcpy(bytes[data_cursor..][0..e.text.len], e.text);
            data_cursor += e.text.len;
            src_cursor = e.range.end;
            dst_cursor = new_start + e.text.len;
            i += 1;
        }
        const rec: Record = .{ .ops = ops, .bytes = bytes, .before = before, .after = after };
        // Copy all potentially aliased input BEFORE reserving or moving the gap.
        try self.history.ensureTotalCapacity(a, @min(max_history_actions, self.history_cursor + 1));
        const preview: HistoryPreview = .{ .record = &rec, .reverse = false };
        try self.reserveAction(preview);
        const change = self.publish(expected, rev, preview);
        while (self.history.items.len > self.history_cursor) {
            const discarded = self.history.pop().?;
            self.history_cost -= discarded.cost();
            discarded.deinit(a);
        }
        // Keep a very large single action undoable even when metadata would
        // put it just beyond the budget; never discard a partial action.
        while (self.history.items.len > 0 and (self.history.items.len >= max_history_actions or self.history_cost + rec.cost() > max_history_bytes)) {
            const discarded = self.history.orderedRemove(0);
            self.history_cost -= discarded.cost();
            discarded.deinit(a);
        }
        self.history.appendAssumeCapacity(rec);
        self.history_cursor = self.history.items.len;
        self.history_cost += rec.cost();
        return change;
    }
    // A formatter/platform can report a wider replacement than really changed.
    // Store only the changed UTF-8 span, not its identical surroundings.
    fn trimUnchanged(self: *const Document, e: Replacement) Replacement {
        const common = @min(e.range.end - e.range.start, e.text.len);
        if (common == 0) return e;
        const parts = self.sliceRaw(e.range.start, e.range.end);
        if (parts.eql(e.text)) return .{ .range = .{ .start = e.range.start, .end = e.range.start }, .text = "" };
        var left: usize = 0;
        for ([_][]const u8{ parts.first, parts.second }) |part| {
            const count = @min(common - left, part.len);
            const prefix = std.mem.findDiff(u8, part[0..count], e.text[left..][0..count]) orelse count;
            left += prefix;
            if (prefix != count or left == common) break;
        }
        while (left != 0 and (!sliceBoundary(e.text, left) or !self.isBoundary(e.range.start + left))) left -= 1;
        var right: usize = 0;
        while (right < common - left and self.byteAt(e.range.end - right - 1) == e.text[e.text.len - right - 1]) right += 1;
        while (right != 0 and (!sliceBoundary(e.text, e.text.len - right) or !self.isBoundary(e.range.end - right))) right -= 1;
        return .{ .range = .{ .start = e.range.start + left, .end = e.range.end - right }, .text = e.text[left .. e.text.len - right] };
    }
    fn resultBoundary(self: *const Document, edits: []const Replacement, offset: usize) bool {
        var old_cur: usize = 0;
        var new_cur: usize = 0;
        for (edits) |e| {
            const start = new_cur + (e.range.start - old_cur);
            if (offset < start) return self.isBoundary(old_cur + (offset - new_cur));
            if (offset <= start + e.text.len) return sliceBoundary(e.text, offset - start);
            old_cur = e.range.end;
            new_cur = start + e.text.len;
        }
        if (offset - new_cur > self.len() - old_cur) return false;
        return self.isBoundary(old_cur + (offset - new_cur));
    }
    pub fn previewUndo(self: *const Document) ?HistoryPreview {
        if (self.history_cursor == 0) return null;
        return .{ .record = &self.history.items[self.history_cursor - 1], .reverse = true };
    }
    pub fn previewRedo(self: *const Document) ?HistoryPreview {
        if (self.history_cursor == self.history.items.len) return null;
        return .{ .record = &self.history.items[self.history_cursor], .reverse = false };
    }
    pub fn undo(self: *Document, expected: Stamp) !?Change {
        try self.check(expected);
        const p = self.previewUndo() orelse return null;
        const rev = try nextRevision(self.revision);
        try self.reserveAction(p);
        const result = self.publish(expected, rev, p);
        self.history_cursor -= 1;
        return result;
    }
    pub fn redo(self: *Document, expected: Stamp) !?Change {
        try self.check(expected);
        const p = self.previewRedo() orelse return null;
        const rev = try nextRevision(self.revision);
        try self.reserveAction(p);
        const result = self.publish(expected, rev, p);
        self.history_cursor += 1;
        return result;
    }
    fn reserveAction(self: *Document, p: HistoryPreview) !void {
        var size = self.len();
        var peak = size;
        var extra_marks: usize = p.count(); // CR immediately before an edit can become its own terminator.
        var i = p.count();
        while (i > 0) {
            i -= 1;
            const e = p.replacement(i);
            size = size - (e.range.end - e.range.start) + e.text.len;
            peak = @max(peak, size);
            for (e.text) |b| extra_marks += @intFromBool(b == '\n' or b == '\r');
        }
        // A move expressed as delete+insert can temporarily exceed final size
        // when applying right-to-left; it is bounded by twice the body limit.
        self.metrics.text_bytes_moved +|= try self.text.reserve(self.allocator, peak, 2 * max_bytes);
        self.metrics.line_markers_moved +|= try self.marks.reserve(self.allocator, @min(peak, self.marks.len() + extra_marks), 2 * max_bytes);
    }
    fn publish(self: *Document, expected: Stamp, revision: u64, p: HistoryPreview) Change {
        const first = p.record.ops[0];
        const last = p.record.ops[p.count() - 1];
        const old_range = Range{ .start = first.old_start, .end = last.old_start + last.old_len };
        const new_range = Range{ .start = first.new_start, .end = last.new_start + last.new_len };
        var i = p.count();
        while (i > 0) {
            i -= 1;
            self.replace(p.replacement(i));
        }
        self.revision = revision;
        self.selection = p.selection();
        self.discardMarked();
        return .{ .before = expected, .after = self.stamp(), .old_range = if (p.reverse) new_range else old_range, .new_range = if (p.reverse) old_range else new_range, .selection = self.selection };
    }
    fn moveTo(self: *Document, target: usize) void {
        const g = &self.text;
        const m = &self.marks;
        const n = self.len();
        while (m.lo > 0 and m.data[m.lo - 1] >= target) {
            m.lo -= 1;
            m.hi -= 1;
            m.data[m.hi] = @intCast(n - 1 - m.data[m.lo]);
            self.metrics.line_markers_moved +|= 1;
        }
        while (m.hi < m.data.len and n - 1 - m.data[m.hi] < target) {
            m.data[m.lo] = @intCast(n - 1 - m.data[m.hi]);
            m.lo += 1;
            m.hi += 1;
            self.metrics.line_markers_moved +|= 1;
        }
        if (target < g.lo) {
            const d = g.lo - target;
            @memmove(g.data[g.hi - d .. g.hi], g.data[target..g.lo]);
            g.lo = target;
            g.hi -= d;
            self.metrics.text_bytes_moved +|= d;
        } else if (target > g.lo) {
            const d = target - g.lo;
            @memmove(g.data[g.lo..target], g.data[g.hi..][0..d]);
            g.lo = target;
            g.hi += d;
            self.metrics.text_bytes_moved +|= d;
        }
    }
    fn replace(self: *Document, e: Replacement) void {
        const n = self.len();
        self.moveTo(e.range.start);
        const m = &self.marks;
        const g = &self.text;
        const next_suffix = self.byteAt(e.range.end);
        // CRLF is one line ending, even when an edit splits or rejoins it.
        if (g.lo != 0 and g.data[g.lo - 1] == '\r') {
            if (m.lo > 0 and m.data[m.lo - 1] == g.lo - 1) m.lo -= 1;
        }
        while (m.hi < m.data.len and n - 1 - m.data[m.hi] < e.range.end) m.hi += 1;
        if (g.lo != 0 and g.data[g.lo - 1] == '\r' and (if (e.text.len > 0) @as(?u8, e.text[0]) else next_suffix) != '\n') {
            m.data[m.lo] = @intCast(g.lo - 1);
            m.lo += 1;
        }
        g.hi += e.range.end - e.range.start;
        for (e.text, 0..) |b, i| {
            if (endsLine(b, if (i + 1 == e.text.len) next_suffix else e.text[i + 1])) {
                m.data[m.lo] = @intCast(g.lo + i);
                m.lo += 1;
            }
        }
        @memcpy(g.data[g.lo..][0..e.text.len], e.text);
        g.lo += e.text.len;
        self.metrics.line_bytes_examined +|= e.text.len + 2;
    }
};
fn endsLine(b: u8, next: ?u8) bool {
    return b == '\n' or (b == '\r' and next != '\n');
}
fn continuation(b: u8) bool {
    return b & 0xc0 == 0x80;
}
fn sliceBoundary(s: []const u8, pos: usize) bool {
    return pos <= s.len and (pos == s.len or !continuation(s[pos]));
}
fn nextRevision(v: u64) !u64 {
    return std.math.add(u64, v, 1) catch error.RevisionExhausted;
}

const test_scope = Scope{ .library_id = @splat(9), .note_id = @splat(7), .session_id = 12, .session_generation = 1, .lease_epoch = 3 };
fn testEdit(start: usize, end: usize, bytes: []const u8) Replacement {
    return .{ .range = .{ .start = start, .end = end }, .text = bytes };
}
fn expectText(d: *const Document, text: []const u8) !void {
    try std.testing.expect((try d.slices(.{ .start = 0, .end = d.len() })).eql(text));
}
test "lossless CRLF Markdown, one batch history item, preserved offsets and direction" {
    const source = "标题🙂\r\n=====\r\n[说明][guide]\r\n\r\n[guide]: /first  \r\n[guide]: /second\r\n";
    var d = try Document.init(std.testing.allocator, test_scope, 41, source);
    defer d.deinit();
    const start = std.mem.indexOf(u8, source, "[guide]: /first").?;
    const end = std.mem.indexOf(u8, source, "[guide]: /second").?;
    const sel = Selection{ .head = 0, .anchor = "标题🙂".len };
    try d.setSelection(d.stamp(), sel);
    const first_stamp = d.stamp();
    const unmodified = try d.apply(d.stamp(), testEdit(0, "标题🙂".len, "标题🙂"), sel);
    try std.testing.expect(!unmodified.changed());
    try expectText(&d, source);
    const changed = try d.applyBatch(first_stamp, &.{ testEdit(0, "标题".len, "新标题"), testEdit(start, end, "") }, sel, .caret("新标题".len));
    try std.testing.expectEqual(@as(u64, 42), changed.after.revision);
    try expectText(&d, "新标题🙂\r\n=====\r\n[说明][guide]\r\n\r\n[guide]: /second\r\n");
    const p = d.previewUndo().?;
    try std.testing.expectEqual(@as(usize, 2), p.count());
    try std.testing.expectEqualStrings("", p.replacement(0).text);
    try std.testing.expectEqual(Range{ .start = 0, .end = "新".len }, p.replacement(0).range);
    try std.testing.expectEqual(sel, p.selection());
    try std.testing.expectError(error.StaleRevision, d.undo(first_stamp));
    _ = (try d.undo(d.stamp())).?;
    try expectText(&d, source);
    try std.testing.expectEqual(sel, d.selection);
    try std.testing.expect((try d.undo(d.stamp())) == null);
    try std.testing.expect((try d.redo(d.stamp())) != null);
    try std.testing.expectEqual(@as(u64, 44), d.revision);
}
test "IME changes are private and transient; scope and UTF-8 validation are atomic" {
    var d = try Document.init(std.testing.allocator, test_scope, 1, "A🙂B");
    defer d.deinit();
    const stamp = d.stamp();
    var other = stamp;
    other.scope.library_id[0] += 1;
    try std.testing.expectError(error.WrongDocument, d.setSelection(other, .caret(0)));
    other = stamp;
    other.scope.lease_epoch += 1;
    try std.testing.expectError(error.WrongDocument, d.apply(other, testEdit(1, 1, "x"), .caret(2)));
    try std.testing.expectError(error.InvalidUtf8Boundary, d.apply(stamp, testEdit(2, 2, "x"), .caret(0)));
    try std.testing.expectError(error.InvalidUtf8, d.apply(stamp, testEdit(1, 1, "\xff"), .caret(0)));
    try std.testing.expectError(error.InvalidSelection, d.apply(stamp, testEdit(1, 1, "甲"), .caret(2)));
    try std.testing.expectError(error.InvalidSelection, d.apply(stamp, testEdit(1, 1, "a"), .caret(std.math.maxInt(usize))));
    try std.testing.expectError(error.InvalidRange, d.apply(stamp, testEdit(0, 9, ""), .caret(0)));
    try std.testing.expectError(error.OverlappingEdits, d.applyBatch(stamp, &.{ testEdit(0, 5, ""), testEdit(1, 1, "x") }, .caret(0), .caret(0)));
    const range = Range{ .start = 1, .end = 5 };
    try d.setPreedit(stamp, range, "ni", .caret(2));
    try d.setPreedit(stamp, range, "你好", .caret(6));
    try std.testing.expectError(error.InvalidSelection, d.setPreedit(stamp, range, "好", .caret(1)));
    try std.testing.expectEqualStrings("你好", d.getPreedit().?.text);
    try std.testing.expect(d.previewUndo() == null);
    try expectText(&d, "A🙂B");
    try std.testing.expectEqual(stamp, d.stamp());
    _ = try d.commitPreedit(stamp, d.getPreedit().?.text, .caret(7));
    try std.testing.expect(d.getPreedit() == null);
    try expectText(&d, "A你好B");
    _ = try d.undo(d.stamp());
    try expectText(&d, "A🙂B");
    try d.setPreedit(d.stamp(), range, "k", .caret(1));
    try d.cancelPreedit(d.stamp());
    try std.testing.expect(d.getPreedit() == null);
    try std.testing.expect(d.previewRedo() != null);
    try std.testing.expectError(error.NoPreedit, d.commitPreedit(d.stamp(), "lost", .caret(0)));
}
fn verifyLines(d: *Document, expected: []const u8) !void {
    try expectText(d, expected);
    var line_start: usize = 0;
    var index: usize = 0;
    for (0..expected.len + 1) |off| {
        if (sliceBoundary(expected, off)) {
            const pos = try d.offsetToPosition(off);
            try std.testing.expectEqual(Position{ .line = index, .byte_column = off - line_start }, pos);
            try std.testing.expectEqual(off, try d.positionToOffset(pos));
        }
        if (off == expected.len) break;
        if (endsLine(expected[off], if (off + 1 == expected.len) null else expected[off + 1])) {
            const content_end = if (expected[off] == '\n' and off > line_start and expected[off - 1] == '\r') off - 1 else off;
            const l = try d.line(index);
            try std.testing.expectEqual(Range{ .start = line_start, .end = content_end }, l.content);
            try std.testing.expectEqual(Range{ .start = content_end, .end = off + 1 }, l.ending);
            line_start = off + 1;
            index += 1;
        }
    }
    try std.testing.expectEqual(Range{ .start = line_start, .end = expected.len }, (try d.line(index)).content);
    try std.testing.expectEqual(index + 1, d.lineCount());
    try std.testing.expectError(error.InvalidLine, d.line(d.lineCount()));
}
fn sample(state: *u32, modulus: usize) usize {
    state.* = state.* *% 1664525 +% 1013904223;
    return (state.* >> 7) % modulus;
}
test "gap and local CRLF line index agree with a contiguous Unicode model across 1800 edits" {
    const a = std.testing.allocator;
    const initial = "start\r\n甲\n\r🙂end";
    var d = try Document.init(a, test_scope, 1, initial);
    defer d.deinit();
    var reference: std.ArrayList(u8) = .empty;
    defer reference.deinit(a);
    try reference.appendSlice(a, initial);
    var rng: u32 = 0xa43b18;
    const samples = [_][]const u8{ "", "\n", "\r", "\r\n", "🙂", "甲", "\rX", "==", "文\rY\n", "e\xcc\x81", "[x][r]" };
    for (0..1800) |iteration| {
        var start = sample(&rng, reference.items.len + 1);
        var end = start + sample(&rng, @as(usize, @min(7, reference.items.len - start)) + 1);
        while (!sliceBoundary(reference.items, start)) start -= 1;
        while (!sliceBoundary(reference.items, end)) end += 1;
        const input = samples[sample(&rng, samples.len)];
        const deleted = try a.dupe(u8, reference.items[start..end]);
        defer a.free(deleted);
        const changed = try d.apply(d.stamp(), testEdit(start, end, input), .caret(start + input.len));
        try reference.replaceRange(a, start, end - start, input);
        if (iteration % 7 == 0) try std.testing.expectEqualStrings(reference.items, d.borrowText());
        try verifyLines(&d, reference.items);
        if (iteration % 5 == 0 and changed.changed()) {
            _ = (try d.undo(d.stamp())).?;
            try reference.replaceRange(a, start, input.len, deleted);
            try verifyLines(&d, reference.items);
            _ = (try d.redo(d.stamp())).?;
            try reference.replaceRange(a, start, deleted.len, input);
            try verifyLines(&d, reference.items);
        }
    }
}
test "input may alias source including across capacity growth; gap borrowing never flattens" {
    const a = std.testing.allocator;
    const fragments: [8][16]u8 = @splat("0123456789abcdef".*);
    const source = std.mem.asBytes(&fragments);
    var d = try Document.init(a, test_scope, 1, source);
    defer d.deinit();
    const borrowed = (try d.slices(.{ .start = 0, .end = source.len })).second;
    _ = try d.apply(d.stamp(), testEdit(0, 0, borrowed), .caret(source.len));
    const seg = try d.slices(.{ .start = 0, .end = d.len() });
    try std.testing.expect(seg.first.len > 0 and seg.second.len > 0);
    try std.testing.expect(seg.eql(std.mem.asBytes(&[_]@TypeOf(fragments){ fragments, fragments })));
    try std.testing.expectEqual(@as(u64, 0), d.metrics.snapshot_calls);
    const snap = try d.snapshot(a);
    defer a.free(snap);
    _ = try d.apply(d.stamp(), testEdit(0, 0, "changed"), .caret(0));
    try std.testing.expectEqualStrings(std.mem.asBytes(&[_]@TypeOf(fragments){ fragments, fragments }), snap);
    try std.testing.expectEqual(@as(u64, 1), d.metrics.snapshot_calls);
}
test "a thousand adjacent edits in a large multiline body move no suffix or line table" {
    const a = std.testing.allocator;
    const large = try a.alloc(u8, 1 << 20);
    defer a.free(large);
    @memset(large, 'x');
    var i: usize = 15;
    while (i < large.len) : (i += 16) large[i] = '\n';
    var d = try Document.init(a, test_scope, 1, large);
    defer d.deinit();
    const cursor = 520003;
    _ = try d.apply(d.stamp(), testEdit(cursor, cursor, "0"), .caret(cursor + 1)); // initial seek/grow
    const base = d.metrics;
    for (0..1000) |k| {
        const at = cursor + 1 + k;
        _ = try d.apply(d.stamp(), testEdit(at, at, "a"), .caret(at + 1));
    }
    try std.testing.expectEqual(base.text_bytes_moved, d.metrics.text_bytes_moved);
    try std.testing.expectEqual(base.line_markers_moved, d.metrics.line_markers_moved);
    try std.testing.expectEqual(@as(u64, 3000), d.metrics.line_bytes_examined - base.line_bytes_examined);
    try std.testing.expectEqual(@as(u64, 0), d.metrics.snapshot_calls);
    try std.testing.expectEqual(@as(usize, max_history_actions), d.history.items.len);
    try std.testing.expect(d.history_cost < 32 * 1024);
}
test "replacement plans handle coincident and adjacent boundaries as one history item" {
    var d = try Document.init(std.testing.allocator, test_scope, 1, "abcdef");
    defer d.deinit();
    _ = try d.applyBatch(d.stamp(), &.{ testEdit(0, 1, ""), testEdit(1, 2, ""), testEdit(4, 4, "A"), testEdit(4, 4, "B") }, .caret(5), .caret(4));
    try expectText(&d, "cdABef");
    _ = (try d.undo(d.stamp())).?;
    try expectText(&d, "abcdef");
    try std.testing.expectEqual(Selection.caret(5), d.selection);
    _ = try d.apply(d.stamp(), testEdit(0, 0, "x"), .caret(1));
    try std.testing.expect(d.previewRedo() == null);
}
fn checkTransactionalOom(a: Allocator) !void {
    const src = "same\r\n🙂A\r";
    var d = try Document.init(a, test_scope, 19, src);
    defer d.deinit();
    const expected = d.stamp();
    try d.setPreedit(expected, .{ .start = 0, .end = 4 }, "你", .caret(3));
    const lines: [24][8]u8 = @splat("longer\r\n".*);
    const action = [_]Replacement{ testEdit(0, 4, std.mem.asBytes(&lines)), testEdit(src.len, src.len, "\n中文") };
    const changed = d.applyBatch(expected, &action, .caret(0), .caret(0)) catch |err| {
        try expectText(&d, src);
        try std.testing.expectEqual(expected, d.stamp());
        try std.testing.expect(d.previewUndo() == null and d.previewRedo() == null);
        try std.testing.expectEqualStrings("你", d.getPreedit().?.text);
        try std.testing.expectEqual(Selection.caret(0), d.selection);
        try verifyLines(&d, src);
        return err;
    };
    try std.testing.expect(changed.changed());
    _ = (try d.undo(d.stamp())).?;
    try verifyLines(&d, src);
}
test "all allocation failures leave body, index, selection, marked text and history intact" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkTransactionalOom, .{});
}
test "no invalid oversized input or revision wrap; EOF and UTF-8 byte positions are explicit" {
    try std.testing.expectError(error.InvalidUtf8, Document.init(std.testing.allocator, test_scope, 1, "\xff"));
    var d = try Document.init(std.testing.allocator, test_scope, std.math.maxInt(u64), "文\r\n");
    defer d.deinit();
    try std.testing.expectError(error.RevisionExhausted, d.apply(d.stamp(), testEdit(0, 0, "x"), .caret(0)));
    try std.testing.expectError(error.InvalidColumn, d.positionToOffset(.{ .line = 1, .byte_column = 1 }));
    try std.testing.expectError(error.InvalidUtf8Boundary, d.positionToOffset(.{ .line = 0, .byte_column = 2 }));
    try verifyLines(&d, "文\r\n");
}

test "sparse Unicode batch edits agree with contiguous reference through undo and redo" {
    const a = std.testing.allocator;
    var rng: u32 = 0xd6a9f11;
    const pieces = [_][]const u8{ "", "\r\n", "\r", "\n", "𐀀", "𐀁", "甲", "[x]", "**" };
    const source = "A𐀀甲\r\nB\r甲\n汉字🙂CD\r\nEF";
    var d = try Document.init(a, test_scope, 5, source);
    defer d.deinit();
    for (0..300) |_| {
        const bytes = try d.snapshot(a);
        defer a.free(bytes);
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(a);
        try plain.appendSlice(a, bytes);
        var edits: [5]Replacement = undefined;
        var prev: usize = 0;
        for (&edits) |*e| {
            var start = prev + sample(&rng, d.len() - prev + 1);
            while (!d.isBoundary(start)) start += 1;
            var end = start + sample(&rng, d.len() - start + 1);
            while (!d.isBoundary(end)) end += 1;
            e.* = testEdit(start, end, pieces[sample(&rng, pieces.len)]);
            prev = end;
        }
        var i: usize = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            try plain.replaceRange(a, e.range.start, e.range.end - e.range.start, e.text);
        }
        const c = try d.applyBatch(d.stamp(), &edits, .caret(0), .caret(plain.items.len));
        try verifyLines(&d, plain.items);
        if (c.changed()) {
            _ = (try d.undo(d.stamp())).?;
            try verifyLines(&d, bytes);
            _ = (try d.redo(d.stamp())).?;
            try verifyLines(&d, plain.items);
        }
    }
}
test "wide formatter replacement does not keep unchanged megabytes or split multibyte scalars" {
    const a = std.testing.allocator;
    const source = try a.alloc(u8, 1 << 20);
    defer a.free(source);
    @memset(source, 'x');
    const at = source.len / 2;
    @memcpy(source[at..][0..4], "𐀀");
    var d = try Document.init(a, test_scope, 2, source);
    defer d.deinit();
    @memcpy(source[at..][0..4], "𐀁");
    const changed = try d.apply(d.stamp(), testEdit(0, source.len, source), .caret(0));
    try std.testing.expectEqual(Range{ .start = at, .end = at + 4 }, changed.old_range);
    try std.testing.expectEqual(Range{ .start = at, .end = at + 4 }, changed.new_range);
    try std.testing.expect(d.history_cost < 256);
    const preview = d.previewUndo().?;
    try std.testing.expectEqualStrings("𐀀", preview.replacement(0).text);
    _ = (try d.undo(d.stamp())).?;
    try std.testing.expect((try d.slices(.{ .start = at, .end = at + 4 })).eql("𐀀"));
    try std.testing.expectEqual(@as(u64, 0), d.metrics.snapshot_calls);
}
test "maximum size rejected before changing history, marks or the body" {
    const a = std.testing.allocator;
    const huge = try a.alloc(u8, max_bytes + 1);
    defer a.free(huge);
    @memset(huge, 'x');
    try std.testing.expectError(error.DocumentTooLarge, Document.init(a, test_scope, 1, huge));
    var d = try Document.init(a, test_scope, 1, "x");
    defer d.deinit();
    try std.testing.expectError(error.DocumentTooLarge, d.apply(d.stamp(), testEdit(0, 0, huge[0..max_bytes]), .caret(0)));
    try std.testing.expectError(error.DocumentTooLarge, d.setPreedit(d.stamp(), .{ .start = 1, .end = 1 }, huge, .caret(0)));
    try expectText(&d, "x");
    try std.testing.expectEqual(@as(u64, 1), d.revision);
    try std.testing.expect(d.previewUndo() == null);
}
test "scope captures all parts of a typed lease, including library identity and owner generation" {
    const Tag = enum(u64) { _ };
    const Id = struct { bytes: [16]u8 };
    const lease = .{ .key = .{ .library_id = Id{ .bytes = @splat(9) }, .note_id = Id{ .bytes = @splat(7) } }, .owner = .{ .session_id = @as(Tag, @fromBackingInt(@intCast(12))), .generation = @as(u64, 1) }, .epoch = @as(u64, 3) };
    try std.testing.expectEqual(test_scope, Scope.fromLease(lease));
}
