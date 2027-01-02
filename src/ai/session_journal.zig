//! Durable, exclusively locked session outbox. Replaying data never starts a
//! worker. Model credentials and live pointers are not part of this format.
const std = @import("std");
const builtin = @import("builtin");
const lifecycle = @import("session_lifecycle.zig");
const input = @import("session_input.zig");
const provider = @import("provider.zig");
const images = @import("image_attachments.zig");
const compact_bytes = 8 * 1024 * 1024;
const PresentationPatch = struct { prefix: usize, suffix: usize };
const ConversationId = @import("../host/identity.zig").ConversationId;
const Image = struct { path: []const u8, encoded: []const u8, captured_at: i64, offloaded: bool = false, owner: ?@import("../host/identity.zig").SessionHandle = null };
pub const Message = struct {
    role: provider.Role,
    content: []const u8,
    tool_calls: []const provider.ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,
    images: []const Image = &.{},
    image_owner: ?@import("../host/identity.zig").SessionHandle = null,
    image_transform: u64 = 0,
    origin: @FieldType(provider.Message, "origin") = .user_or_tool,
    skill: ?provider.SkillReference = null,
    file_reference_spans: @FieldType(provider.Message, "file_reference_spans") = &.{},
    workspace_reselect_required: bool = false,
    note_prompt_bytes: usize = 0,

    pub fn jsonStringify(self: Message, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(Message).@"struct".field_names) |name| {
            const omit = if (comptime std.mem.eql(u8, name, "origin")) self.origin == .user_or_tool else if (comptime std.mem.eql(u8, name, "skill")) self.skill == null else if (comptime std.mem.eql(u8, name, "file_reference_spans")) self.file_reference_spans.len == 0 else if (comptime std.mem.eql(u8, name, "workspace_reselect_required")) !self.workspace_reselect_required else if (comptime std.mem.eql(u8, name, "note_prompt_bytes")) self.note_prompt_bytes == 0 else false;
            if (!omit) {
                try writer.objectField(name);
                try writer.write(@field(self, name));
            }
        }
        try writer.endObject();
    }
};
const StoredEvent = struct {
    kind: @FieldType(lifecycle.Event, "kind"),
    conversation: @FieldType(lifecycle.Event, "conversation"),
    agent: @FieldType(lifecycle.Event, "agent") = null,
    owner: @FieldType(lifecycle.Event, "owner") = null,
    revision: u64,
    environment: u64 = 1,
    operation: @FieldType(lifecycle.Event, "operation") = null,
    parent: @FieldType(lifecycle.Event, "parent") = null,
    source_revision: ?u64 = null,
    turn: u64 = 0,
    draft: ?[]const u8 = null,
    recoverable: bool = true,
    presentation: ?[]const u8 = null,
    presentation_patch: ?PresentationPatch = null,
    context_usage: ?@import("context_usage.zig").Stored = null,
    initial_input: ?input.Receipt = null,
    initial_origin: ?@import("tool_scope.zig").Owner = null,
    child_info: ?@import("child_agent.zig").Info = null,
    child_settings: ?@import("child_agent.zig").Settings = null,
    parent_binding: ?input.Fence = null,
    targets: ?[]const @import("../host/identity.zig").SessionHandle = null,
    children: ?[]const @import("../host/identity.zig").ConversationId = null,
    task_fact: ?@import("task_budget.zig").Fact = null,
    initial_text: ?[]const u8 = null,
    workspace: @FieldType(lifecycle.Event, "workspace") = null,
    workspace_source: @FieldType(lifecycle.Event, "workspace_source") = null,
    workspace_change: @FieldType(lifecycle.Event, "workspace_change") = null,
    workspace_ack_revision: @FieldType(lifecycle.Event, "workspace_ack_revision") = null,
    conversation_model: @FieldType(lifecycle.Event, "conversation_model") = null,
    board_post: @FieldType(lifecycle.Event, "board_post") = null,
    history_pinned: ?bool = null,
    pub fn jsonStringify(self: StoredEvent, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(StoredEvent).@"struct".field_names) |name| {
            const emit = if (comptime std.mem.eql(u8, name, "child_settings") or std.mem.eql(u8, name, "child_info") or std.mem.eql(u8, name, "parent_binding") or std.mem.eql(u8, name, "targets") or std.mem.eql(u8, name, "children") or std.mem.eql(u8, name, "task_fact") or std.mem.eql(u8, name, "initial_text") or std.mem.eql(u8, name, "conversation_model") or std.mem.eql(u8, name, "presentation_patch") or std.mem.eql(u8, name, "board_post") or std.mem.eql(u8, name, "history_pinned") or std.mem.startsWith(u8, name, "workspace")) @field(self, name) != null else true;
            if (emit) {
                try writer.objectField(name);
                try writer.write(@field(self, name));
            }
        }
        try writer.endObject();
    }
};
const QueueOrder = struct { fence: input.Fence, ids: []const @import("../host/identity.zig").SubmissionId };
const Consumed = struct { receipt: input.Receipt, messages: []const Message };
const Line = struct {
    schema: u8 = 1,
    recorded_at_ms: ?u64 = null,
    event: ?StoredEvent = null,
    receipt: ?input.Receipt = null,
    order: ?QueueOrder = null,
    messages: []const Message = &.{},
    transcript: []const Message = &.{},
    consumed_batch: ?[]const Consumed = null,

    pub fn jsonStringify(self: Line, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(Line).@"struct".field_names) |name| {
            const omit = (comptime std.mem.eql(u8, name, "consumed_batch") or std.mem.eql(u8, name, "recorded_at_ms")) and @field(self, name) == null;
            if (!omit) {
                try writer.objectField(name);
                try writer.write(@field(self, name));
            }
        }
        try writer.endObject();
    }
};
pub const Journal = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []u8,
    lock_file: std.Io.File,
    // Small, mutable mirror for existing parser fixtures. The application
    // uses the file as the source of truth and retains no raw journal bytes.
    bytes: std.ArrayList(u8) = .empty,
    mirror: bool = false,
    bytes_read: u64 = 0,
    stamp: ?Stamp = null,
    compact_at: usize = compact_bytes,
    mutex: std.Io.Mutex = .init,
    checkpoint_job: ?*Checkpoint = null,
    presentation_bases: std.AutoHashMapUnmanaged(ConversationId, []u8) = .empty,

    const Stamp = struct {
        inode: std.Io.File.INode,
        size: u64,
        mtime: std.Io.Timestamp,
        ctime: std.Io.Timestamp,

        fn of(stat: std.Io.File.Stat) Stamp {
            return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime, .ctime = stat.ctime };
        }
    };

    pub fn open(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Journal {
        return openMode(a, io, dir, path, builtin.is_test);
    }

    pub fn openStreaming(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Journal {
        return openMode(a, io, dir, path, false);
    }

    fn openMode(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, mirror: bool) !Journal {
        if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOf(u8, path, "..") != null) return error.InvalidJournalPath;
        if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
        const lock_name = try std.fmt.allocPrint(a, "{s}.lock", .{path});
        defer a.free(lock_name);
        const lock_file = try dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = @fromBackingInt(0o600) });
        errdefer lock_file.close(io);
        const owned = try a.dupe(u8, path);
        errdefer a.free(owned);
        var result: Journal = .{ .allocator = a, .io = io, .dir = dir, .path = owned, .lock_file = lock_file, .mirror = mirror };
        errdefer result.bytes.deinit(a);
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return result,
            else => return err,
        };
        if (stat.kind != .file or stat.nlink != 1) return error.InvalidSessionJournal;
        result.stamp = Stamp.of(stat);
        if (!mirror) return result;
        const source = dir.readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return result,
            else => return err,
        };
        defer a.free(source);
        // A crash can interrupt an unacknowledged append. Only complete lines
        // are committed; bind validates all of them before repairing the tail.
        const committed = if (source.len == 0 or source[source.len - 1] == '\n') source.len else if (std.mem.lastIndexOfScalar(u8, source, '\n')) |index| index + 1 else 0;
        if (source.len != 0 and committed == 0) return error.InvalidSessionJournal;
        try result.bytes.appendSlice(a, source[0..committed]);
        try result.checkUnchanged();
        return result;
    }
    pub fn deinit(self: *Journal) void {
        std.debug.assert(self.checkpoint_job == null);
        self.lock_file.close(self.io);
        self.allocator.free(self.path);
        self.bytes.deinit(self.allocator);
        self.clearBases();
    }

    fn clearBases(self: *Journal) void {
        var bases = self.presentation_bases.valueIterator();
        while (bases.next()) |base| self.allocator.free(base.*);
        self.presentation_bases.deinit(self.allocator);
    }

    fn publishPresentationBase(self: *Journal, id: ConversationId, base: ?[]u8) void {
        if (self.presentation_bases.fetchRemove(id)) |prior| self.allocator.free(prior.value);
        if (base) |bytes| self.presentation_bases.putAssumeCapacity(id, bytes);
    }

    fn preparePresentationBase(self: *Journal, bytes: []const u8) !?[]u8 {
        if (!std.mem.startsWith(u8, bytes, "{\"schema\":2,")) return null;
        try self.presentation_bases.ensureUnusedCapacity(self.allocator, 1);
        return try self.allocator.dupe(u8, bytes);
    }
    pub fn bind(self: *Journal, store: *lifecycle.Store) !void {
        if (store.records.items.len != 0 or store.agents.items.len != 0) return error.JournalRequiresEmptyStore;
        errdefer {
            const allocator = store.allocator;
            store.deinit();
            store.* = lifecycle.Store.init(allocator);
        }
        if (self.mirror) {
            var lines = std.mem.splitScalar(u8, self.bytes.items, '\n');
            while (lines.next()) |line| if (line.len != 0) try self.replayLine(store, line, null);
            if (self.bytes.items.len >= self.compact_at) {
                try self.compactLocked();
            } else if (self.stamp) |stamp| if (stamp.size != self.bytes.items.len) {
                try self.replaceBytes(self.bytes.items);
            };
        } else {
            try self.replayFile(store);
            if (self.stamp) |stamp| if (stamp.size >= self.compact_at) {
                self.compactFile() catch {};
            };
        }
        try self.installPersistence(store);
    }

    /// Initialize the active journal without replaying any settled sessions.
    /// A final incomplete row was never acknowledged and is safe to truncate.
    pub fn bindActive(self: *Journal, store: *lifecycle.Store) !void {
        if (self.stamp) |stamp| if (stamp.size != 0) {
            const file = try self.dir.openFile(self.io, self.path, .{ .mode = .read_write, .follow_symlinks = false });
            defer file.close(self.io);
            if (!std.meta.eql(stamp, Stamp.of(try file.stat(self.io)))) return error.JournalConflict;
            var position = stamp.size;
            var buffer: [4096]u8 = undefined;
            while (position > 0) {
                const size: usize = @intCast(@min(position, buffer.len));
                position -= size;
                if (try file.readPositionalAll(self.io, buffer[0..size], position) != size) return error.JournalConflict;
                if (std.mem.lastIndexOfScalar(u8, buffer[0..size], '\n')) |last| {
                    position += last + 1;
                    break;
                }
            }
            if (position != stamp.size) try self.rollbackAppend(file, position);
        };
        if (self.stamp) |stamp| if (stamp.size >= self.compact_at) {
            self.compactFile() catch {};
        };
        try self.installPersistence(store);
    }

    pub fn installPersistence(self: *Journal, store: *lifecycle.Store) !void {
        store.persist = .{ .context = self, .write = writeEvent, .checkpoint = checkpoint, .try_draft = tryDraft };
        try store.revalidateRecoveredWorkspaces(self.io);
        store.input_persist = .{ .context = self, .write = writeInput, .consumed = writeConsumed, .order = writeOrder, .consume_batch = writeConsumedBatch };
        for (store.records.items) |record| {
            record.inbox.pauseLegacyInputs();
            record.inbox.persist = store.input_persist;
        }
    }
    pub fn replayIndexed(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, index: @import("history_index.zig").Bounds, spans: []const @import("history_index.zig").Span, cancel: *const std.atomic.Value(bool), store: *lifecycle.Store) !u64 {
        var parser: Journal = .{ .allocator = a, .io = io, .dir = dir, .lock_file = undefined, .path = &.{} };
        defer parser.clearBases();
        const Replay = struct {
            parser: *Journal,
            store: *lifecycle.Store,
            fn row(self: @This(), line: []const u8) anyerror!void {
                try self.parser.replayLine(self.store, line, null);
            }
        };
        return @import("history_index.zig").readSpans(io, dir, a, index, spans, cancel, Replay{ .parser = &parser, .store = store }, Replay.row);
    }

    fn replayLine(self: *Journal, store: *lifecycle.Store, line: []const u8, presentation: ?*?PresentationRow) !void {
        const parsed = try std.json.parseFromSlice(Line, self.allocator, line, .{});
        defer parsed.deinit();
        const row = parsed.value;
        if (row.schema < 1 or row.schema > 5) return error.InvalidSessionJournal;
        const patch = if (row.event) |event| event.presentation_patch else null;
        if ((row.schema == 5) != (patch != null)) return error.InvalidSessionJournal;
        if (presentation) |info| if (row.event) |event| {
            if (event.kind == .presentation) info.* = .{ .id = event.conversation, .patch = patch != null };
        };
        const kinds: u8 = @as(u8, @intFromBool(row.event != null)) + @intFromBool(row.receipt != null) + @intFromBool(row.order != null) + @intFromBool(row.consumed_batch != null);
        if (kinds != 1) return error.InvalidSessionJournal;
        if (row.schema < 4) {
            if (row.event) |event| if (workspaceEvent(event) or event.kind == .conversation_model or event.conversation_model != null) return error.InvalidSessionJournal;
            if (row.consumed_batch != null or (row.receipt != null and row.receipt.?.workspace_revision != null) or hasMessageProvenance(row.messages) or hasMessageProvenance(row.transcript)) return error.InvalidSessionJournal;
        }
        if (row.schema < 3) if (row.event) |event| if (event.kind == .task_fact or event.kind == .child_launch or event.task_fact != null or event.initial_text != null) return error.InvalidSessionJournal;
        if (row.schema == 1) if (row.event) |event| if (event.kind == .child_config or event.child_settings != null or event.kind == .child_create or event.kind == .child_bind or event.kind == .remove_family or event.child_info != null or event.parent_binding != null or event.targets != null or event.children != null or event.task_fact != null or event.kind == .task_fact or event.kind == .child_launch or event.initial_text != null or event.kind == .board_post or event.board_post != null) return error.InvalidSessionJournal;
        if (row.order) |order| {
            const record = store.find(order.fence.conversation) orelse return error.InvalidSessionJournal;
            if (order.ids.len != record.inbox.entries.items.len) return error.InvalidSessionJournal;
            const ordered = try self.allocator.alloc(*input.Entry, order.ids.len);
            defer self.allocator.free(ordered);
            for (order.ids, 0..) |id, i| {
                for (order.ids[0..i]) |prior| if (prior.eql(id)) return error.InvalidSessionJournal;
                ordered[i] = record.inbox.findLocked(id) orelse return error.InvalidSessionJournal;
            }
            @memcpy(record.inbox.entries.items, ordered[0..order.ids.len]);
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var refs: std.ArrayList(images.ContentRef) = .empty;
        defer {
            for (refs.items) |*ref| ref.release();
            refs.deinit(self.allocator);
        }
        const a = arena.allocator();
        const messages = try decode(self.allocator, a, row.messages, &refs);
        const transcript = try decode(self.allocator, a, row.transcript, &refs);
        if (row.event) |original| {
            var event: lifecycle.Event = .{ .kind = original.kind, .conversation = original.conversation, .revision = original.revision, .messages = messages };
            inline for (@typeInfo(StoredEvent).@"struct".field_names) |name| {
                if (comptime !std.mem.eql(u8, name, "presentation_patch")) @field(event, name) = @field(original, name);
            }
            if (patch) |edit| {
                if (original.kind != .presentation) return error.InvalidSessionJournal;
                const base = self.presentation_bases.get(original.conversation) orelse return error.InvalidSessionJournal;
                if (edit.prefix > base.len or edit.suffix > base.len - edit.prefix) return error.InvalidSessionJournal;
                event.presentation = try std.mem.concat(a, u8, &.{ base[0..edit.prefix], original.presentation orelse return error.InvalidSessionJournal, base[base.len - edit.suffix ..] });
            } else if (original.kind == .presentation) {
                self.publishPresentationBase(original.conversation, try self.preparePresentationBase(original.presentation orelse return error.InvalidSessionJournal));
            }
            try store.replay(event);
            self.dropRemovedPresentationBases(original);
        } else if (row.consumed_batch) |batch| {
            if (batch.len == 0 or messages.len != 0) return error.InvalidSessionJournal;
            const first = batch[0].receipt;
            const record = store.find(first.fence.conversation) orelse return error.InvalidSessionJournal;
            for (batch, 0..) |consumed, i| {
                const receipt = consumed.receipt;
                if (!receipt.fence.eql(first.fence) or receipt.turn != first.turn or receipt.request_sequence == null or receipt.request_sequence != first.request_sequence or receipt.delivery != .consumed or record.inbox.findLocked(receipt.id) == null) return error.InvalidSessionJournal;
                for (batch[0..i]) |prior| if (prior.receipt.id.eql(receipt.id)) return error.InvalidSessionJournal;
                try store.replayInput(receipt, try decode(self.allocator, a, consumed.messages, &refs));
            }
            try self.restoreTranscript(store, first, transcript);
        } else {
            try store.replayInput(row.receipt.?, messages);
            if (transcript.len != 0) try self.restoreTranscript(store, row.receipt.?, transcript);
        }
    }

    fn openSource(self: *Journal) !std.Io.File {
        const file = try self.dir.openFile(self.io, self.path, .{ .follow_symlinks = false, .allow_directory = false });
        errdefer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file or stat.nlink != 1 or !std.meta.eql(self.stamp, @as(?Stamp, Stamp.of(stat)))) return error.JournalConflict;
        return file;
    }

    fn nextCompleteLine(reader: *std.Io.File.Reader, line: *std.Io.Writer.Allocating) !?[]const u8 {
        line.clearRetainingCapacity();
        _ = reader.interface.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
            error.EndOfStream => return null, // An interrupted append has no newline.
            error.ReadFailed => return reader.err orelse err,
            else => return err,
        };
        reader.interface.toss(1);
        return line.written();
    }

    fn replayFile(self: *Journal, store: *lifecycle.Store) !void {
        const stamp = self.stamp orelse return;
        const file = try self.openSource();
        defer file.close(self.io);
        var buffer: [64 * 1024]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();
        var plan: CompactionPlan = .{ .allocator = self.allocator };
        defer plan.deinit();
        var committed: u64 = 0;
        while (try nextCompleteLine(&reader, &line)) |value| {
            const start = committed;
            committed = reader.logicalPos();
            if (value.len == 0) continue;
            var info: ?PresentationRow = null;
            try self.replayLine(store, value, &info);
            if (stamp.size >= self.compact_at) {
                if (info) |row| try plan.note(row, start, committed);
            }
        }
        self.bytes_read += reader.logicalPos();
        if (stamp.size != 0 and committed == 0) return error.InvalidSessionJournal;
        try self.checkUnchanged();
        if (plan.changed) {
            try self.applyCompaction(file, plan.spans.items, committed);
        } else if (committed < stamp.size) {
            // Repair only an uncommitted tail, after all complete records validate.
            const writable = try self.dir.openFile(self.io, self.path, .{ .mode = .read_write, .follow_symlinks = false });
            defer writable.close(self.io);
            if (!std.meta.eql(stamp, Stamp.of(try writable.stat(self.io)))) return error.JournalConflict;
            try self.rollbackAppend(writable, committed);
        }
    }

    fn restoreTranscript(self: *Journal, store: *lifecycle.Store, receipt: input.Receipt, transcript: []const provider.Message) !void {
        if (receipt.delivery != .consumed or receipt.turn == null or transcript.len == 0) return error.InvalidSessionJournal;
        const record = store.find(receipt.fence.conversation) orelse return error.InvalidSessionJournal;
        const snapshot = try @import("wire_history.zig").History.copy(self.allocator, transcript, "");
        record.recovery_history.deinit();
        record.recovery_history = snapshot;
        record.recovery_turn = receipt.turn.?;
    }
    fn workspaceEvent(event: StoredEvent) bool {
        return event.kind == .workspace_update or event.kind == .workspace_ack or event.workspace != null or event.workspace_change != null or event.workspace_source != null or event.workspace_ack_revision != null or
            (event.initial_input != null and event.initial_input.?.workspace_revision != null);
    }
    fn hasMessageProvenance(messages: anytype) bool {
        for (messages) |message| if (message.origin != .user_or_tool or message.skill != null or message.file_reference_spans.len != 0 or message.workspace_reselect_required or message.note_prompt_bytes != 0) return true;
        return false;
    }
    pub fn decode(allocator: std.mem.Allocator, a: std.mem.Allocator, source: []const Message, refs: *std.ArrayList(images.ContentRef)) ![]provider.Message {
        const messages = try a.alloc(provider.Message, source.len);
        for (source, messages) |message, *decoded| {
            var normal: std.ArrayList(images.ContentRef) = .empty;
            var offloaded: std.ArrayList(provider.OffloadedImage) = .empty;
            for (message.images) |value| {
                const size = try std.base64.standard.Decoder.calcSizeForSlice(value.encoded);
                if (size > images.max_bytes) return error.ImageTooLarge;
                const bytes = try a.alloc(u8, size);
                try std.base64.standard.Decoder.decode(bytes, value.encoded);
                const ref = cached: {
                    for (refs.items) |existing| {
                        const content = existing.content() orelse continue;
                        if (content.captured_at_ms == value.captured_at and std.mem.eql(u8, content.path, value.path) and std.mem.eql(u8, content.bytes, bytes)) break :cached existing;
                    }
                    var created = try images.ContentRef.create(allocator, value.path, bytes, value.captured_at, .{});
                    refs.append(allocator, created) catch |err| {
                        created.release();
                        return err;
                    };
                    break :cached created;
                };
                if (value.offloaded) try offloaded.append(a, .{ .reference = ref, .owner = value.owner }) else try normal.append(a, ref);
            }
            decoded.* = .{ .role = message.role, .content = message.content, .tool_calls = message.tool_calls, .tool_call_id = message.tool_call_id, .images = normal.items, .offloaded_images = offloaded.items, .image_owner = message.image_owner, .image_transform = message.image_transform, .origin = message.origin, .skill = message.skill, .file_reference_spans = message.file_reference_spans, .workspace_reselect_required = message.workspace_reselect_required, .note_prompt_bytes = message.note_prompt_bytes };
        }
        return messages;
    }
    const Checkpoint = struct {
        journal: *Journal,
        event: lifecycle.Event,
        latest_revision: u64,
        thread: ?std.Thread = null,
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        fn run(self: *Checkpoint) void {
            writeEvent(self.journal, self.event) catch |err| {
                self.failure = err;
            };
            self.journal.mutex.lockUncancelable(self.journal.io);
            self.journal.checkpoint_job = null;
            self.journal.mutex.unlock(self.journal.io);
            self.done.store(true, .release);
        }
        fn ready(raw: *anyopaque) bool {
            const self: *Checkpoint = @ptrCast(@alignCast(raw));
            return self.done.load(.acquire);
        }
        fn finish(raw: *anyopaque) !void {
            const self: *Checkpoint = @ptrCast(@alignCast(raw));
            std.debug.assert(self.done.load(.acquire));
            if (self.failure) |err| return err;
        }
        fn release(raw: *anyopaque) void {
            const self: *Checkpoint = @ptrCast(@alignCast(raw));
            if (self.thread) |thread| thread.join();
            self.journal.allocator.destroy(self);
        }
    };
    fn checkpoint(raw: *anyopaque, event: lifecycle.Event) !lifecycle.Persistence.Write {
        const self: *Journal = @ptrCast(@alignCast(raw));
        // Controller ticks never wait on another agent's journal IO.
        if (!self.mutex.tryLock()) return error.WorkerBusy;
        defer self.mutex.unlock(self.io);
        if (self.checkpoint_job != null) return error.WorkerBusy;
        const job = try self.allocator.create(Checkpoint);
        errdefer self.allocator.destroy(job);
        job.* = .{ .journal = self, .event = event, .latest_revision = event.revision };
        self.checkpoint_job = job;
        errdefer self.checkpoint_job = null;
        job.thread = try std.Thread.spawn(.{}, Checkpoint.run, .{job});
        return .{ .context = job, .ready = Checkpoint.ready, .finish = Checkpoint.finish, .release = Checkpoint.release };
    }
    fn writeEvent(raw: *anyopaque, original: lifecycle.Event) !void {
        const self: *Journal = @ptrCast(@alignCast(raw));
        var event: StoredEvent = undefined;
        inline for (@typeInfo(StoredEvent).@"struct".field_names) |name| {
            @field(event, name) = if (comptime std.mem.eql(u8, name, "presentation_patch")) null else @field(original, name);
        }
        if (event.kind == .presentation) return self.appendPresentation(event);
        const extended = event.kind == .child_config or event.child_settings != null or event.kind == .child_create or event.kind == .child_bind or event.kind == .remove_family or event.kind == .task_fact or event.kind == .child_launch or event.kind == .board_post or event.board_post != null;
        const schema: u8 = if (workspaceEvent(event) or event.kind == .conversation_model or event.kind == .history_pin or hasMessageProvenance(original.messages)) 4 else if (event.kind == .task_fact or event.kind == .child_launch) 3 else if (extended) 2 else 1;
        try self.append(.{ .schema = schema, .event = event }, original.messages, &.{});
    }

    fn appendPresentation(self: *Journal, original: StoredEvent) !void {
        const bytes = original.presentation orelse return error.InvalidSessionJournal;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var event = original;
        if (self.presentation_bases.get(event.conversation)) |base| {
            var prefix = std.mem.indexOfDiff(u8, base, bytes) orelse @min(base.len, bytes.len);
            // JSON text can differ inside a UTF-8 codepoint.
            while (prefix > 0 and prefix < bytes.len and bytes[prefix] & 0xc0 == 0x80) prefix -= 1;
            var suffix: usize = 0;
            while (suffix < @min(base.len, bytes.len) - prefix and base[base.len - suffix - 1] == bytes[bytes.len - suffix - 1]) suffix += 1;
            while (suffix > 0 and bytes[bytes.len - suffix] & 0xc0 == 0x80) suffix -= 1;
            if (prefix + suffix > bytes.len / 2 and std.mem.startsWith(u8, bytes, "{\"schema\":2,")) {
                event.presentation = bytes[prefix .. bytes.len - suffix];
                event.presentation_patch = .{ .prefix = prefix, .suffix = suffix };
            }
        }
        const next_base = if (event.presentation_patch == null) try self.preparePresentationBase(bytes) else null;
        errdefer if (next_base) |base| self.allocator.free(base);
        const line: Line = .{ .schema = if (event.presentation_patch == null) 1 else 5, .event = event };
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, line, .{});
        defer self.allocator.free(encoded);
        if (self.mirror and self.bytes.items.len >= self.compact_at) try self.compactLocked();
        try self.appendLocked(line, encoded);
        if (event.presentation_patch == null) self.publishPresentationBase(event.conversation, next_base);
    }

    fn dropRemovedPresentationBases(self: *Journal, event: StoredEvent) void {
        switch (event.kind) {
            .remove, .remove_family => {
                self.publishPresentationBase(event.conversation, null);
                for (event.children orelse &.{}) |child| self.publishPresentationBase(child, null);
            },
            else => {},
        }
    }
    fn tryDraft(raw: *anyopaque, original: lifecycle.Event) !void {
        const self: *Journal = @ptrCast(@alignCast(raw));
        const event: StoredEvent = .{ .kind = .draft, .conversation = original.conversation, .agent = original.agent, .revision = original.revision, .draft = original.draft };
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, Line{ .event = event }, .{});
        defer self.allocator.free(encoded);
        if (!self.mutex.tryLock()) return error.JournalBusy;
        defer self.mutex.unlock(self.io);
        // Presentation writers handle compaction. The draft path only appends.
        try self.appendLocked(.{ .event = event }, encoded);
    }
    fn writeInput(raw: *anyopaque, receipt: input.Receipt, messages: []const provider.Message) !void {
        const self: *Journal = @ptrCast(@alignCast(raw));
        try self.append(.{ .schema = if (receipt.workspace_revision != null or hasMessageProvenance(messages)) 4 else 1, .receipt = receipt }, messages, &.{});
    }
    fn writeConsumed(raw: *anyopaque, receipt: input.Receipt, messages: []const provider.Message, transcript: []const provider.Message) !void {
        const self: *Journal = @ptrCast(@alignCast(raw));
        try self.append(.{ .schema = if (receipt.workspace_revision != null or hasMessageProvenance(messages) or hasMessageProvenance(transcript)) 4 else 1, .receipt = receipt }, messages, transcript);
    }
    fn writeConsumedBatch(raw: *anyopaque, rows: []const input.Consumption, transcript: []const provider.Message) !void {
        const self: *Journal = @ptrCast(@alignCast(raw));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const batch = try a.alloc(Consumed, rows.len);
        for (rows, batch) |row, *item| item.* = .{ .receipt = row.receipt, .messages = try encode(a, row.payload) };
        try self.append(.{ .schema = 4, .consumed_batch = batch }, &.{}, transcript);
    }
    fn writeOrder(raw: *anyopaque, fence: input.Fence, ids: []const @import("../host/identity.zig").SubmissionId) !void {
        const self: *Journal = @ptrCast(@alignCast(raw));
        try self.append(.{ .order = .{ .fence = fence, .ids = ids } }, &.{}, &.{});
    }
    pub fn encode(a: std.mem.Allocator, source: []const provider.Message) ![]Message {
        const messages = try a.alloc(Message, source.len);
        for (source, messages) |message, *out| {
            const image_values = try a.alloc(Image, message.images.len + message.offloaded_images.len);
            for (image_values, 0..) |*value, i| {
                const ref = if (i < message.images.len) message.images[i] else message.offloaded_images[i - message.images.len].reference;
                const content = ref.content() orelse return error.EmptyAttachmentResult;
                const encoded = try a.alloc(u8, std.base64.standard.Encoder.calcSize(content.bytes.len));
                _ = std.base64.standard.Encoder.encode(encoded, content.bytes);
                value.* = .{ .path = content.path, .encoded = encoded, .captured_at = content.captured_at_ms, .offloaded = i >= message.images.len, .owner = if (i >= message.images.len) message.offloaded_images[i - message.images.len].owner else message.image_owner };
            }
            out.* = .{ .role = message.role, .content = message.content, .tool_calls = message.tool_calls, .tool_call_id = message.tool_call_id, .images = image_values, .image_owner = message.image_owner, .image_transform = message.image_transform, .origin = message.origin, .skill = message.skill, .file_reference_spans = message.file_reference_spans, .workspace_reselect_required = message.workspace_reselect_required, .note_prompt_bytes = message.note_prompt_bytes };
        }
        return messages;
    }
    fn append(self: *Journal, original: Line, source: []const provider.Message, transcript: []const provider.Message) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var line = original;
        if (line.recorded_at_ms == null) {
            const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
            line.recorded_at_ms = if (now_ms > 0) @intCast(now_ms) else 0;
        }
        // Immutable caller-owned messages remain pinned through acknowledgement.
        // Encode outside the journal lock so other agents' small controller
        // writes do not wait on full transcript serialization.
        line.messages = try encode(a, source);
        line.transcript = try encode(a, transcript);
        var encoded = try std.json.Stringify.valueAlloc(a, line, .{});
        // Serialize only the append, boundary checks and durable acknowledgement.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (line.event) |*event| if (event.kind == .checkpoint) {
            if (self.checkpoint_job) |job| if (event.conversation.eql(job.event.conversation) and event.turn == job.event.turn) {
                if (event.revision != job.latest_revision) {
                    event.revision = job.latest_revision;
                    // A handoff won the race; only that uncommon path needs
                    // to re-encode with the just-committed binding revision.
                    encoded = try std.json.Stringify.valueAlloc(a, line, .{});
                }
            };
        };
        try self.appendLocked(line, encoded);
        if (line.event) |event| self.dropRemovedPresentationBases(event);
    }

    fn appendLocked(self: *Journal, line: Line, encoded: []const u8) !void {
        const prior = if (self.stamp) |existing| existing.size else 0;
        const mirror_prior = self.bytes.items.len;
        if (self.mirror) {
            try self.bytes.ensureUnusedCapacity(self.allocator, encoded.len + 1);
            self.bytes.appendSliceAssumeCapacity(encoded);
            self.bytes.appendAssumeCapacity('\n');
        }
        errdefer self.bytes.shrinkRetainingCapacity(mirror_prior);
        const file = if (self.stamp != null) self.dir.openFile(self.io, self.path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return error.JournalConflict,
            else => return err,
        } else self.dir.createFile(self.io, self.path, .{ .exclusive = true, .read = true, .permissions = @fromBackingInt(0o600) }) catch |err| switch (err) {
            error.PathAlreadyExists => return error.JournalConflict,
            else => return err,
        };
        defer file.close(self.io);
        if (self.stamp) |stamp| if (!std.meta.eql(stamp, Stamp.of(try file.stat(self.io)))) return error.JournalConflict;
        // Append only the new record. fsync precedes publication to the store;
        // on failure roll back to the last acknowledged boundary.
        errdefer self.rollbackAppend(file, prior) catch {};
        try file.writePositionalAll(self.io, encoded, prior);
        try file.writePositionalAll(self.io, "\n", prior + encoded.len);
        try file.sync(self.io);
        self.stamp = Stamp.of(try file.stat(self.io));
        // A live handoff may commit before the checkpoint worker acquires the
        // journal. Use that committed binding revision in the later checkpoint;
        // the reverse ordering already has checkpoint-before-handoff semantics.
        if (line.event) |event| if (event.kind == .handoff) {
            if (self.checkpoint_job) |job| if (event.conversation.eql(job.event.conversation)) {
                job.latest_revision = event.revision;
            };
        };
    }

    fn rollbackAppend(self: *Journal, file: std.Io.File, prior: u64) !void {
        try file.setLength(self.io, prior);
        try file.sync(self.io);
        self.stamp = Stamp.of(try file.stat(self.io));
    }

    fn checkUnchanged(self: *Journal) !void {
        const current: ?Stamp = if (self.dir.statFile(self.io, self.path, .{})) |stat| Stamp.of(stat) else |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (!std.meta.eql(self.stamp, current)) return error.JournalConflict;
    }

    fn replaceBytes(self: *Journal, bytes: []const u8) !void {
        try self.checkUnchanged();
        var atomic = try self.dir.createFileAtomic(self.io, self.path, .{ .permissions = @fromBackingInt(0o600), .make_path = true, .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, bytes);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);
        self.stamp = Stamp.of(try self.dir.statFile(self.io, self.path, .{}));
    }

    /// Keep lifecycle and receipt events, plus each conversation's latest
    /// display state and the base it needs. Forks carry their own snapshots.
    pub fn compact(self: *Journal) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.mirror) return self.compactFile();
        try self.compactLocked();
    }

    const PresentationRow = struct { id: ConversationId, patch: bool };
    const Span = struct { start: u64, end: u64, superseded: bool = false };
    const CompactionPlan = struct {
        const Saved = struct { base: ?usize = null, patch: ?usize = null };
        allocator: std.mem.Allocator,
        latest: std.AutoHashMapUnmanaged(ConversationId, Saved) = .empty,
        spans: std.ArrayList(Span) = .empty,
        changed: bool = false,

        fn deinit(self: *CompactionPlan) void {
            self.latest.deinit(self.allocator);
            self.spans.deinit(self.allocator);
        }

        fn supersede(self: *CompactionPlan, index: ?usize) void {
            if (index) |previous| {
                self.spans.items[previous].superseded = true;
                self.changed = true;
            }
        }

        fn note(self: *CompactionPlan, row: PresentationRow, start: u64, end: u64) !void {
            const index = self.spans.items.len;
            try self.spans.append(self.allocator, .{ .start = start, .end = end });
            const entry = try self.latest.getOrPut(self.allocator, row.id);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const saved = entry.value_ptr;
            self.supersede(saved.patch);
            if (row.patch) {
                saved.patch = index;
            } else {
                self.supersede(saved.base);
                saved.* = .{ .base = index };
            }
        }
    };

    fn compactFile(self: *Journal) !void {
        const stamp = self.stamp orelse return;
        const file = try self.openSource();
        defer file.close(self.io);
        var buffer: [64 * 1024]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();
        const Header = struct { event: ?struct { kind: @FieldType(lifecycle.Event, "kind"), conversation: ConversationId, presentation_patch: ?PresentationPatch = null } = null };
        var plan: CompactionPlan = .{ .allocator = self.allocator };
        defer plan.deinit();
        var offset: u64 = 0;
        while (try nextCompleteLine(&reader, &line)) |value| {
            const end = reader.logicalPos();
            defer offset = end;
            if (value.len == 0) continue;
            const parsed = try std.json.parseFromSlice(Header, self.allocator, value, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            if (parsed.value.event) |event| if (event.kind == .presentation)
                try plan.note(.{ .id = event.conversation, .patch = event.presentation_patch != null }, offset, end);
        }
        self.bytes_read += reader.logicalPos();
        if (offset != stamp.size) return error.JournalConflict;
        if (plan.changed) try self.applyCompaction(file, plan.spans.items, offset);
    }

    fn applyCompaction(self: *Journal, source: std.Io.File, spans: []const Span, committed: u64) !void {
        var atomic = try self.dir.createFileAtomic(self.io, self.path, .{ .permissions = @fromBackingInt(0o600), .replace = true });
        defer atomic.deinit(self.io);
        var position: u64 = 0;
        var total: u64 = 0;
        for (spans) |span| {
            if (!span.superseded) continue;
            try self.copySpan(source, atomic.file, position, span.start, &total);
            position = span.end;
        }
        try self.copySpan(source, atomic.file, position, committed, &total);
        try atomic.file.sync(self.io);
        try self.checkUnchanged();
        try atomic.replace(self.io);
        self.stamp = Stamp.of(try self.dir.statFile(self.io, self.path, .{}));
    }

    fn copySpan(self: *Journal, source: std.Io.File, target: std.Io.File, start: u64, end: u64, total: *u64) !void {
        var buffer: [64 * 1024]u8 = undefined;
        var position = start;
        while (position < end) {
            const chunk = buffer[0..@intCast(@min(end - position, buffer.len))];
            if (try source.readPositionalAll(self.io, chunk, position) != chunk.len) return error.JournalConflict;
            self.bytes_read += chunk.len;
            try target.writePositionalAll(self.io, chunk, total.*);
            total.* += chunk.len;
            position += chunk.len;
        }
    }

    fn compactLocked(self: *Journal) !void {
        const Header = struct { event: ?struct { kind: @FieldType(lifecycle.Event, "kind"), conversation: ConversationId, presentation_patch: ?PresentationPatch = null } = null };
        const MirrorSpan = struct { start: usize, end: usize, superseded: bool = false };
        const Saved = struct { base: ?usize = null, patch: ?usize = null };
        var latest = std.AutoHashMap(ConversationId, Saved).init(self.allocator);
        defer latest.deinit();
        var spans: std.ArrayList(MirrorSpan) = .empty;
        defer spans.deinit(self.allocator);
        var lines = std.mem.splitScalar(u8, self.bytes.items, '\n');
        var offset: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) {
                offset += 1;
                continue;
            }
            const parsed = try std.json.parseFromSlice(Header, self.allocator, line, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            const index = spans.items.len;
            try spans.append(self.allocator, .{ .start = offset, .end = offset + line.len + 1 });
            if (parsed.value.event) |event| if (event.kind == .presentation) {
                const entry = try latest.getOrPut(event.conversation);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                const saved = entry.value_ptr;
                if (saved.patch) |prior| spans.items[prior].superseded = true;
                if (event.presentation_patch != null) {
                    saved.patch = index;
                } else {
                    if (saved.base) |prior| spans.items[prior].superseded = true;
                    saved.* = .{ .base = index };
                }
            };
            offset += line.len + 1;
        }
        var kept: std.ArrayList(u8) = .empty;
        errdefer kept.deinit(self.allocator);
        for (spans.items) |span| if (!span.superseded) try kept.appendSlice(self.allocator, self.bytes.items[span.start..span.end]);
        if (kept.items.len < self.bytes.items.len or (self.stamp != null and self.stamp.?.size != self.bytes.items.len)) {
            try self.replaceBytes(kept.items);
            self.bytes.deinit(self.allocator);
            self.bytes = kept;
        } else kept.deinit(self.allocator);
        self.compact_at = @max(compact_bytes, self.bytes.items.len *| 2);
    }
};
