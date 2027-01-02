//! Application-owned drafts and leases. Only a Commit packet crosses to a
//! worker. Its receipt is applied to Sessions on the owner thread.
const std = @import("std");
const identity = @import("../../host/identity.zig");
const model = @import("model.zig");
const storage = @import("store.zig");
const Allocator = std.mem.Allocator;
pub const text_document = @import("text_document.zig");
pub const Selection = text_document.Selection;
pub const Replacement = text_document.Replacement;
pub const Change = text_document.Change;
pub const HistoryPreview = text_document.HistoryPreview;
comptime {
    if (storage.max_note_bytes != text_document.max_bytes) @compileError("Note body limits disagree");
}

pub const Lease = struct {
    key: model.NoteKey,
    owner: identity.SessionHandle,
    epoch: u64,
};
pub const Stamp = struct {
    lease: Lease,
    base_revision: u64,
    edit_generation: u64,
};
pub const Access = union(enum) {
    lease: Lease,
    occupied: identity.SessionHandle,
};
pub const SaveMode = enum { save, lock, unlock };
pub const Range = text_document.Range;
pub const ImportTicket = struct { stamp: Stamp, serial: u64 };

pub const State = StateOf(false);
pub const Snapshot = StateOf(true);
fn StateOf(comptime with_text: bool) type {
    return struct {
        stamp: Stamp,
        timestamps: model.Timestamps,
        body_generation: u64,
        body_len: usize,
        selection: Selection,
        title: []const u8,
        body_md: if (with_text) []const u8 else void,
        folder_id: ?model.FolderId,
        read_only: bool,
        dirty: bool,
        saving: ?SaveMode,
        save_error: ?anyerror,
        pending_import: ?Range,
        can_undo: bool,
        can_redo: bool,
    };
}

const Request = struct {
    stamp: Stamp,
    mode: SaveMode,
    serial: u64,
};
pub const Receipt = struct {
    request: Request,
    result: anyerror!storage.Store.NoteCommit,
};
pub const Commit = struct {
    request: Request,
    draft: ?OwnedDraft,

    /// Dispatch exactly once. The caller owns this packet until the worker
    /// returns, then applies the receipt and frees the packet.
    pub fn run(self: Commit, store: *storage.Store) Receipt {
        const change: storage.NoteChange = switch (self.request.mode) {
            .save => .{ .save = self.draft.?.view() },
            .lock => .{ .lock = self.draft.?.view() },
            .unlock => .unlock,
        };
        const stamp = self.request.stamp;
        return .{ .request = self.request, .result = store.commitNote(stamp.lease.key, stamp.base_revision, change) };
    }

    pub fn failed(self: Commit, err: anyerror) Receipt {
        return .{ .request = self.request, .result = err };
    }

    pub fn deinit(self: *Commit, allocator: Allocator) void {
        if (self.draft) |draft| allocator.free(draft.bytes);
        self.* = undefined;
    }
};

const OwnedDraft = struct {
    bytes: []u8,
    title_len: usize,

    /// The worker owns immutable bytes; copy both sides of the gap straight
    /// into its packet, without disturbing the editor's cursor locality.
    fn copy(allocator: Allocator, entry: *const Entry) !OwnedDraft {
        const parts = try entry.body.slices(.{ .start = 0, .end = entry.body.len() });
        const bytes = try allocator.alloc(u8, entry.title.len + entry.body.len());
        @memcpy(bytes[0..entry.title.len], entry.title);
        parts.copyTo(bytes[entry.title.len..]);
        return .{ .bytes = bytes, .title_len = entry.title.len };
    }

    fn view(self: OwnedDraft) storage.Draft {
        return .{ .title = self.bytes[0..self.title_len], .body_md = self.bytes[self.title_len..] };
    }
};

const PendingImport = struct {
    ticket: ImportTicket,
    range: Range,
    edit_generation: u64,
};

const Entry = struct {
    stamp: Stamp,
    timestamps: model.Timestamps,
    title: []u8,
    body: text_document.Document,
    folder_id: ?model.FolderId,
    read_only: bool,
    dirty: bool = false,
    saving: ?Request = null,
    save_error: ?anyerror = null,
    due_ns: ?i128 = null,
    pending_import: ?PendingImport = null,
};

pub const Sessions = struct {
    allocator: Allocator,
    store: *storage.Store,
    thread: std.Thread.Id,
    entries: std.ArrayList(Entry) = .empty,
    next_serial: u64 = 1,

    pub const save_delay_ns = 500 * std.time.ns_per_ms;
    const max_live_sessions = 128;

    pub fn init(allocator: Allocator, store: *storage.Store) Sessions {
        return .{ .allocator = allocator, .store = store, .thread = std.Thread.getCurrentId() };
    }

    /// Close paths must first call releaseOwner. This tears down memory after
    /// workers have drained and is also usable during failed app startup.
    pub fn deinit(self: *Sessions) void {
        self.assertThread();
        for (self.entries.items) |*item| {
            std.debug.assert(item.saving == null);
            self.destroyEntry(item);
        }
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn activeKeyForOwner(self: *const Sessions, owner: identity.SessionHandle) ?model.NoteKey {
        for (self.entries.items) |entry| {
            if (entry.stamp.lease.owner.eql(owner)) return entry.stamp.lease.key;
        }
        return null;
    }

    /// Returns true when no open document session has unsaved changes,
    /// in-flight saves, pending imports, save errors, or active preedit text.
    pub fn allSaved(self: *const Sessions) bool {
        for (self.entries.items) |entry| {
            if (entry.dirty or entry.saving != null or entry.pending_import != null or entry.save_error != null or entry.body.getPreedit() != null) {
                return false;
            }
        }
        return true;
    }

    pub fn open(self: *Sessions, key: model.NoteKey, owner: identity.SessionHandle) !Access {
        self.assertThread();
        if (@backingInt(owner.session_id) == 0 or owner.generation == 0) return error.InvalidOwner;
        for (self.entries.items) |entry| {
            if (!std.meta.eql(entry.stamp.lease.key, key)) continue;
            const lease = entry.stamp.lease;
            if (!lease.owner.eql(owner)) return .{ .occupied = lease.owner };
            _ = try self.refreshCommitted(lease);
            return .{ .lease = lease };
        }
        if (self.entries.items.len == max_live_sessions) return error.DocumentSessionLimit;
        const parsed = try self.store.loadNote(self.allocator, key, .active);
        defer parsed.deinit();
        const note = parsed.value;
        const lease: Lease = .{ .key = key, .owner = owner, .epoch = try self.issueSerial() };
        const title = try self.allocator.dupe(u8, note.title);
        errdefer self.allocator.free(title);
        var body = try text_document.Document.init(self.allocator, .fromLease(lease), 1, note.body_md);
        errdefer body.deinit();
        try self.entries.append(self.allocator, .{
            .stamp = .{ .lease = lease, .base_revision = note.revision, .edit_generation = 1 },
            .timestamps = note.timestamps(),
            .title = title,
            .body = body,
            .folder_id = note.folder_id,
            .read_only = note.read_only,
        });
        return .{ .lease = lease };
    }

    /// A committed assistant edit may replace a clean cache, never a local
    /// draft, composition, import, or save awaiting its receipt.
    pub fn refreshCommitted(self: *Sessions, lease: Lease) !bool {
        const entry = try self.entryFor(lease);
        if (entry.dirty or entry.saving != null or entry.pending_import != null or entry.body.getPreedit() != null) return false;
        const parsed = try self.store.loadNote(self.allocator, lease.key, .active);
        defer parsed.deinit();
        const note = parsed.value;
        if (note.revision == entry.stamp.base_revision) return false;
        const generation = try identity.advance(entry.stamp.edit_generation);
        const body_generation = try identity.advance(entry.body.revision);
        const title = try self.allocator.dupe(u8, note.title);
        errdefer self.allocator.free(title);
        var body = try text_document.Document.init(self.allocator, .fromLease(lease), body_generation, note.body_md);
        errdefer body.deinit();
        try body.setSelection(body.stamp(), .{
            .anchor = committedOffset(note.body_md, entry.body.selection.anchor),
            .head = committedOffset(note.body_md, entry.body.selection.head),
        });
        self.allocator.free(entry.title);
        entry.body.deinit();
        entry.title = title;
        entry.body = body;
        entry.stamp.base_revision = note.revision;
        entry.stamp.edit_generation = generation;
        entry.timestamps = note.timestamps();
        entry.folder_id = note.folder_id;
        entry.read_only = note.read_only;
        entry.save_error = null;
        entry.due_ns = null;
        return true;
    }

    fn committedOffset(text: []const u8, old: usize) usize {
        var at = @min(old, text.len);
        while (at > 0 and at < text.len and text[at] & 0xc0 == 0x80) at -= 1;
        return at;
    }

    /// Metadata and selection without touching or flattening the source buffer.
    pub fn state(self: *Sessions, lease: Lease) !State {
        return describe(try self.entryFor(lease), false);
    }

    /// Borrowed full text for read-only layout, export, and old callers that
    /// require contiguous bytes. Valid until the next edit attempt or release.
    /// Use state() and replaceBody() on input; they do not materialize text.
    pub fn snapshot(self: *Sessions, lease: Lease) !Snapshot {
        return describe(try self.entryFor(lease), true);
    }

    fn describe(entry: *Entry, comptime with_text: bool) StateOf(with_text) {
        const can_edit_history = !entry.read_only and entry.body.getPreedit() == null and entry.pending_import == null and
            (entry.saving == null or entry.saving.?.mode == .save);
        return .{
            .stamp = entry.stamp,
            .timestamps = entry.timestamps,
            .body_generation = entry.body.revision,
            .body_len = entry.body.len(),
            .selection = entry.body.selection,
            .title = entry.title,
            .body_md = if (with_text) entry.body.borrowText() else {},
            .folder_id = entry.folder_id,
            .read_only = entry.read_only,
            .dirty = entry.dirty or entry.pending_import != null,
            .saving = if (entry.saving) |saving| saving.mode else null,
            .save_error = entry.save_error,
            .pending_import = if (entry.pending_import) |pending| pending.range else null,
            .can_undo = can_edit_history and entry.body.previewUndo() != null,
            .can_redo = can_edit_history and entry.body.previewRedo() != null,
        };
    }

    pub fn bodyMetrics(self: *Sessions, lease: Lease) !text_document.Metrics {
        return (try self.entryFor(lease)).body.metrics;
    }
    pub fn readRange(self: *Sessions, stamp: Stamp, r: Range) !text_document.Slices {
        const entry = try self.stamped(stamp);
        return entry.body.slices(r);
    }
    pub fn setSelection(self: *Sessions, stamp: Stamp, selection: Selection) !void {
        const entry = try self.stamped(stamp);
        try entry.body.setSelection(entry.body.stamp(), selection);
    }
    pub fn editTitle(self: *Sessions, stamp: Stamp, input: []const u8) !void {
        const entry = try self.editable(stamp);
        const normalized = try model.normalizeName(input, model.max_title);
        if (std.mem.eql(u8, entry.title, normalized)) return;
        const generation = try identity.advance(entry.stamp.edit_generation);
        const title = try self.allocator.dupe(u8, normalized);
        self.allocator.free(entry.title);
        entry.title = title;
        self.land(entry, generation, null);
    }

    /// Atomic title/body update for a command replacing a whole draft. The
    /// kernel retains only the UTF-8 span that changed, not a prior body copy.
    pub fn edit(self: *Sessions, stamp: Stamp, draft: storage.Draft) !void {
        const entry = try self.editable(stamp);
        const title = try model.normalizeName(draft.title, model.max_title);
        if (draft.body_md.len > storage.max_note_bytes) return error.RecordTooLarge;
        const title_changed = !std.mem.eql(u8, entry.title, title);
        const all = Range{ .start = 0, .end = entry.body.len() };
        if ((try entry.body.slices(all)).eql(draft.body_md)) {
            if (title_changed) try self.editTitle(stamp, title);
            return;
        }
        const generation = try identity.advance(entry.stamp.edit_generation);
        const next_title = if (title_changed) try self.allocator.dupe(u8, title) else null;
        errdefer if (next_title) |t| self.allocator.free(t);
        _ = entry.body.apply(entry.body.stamp(), .{ .range = all, .text = draft.body_md }, .caret(draft.body_md.len)) catch |err| return editError(err);
        if (next_title) |t| {
            self.allocator.free(entry.title);
            entry.title = t;
        }
        self.land(entry, generation, entry.body.previewUndo().?.opposite());
    }

    pub fn replaceBody(self: *Sessions, stamp: Stamp, replacement: Replacement, before: Selection, after: Selection) !Change {
        return self.replaceBodyBatch(stamp, &.{replacement}, before, after);
    }
    pub fn replaceBodyBatch(self: *Sessions, stamp: Stamp, replacements: []const Replacement, before: Selection, after: Selection) !Change {
        const entry = try self.editable(stamp);
        const generation = try identity.advance(entry.stamp.edit_generation);
        const change = entry.body.applyBatch(entry.body.stamp(), replacements, before, after) catch |err| return editError(err);
        if (change.changed()) self.land(entry, generation, entry.body.previewUndo().?.opposite());
        return change;
    }

    pub fn setPreedit(self: *Sessions, stamp: Stamp, r: Range, text: []const u8, selection: Selection) !void {
        const entry = try self.editable(stamp);
        entry.body.setPreedit(entry.body.stamp(), r, text, selection) catch |err| return editError(err);
    }
    pub fn preedit(self: *Sessions, stamp: Stamp) !?text_document.Preedit {
        return (try self.stamped(stamp)).body.getPreedit();
    }
    pub fn cancelPreedit(self: *Sessions, stamp: Stamp) !void {
        const entry = try self.stamped(stamp);
        try entry.body.cancelPreedit(entry.body.stamp());
    }
    pub fn commitPreedit(self: *Sessions, stamp: Stamp, committed: []const u8, after: Selection) !Change {
        const entry = try self.editable(stamp);
        const m = entry.body.getPreedit() orelse return error.NoPreedit;
        return self.replaceBody(stamp, .{ .range = m.range, .text = committed }, entry.body.selection, after);
    }
    pub fn previewHistory(self: *Sessions, stamp: Stamp, forward: bool) !?HistoryPreview {
        const entry = try self.editable(stamp);
        if (entry.body.getPreedit() != null) return error.InputComposition;
        if (entry.pending_import != null) return error.ImportInProgress;
        return if (forward) entry.body.previewRedo() else entry.body.previewUndo();
    }
    pub fn undo(self: *Sessions, stamp: Stamp) !bool {
        return self.applyHistory(stamp, false);
    }
    pub fn redo(self: *Sessions, stamp: Stamp) !bool {
        return self.applyHistory(stamp, true);
    }

    pub fn beginImport(self: *Sessions, stamp: Stamp, range: Range) !ImportTicket {
        const entry = try self.editable(stamp);
        if (entry.body.getPreedit() != null) return error.InputComposition;
        if (entry.saving != null) return error.SaveInProgress;
        if (entry.pending_import != null) return error.ImportInProgress;
        _ = entry.body.slices(range) catch return error.InvalidRange;
        const ticket: ImportTicket = .{ .stamp = stamp, .serial = try self.issueSerial() };
        entry.pending_import = .{ .ticket = ticket, .range = range, .edit_generation = stamp.edit_generation };
        return ticket;
    }

    /// The caller supplies the link only after the referenced asset is durable.
    /// The retained anchor is outside Markdown and cannot be committed to disk.
    pub fn completeImport(self: *Sessions, ticket: ImportTicket, markdown: []const u8) !void {
        const entry = try self.importEntry(ticket);
        if (markdown.len > storage.max_note_bytes) return error.RecordTooLarge;
        const r = entry.pending_import.?.range;
        _ = try self.completeImportWithSelection(ticket, markdown, entry.body.selection, .caret(r.start + markdown.len));
    }
    /// The rendered or active editor both publish the single durable image link
    /// through this transaction. A widget mirrors it; it never inserts it twice.
    pub fn completeImportWithSelection(self: *Sessions, ticket: ImportTicket, markdown: []const u8, before: Selection, after: Selection) !Change {
        const entry = try self.importEntry(ticket);
        if (entry.body.getPreedit() != null) return error.InputComposition;
        if (markdown.len > storage.max_note_bytes) return error.RecordTooLarge;
        if (markdown.len == 0 or !std.unicode.utf8ValidateSlice(markdown)) return error.InvalidBody;
        const range = entry.pending_import.?.range;
        const change = try self.replaceBody(entry.stamp, .{ .range = range, .text = markdown }, before, after);
        entry.pending_import = null;
        return change;
    }

    pub fn cancelImport(self: *Sessions, ticket: ImportTicket) !void {
        const entry = try self.importEntry(ticket);
        entry.pending_import = null;
    }

    pub fn beginSave(self: *Sessions, lease: Lease, mode: SaveMode) !?Commit {
        const entry = try self.entryFor(lease);
        if (entry.saving != null) return error.SaveInProgress;
        if (entry.pending_import != null) return error.ImportInProgress;
        if (mode == .lock and entry.body.getPreedit() != null) return error.InputComposition;
        switch (mode) {
            .save => if (!entry.dirty) return null,
            .lock => if (entry.read_only) return null,
            .unlock => if (!entry.read_only) return null,
        }
        const request: Request = .{ .stamp = entry.stamp, .mode = mode, .serial = try self.issueSerial() };
        const draft = if (mode == .unlock) null else try OwnedDraft.copy(self.allocator, entry);
        entry.saving = request;
        entry.due_ns = null;
        return .{ .request = request, .draft = draft };
    }

    /// Consume one due save for this controller; hidden presentations can
    /// dispatch this without doing layout or preview work.
    pub fn beginDueSave(self: *Sessions, owner: identity.SessionHandle) !?Commit {
        self.assertThread();
        const now = self.nowNs();
        for (self.entries.items) |entry| {
            if (!entry.stamp.lease.owner.eql(owner) or entry.saving != null or entry.pending_import != null) continue;
            if (entry.due_ns) |due| {
                if (due <= now) return self.beginSave(entry.stamp.lease, .save);
            }
        }
        return null;
    }

    pub fn finishSave(self: *Sessions, receipt: Receipt) !void {
        const entry = try self.entryFor(receipt.request.stamp.lease);
        const request = entry.saving orelse return error.StaleSave;
        if (!std.meta.eql(request, receipt.request)) return error.StaleSave;
        entry.saving = null;
        const committed = receipt.result catch |err| {
            entry.save_error = err;
            return err;
        };
        entry.stamp.base_revision = committed.revision;
        entry.timestamps = committed.timestamps;
        entry.save_error = null;
        switch (request.mode) {
            .save => {
                if (entry.stamp.edit_generation == request.stamp.edit_generation) entry.dirty = false;
            },
            .lock, .unlock => {
                entry.read_only = request.mode == .lock;
                entry.dirty = false;
            },
        }
    }

    pub fn flush(self: *Sessions, lease: Lease) !void {
        try self.commitNow(lease, .save);
    }

    pub fn setReadOnly(self: *Sessions, lease: Lease, enabled: bool) !void {
        try self.commitNow(lease, if (enabled) .lock else .unlock);
    }

    pub fn flushOwner(self: *Sessions, owner: identity.SessionHandle) !void {
        self.assertThread();
        for (self.entries.items) |entry| {
            if (entry.stamp.lease.owner.eql(owner)) try self.flush(entry.stamp.lease);
        }
    }

    pub fn release(self: *Sessions, lease: Lease) !void {
        if ((try self.entryFor(lease)).body.getPreedit() != null) return error.InputComposition;
        try self.flush(lease);
        self.removeAt(try self.indexFor(lease));
    }

    pub fn releaseOwner(self: *Sessions, owner: identity.SessionHandle) !void {
        self.assertThread();
        for (self.entries.items) |*entry| {
            if (entry.stamp.lease.owner.eql(owner) and entry.body.getPreedit() != null) return error.InputComposition;
        }
        try self.flushOwner(owner);
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (self.entries.items[i].stamp.lease.owner.eql(owner)) self.removeAt(i);
        }
    }

    pub fn move(self: *Sessions, stamp: Stamp, folder_id: ?model.FolderId) !void {
        const entry = try self.editable(stamp);
        try self.flush(stamp.lease);
        const committed = try self.store.commitNote(stamp.lease.key, entry.stamp.base_revision, .{ .move = folder_id });
        entry.stamp.base_revision = committed.revision;
        entry.timestamps = committed.timestamps;
        entry.folder_id = folder_id;
    }

    pub fn delete(self: *Sessions, stamp: Stamp) !void {
        const entry = try self.editable(stamp);
        if (entry.body.getPreedit() != null) return error.InputComposition;
        try self.flush(stamp.lease);
        _ = try self.store.changeNote(stamp.lease.key, entry.stamp.base_revision, .delete);
        self.removeAt(try self.indexFor(stamp.lease));
    }

    /// Directory mutations can check for open documents before affecting
    /// their paths. A query never exposes another controller's draft.
    pub fn ownerFor(self: *Sessions, key: model.NoteKey) ?identity.SessionHandle {
        self.assertThread();
        for (self.entries.items) |entry| {
            if (std.meta.eql(entry.stamp.lease.key, key)) return entry.stamp.lease.owner;
        }
        return null;
    }

    pub fn requireUnleasedNote(self: *Sessions, key: model.NoteKey) !void {
        self.assertThread();
        for (self.entries.items) |entry| {
            if (std.meta.eql(entry.stamp.lease.key, key)) return error.DocumentInUse;
        }
    }

    pub fn requireUnleasedSubtree(self: *Sessions, library: model.Library, folder_id: ?model.FolderId) !void {
        return self.requireUnleasedSubtreeExcept(library, folder_id, null);
    }

    /// A caller may retain its clean lease until the directory commit
    /// succeeds so a rejected delete leaves its editor and undo history live.
    pub fn requireUnleasedSubtreeExcept(self: *Sessions, library: model.Library, folder_id: ?model.FolderId, clean: ?Lease) !void {
        self.assertThread();
        for (self.entries.items) |entry| {
            if (!entry.stamp.lease.key.library_id.eql(library.id)) continue;
            if (!library.containsFolder(folder_id, entry.folder_id)) continue;
            if (clean) |lease| {
                if (std.meta.eql(entry.stamp.lease, lease) and !entry.dirty and entry.saving == null and entry.pending_import == null) continue;
            }
            return error.DocumentInUse;
        }
    }

    fn applyHistory(self: *Sessions, stamp: Stamp, forward: bool) !bool {
        const entry = try self.editable(stamp);
        if (entry.body.getPreedit() != null) return error.InputComposition;
        if (entry.pending_import != null) return error.ImportInProgress;
        if ((if (forward) entry.body.previewRedo() else entry.body.previewUndo()) == null) return false;
        const generation = try identity.advance(entry.stamp.edit_generation);
        const change = if (forward) try entry.body.redo(entry.body.stamp()) else try entry.body.undo(entry.body.stamp());
        std.debug.assert(change != null);
        self.land(entry, generation, null);
        return true;
    }

    fn land(self: *Sessions, entry: *Entry, generation: u64, action: ?HistoryPreview) void {
        if (entry.pending_import) |*pending| {
            if (action) |p| {
                if (p.mapUntouched(pending.range)) |mapped| {
                    pending.range = mapped;
                    pending.edit_generation = generation;
                } else entry.pending_import = null;
            } else pending.edit_generation = generation; // title-only
        }
        entry.stamp.edit_generation = generation;
        entry.dirty = true;
        entry.due_ns = self.nowNs() + save_delay_ns;
    }

    fn stamped(self: *Sessions, stamp: Stamp) !*Entry {
        const entry = try self.entryFor(stamp.lease);
        if (!std.meta.eql(entry.stamp, stamp)) return error.StaleEdit;
        return entry;
    }

    fn commitNow(self: *Sessions, lease: Lease, mode: SaveMode) !void {
        var packet = (try self.beginSave(lease, mode)) orelse return;
        defer packet.deinit(self.allocator);
        try self.finishSave(packet.run(self.store));
    }

    fn editable(self: *Sessions, stamp: Stamp) !*Entry {
        const entry = try self.entryFor(stamp.lease);
        if (entry.read_only) return error.ReadOnly;
        if (entry.saving) |saving| {
            if (saving.mode != .save) return error.SaveInProgress;
        }
        if (!std.meta.eql(entry.stamp, stamp)) return error.StaleEdit;
        return entry;
    }

    fn importEntry(self: *Sessions, ticket: ImportTicket) !*Entry {
        const entry = try self.entryFor(ticket.stamp.lease);
        _ = try self.editable(entry.stamp);
        const pending = entry.pending_import orelse return error.StaleImport;
        if (!std.meta.eql(pending.ticket, ticket) or
            entry.stamp.base_revision != ticket.stamp.base_revision or
            entry.stamp.edit_generation != pending.edit_generation)
        {
            return error.StaleImport;
        }
        return entry;
    }

    fn indexFor(self: *Sessions, lease: Lease) !usize {
        self.assertThread();
        for (self.entries.items, 0..) |entry, i| {
            if (std.meta.eql(entry.stamp.lease, lease)) return i;
        }
        return error.StaleLease;
    }

    fn entryFor(self: *Sessions, lease: Lease) !*Entry {
        return &self.entries.items[try self.indexFor(lease)];
    }

    fn removeAt(self: *Sessions, index: usize) void {
        var entry = self.entries.swapRemove(index);
        self.destroyEntry(&entry);
    }

    fn destroyEntry(self: *Sessions, entry: *Entry) void {
        self.allocator.free(entry.title);
        entry.body.deinit();
    }

    fn issueSerial(self: *Sessions) !u64 {
        const serial = self.next_serial;
        self.next_serial = try identity.advance(serial);
        return serial;
    }

    fn nowNs(self: *Sessions) i128 {
        return std.Io.Clock.awake.now(self.store.io).toNanoseconds();
    }

    fn assertThread(self: *Sessions) void {
        std.debug.assert(self.thread == std.Thread.getCurrentId());
    }
};

fn editError(err: anyerror) anyerror {
    return switch (err) {
        error.DocumentTooLarge => error.RecordTooLarge,
        error.InvalidUtf8 => error.InvalidBody,
        else => err,
    };
}
