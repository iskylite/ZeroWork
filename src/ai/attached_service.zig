//! Process-owned adapter for the existing assistant hosts. Windows register
//! controller bridges; they never own or duplicate execution slots.
const std = @import("std");
const runtime = @import("session_runtime.zig");
const identity = @import("../host/identity.zig");
const legacy = @import("assistant_store.zig");
const Journal = @import("session_journal.zig").Journal;
pub const Bridge = struct {
    agent: identity.AgentId,
    window: identity.WindowId,
    context: *anyopaque,
    pump: *const fn (*anyopaque) anyerror!void,
    released: *const fn (*anyopaque) bool,
    destroy: *const fn (*anyopaque) void,
    flush: ?*const fn (*anyopaque) anyerror!void = null,
    ending: ?identity.HostOperationId = null,
    ending_fence: ?runtime.input.Fence = null,
    flush_pending: bool = false,
    disposed: bool = false,
};

pub const Host = struct {
    allocator: std.mem.Allocator,
    service: runtime.Service,
    presentations: legacy.Store,
    bridges: std.ArrayList(Bridge) = .empty,
    pumping: bool = false,
    closing: bool = false,
    journal: ?Journal = null,
    journal_io: ?*std.Io.Threaded = null,
    journal_dir: ?std.Io.Dir = null,
    data_root: ?[]u8 = null,
    local_file_reference_key: ?@import("../host/local_file_reference.zig").Key = null,
    persistence_failure: ?anyerror = null,
    /// V0.7 §12.2: last host stall sweep timestamp (monotonic ns).
    last_stall_sweep: i128 = 0,
    /// V0.7 §12.2: members marked "疑似卡住" (running but counters idle).
    stuck_members: std.AutoHashMap(@import("../host/identity.zig").AgentId, u32),
    pub fn init(a: std.mem.Allocator) Host {
        return .{ .allocator = a, .service = runtime.Service.init(a), .presentations = legacy.Store.init(a), .stuck_members = std.AutoHashMap(@import("../host/identity.zig").AgentId, u32).init(a) };
    }
    pub fn referenceProjection(self: *Host, conversation: identity.ConversationId) ?@import("../host/local_file_reference.zig").Projection {
        const key = self.local_file_reference_key orelse return null;
        var projection: @import("../host/local_file_reference.zig").Projection = .{ .key = key, .conversation = conversation };
        var current = conversation;
        while (projection.count < projection.ancestors.len) {
            const record = self.service.store.find(current) orelse break;
            const inherited = record.parent orelse if (record.child) |child|
                if (child.info.context_source) |source| source.conversation else break
            else
                break;
            if (inherited.eql(conversation) or projection.contains(inherited)) break;
            projection.ancestors[projection.count] = inherited;
            projection.count += 1;
            current = inherited;
        }
        return projection;
    }
    pub fn bridgeFor(self: *Host, agent: identity.AgentId) ?*Bridge {
        for (self.bridges.items) |*bridge| if (bridge.agent.eql(agent) and !bridge.disposed) return bridge;
        return null;
    }
    /// Every live bridge attached to this Owner. Owner ↔ Agent is 1 : N, so
    /// Tab/Group close, group dissolve and session→group promotion must all
    /// walk this list rather than acting on the first match.
    pub fn bridgesForOwner(self: *Host, owner: @import("tool_scope.zig").Owner, out: []*Bridge) []const *Bridge {
        var count: usize = 0;
        for (self.bridges.items) |*bridge| {
            if (bridge.disposed or count == out.len) continue;
            const runner = self.service.runnerFor(bridge.agent) orelse continue;
            if (runner.agent.role != .attached or runner.agent.closing or !runner.agent.owner.eql(owner)) continue;
            out[count] = bridge;
            count += 1;
        }
        return out[0..count];
    }
    /// Called once under the application's existing data-scope ownership. The
    /// journal's exclusive OS lock excludes a second live writer. No saved
    /// worker/lease can be revived by replay in this newly owned process.
    pub fn ensurePersistence(self: *Host, data_root: []const u8) !void {
        try self.ensurePersistenceMode(data_root, false);
    }
    pub fn ensureIndexedPersistence(self: *Host, data_root: []const u8) !void {
        try self.ensurePersistenceMode(data_root, true);
    }
    fn ensurePersistenceMode(self: *Host, data_root: []const u8, indexed: bool) !void {
        if (self.data_root) |root| {
            if (!std.mem.eql(u8, root, data_root)) return error.AiDataScopeChanged;
            return;
        }
        // Layout/owner polling must not repeatedly reopen and replay a journal
        // which already failed. A fresh Host (application restart) retries it.
        if (self.persistence_failure) |err| return err;
        self.loadPersistence(data_root, indexed) catch |err| {
            self.persistence_failure = err;
            return err;
        };
    }
    fn loadPersistence(self: *Host, data_root: []const u8, indexed: bool) !void {
        if (self.service.store.records.items.len != 0 or self.service.runners.items.len != 0 or self.presentations.states.items.len != 0) return error.JournalRequiresEmptyStore;
        const io = try self.allocator.create(std.Io.Threaded);
        errdefer self.allocator.destroy(io);
        io.* = .init(self.allocator, .{});
        errdefer io.deinit();
        const dir = try std.Io.Dir.cwd().openDir(io.io(), data_root, .{});
        errdefer dir.close(io.io());
        const root = try self.allocator.dupe(u8, data_root);
        errdefer self.allocator.free(root);
        self.journal = if (indexed)
            try Journal.openStreaming(self.allocator, io.io(), dir, @import("history_index.zig").Source.active.path())
        else
            try Journal.open(self.allocator, io.io(), dir, "ai-sessions.jsonl");
        errdefer {
            self.journal.?.deinit();
            self.journal = null;
            self.service.store.deinit();
            self.service.store = @import("session_lifecycle.zig").Store.init(self.allocator);
            self.presentations.deinit();
            self.presentations = legacy.Store.init(self.allocator);
            self.presentations.authority = &self.service;
        }
        if (indexed) {
            try self.journal.?.bindActive(&self.service.store);
        } else {
            try self.journal.?.bind(&self.service.store);
            for ([_]bool{ true, false }) |is_child| for (self.service.store.records.items) |record| {
                if (record.needs_recovery and (record.child != null) == is_child) try self.service.store.recoverOrphan(record.id, .{ .worker_joined = true, .dispatch_closed = true, .local_released = true, .transcript_saved = true });
            };
            try self.service.store.recoverTasks();
            for (self.service.store.records.items) |record| {
                const origin = record.initial_origin orelse return error.MissingConversationOrigin;
                const state = if (record.child != null) try self.presentations.createChildPresentation(record, origin) else try self.presentations.create(origin);
                state.conversation_id = record.id;
                state.binding_revision = record.revision;
                state.selected = false;
                state.ended = true;
                state.historical_environment = true;
                state.listed = record.child == null;
                state.phase = .stopped;
                if (record.conversation_model) |model| try state.controls.restoreConversationModel(self.allocator, model);
                state.wire_history = try @import("wire_history.zig").History.copy(self.allocator, record.history.messages, "");
                state.wire_history.usage = record.history.usage;
                if (record.draft) |text| state.draft = try self.allocator.dupe(u8, text);
                const presentation = @import("conversation_presentation.zig");
                state.history = try presentation.restoreHistory(self.allocator, record.presentation, record.last_turn, record.history.messages);
                if (state.panel_layout == null) state.panel_layout = presentation.restorePanelLayout(self.allocator, record.presentation);
                if (record.history_pinned) {
                    try self.presentations.reserveHistoryPin(state.id, true);
                    self.presentations.projectHistoryPin(state.id, true);
                }
            }
        }
        self.local_file_reference_key = @import("../host/local_file_reference.zig").loadOrCreate(io.io(), dir) catch |err| blk: {
            std.log.warn("AI local file reference key unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
        self.journal_io = io;
        self.journal_dir = dir;
        self.presentations.authority = &self.service;
        self.service.store.share_storage = .{ .io = io.io(), .dir = dir };
        self.data_root = root;
    }
    pub fn adoptArchive(self: *Host, recovered: *@import("session_lifecycle.zig").Store) !void {
        const store = &self.service.store;
        for (recovered.records.items) |record| {
            if (store.find(record.id) != null) return error.ConversationAlreadyLoaded;
            _ = record.initial_origin orelse return error.MissingConversationOrigin;
        }
        try store.records.ensureUnusedCapacity(self.allocator, recovered.records.items.len);
        try store.task_facts.ensureUnusedCapacity(self.allocator, recovered.task_facts.items.len);
        try store.board_posts.ensureUnusedCapacity(self.allocator, recovered.board_posts.items.len);
        try self.presentations.states.ensureUnusedCapacity(self.allocator, recovered.records.items.len);
        try self.journal.?.installPersistence(recovered);
        for ([_]bool{ true, false }) |is_child| for (recovered.records.items) |record| {
            if (record.needs_recovery and (record.child != null) == is_child) try recovered.recoverOrphan(record.id, .{ .worker_joined = true, .dispatch_closed = true, .local_released = true, .transcript_saved = true });
        };
        try recovered.recoverTasks();
        store.task_facts.appendSliceAssumeCapacity(recovered.task_facts.items);
        recovered.task_facts.clearRetainingCapacity();
        store.board_posts.appendSliceAssumeCapacity(recovered.board_posts.items);
        recovered.board_posts.clearRetainingCapacity();
        for (recovered.records.items) |record| {
            record.inbox.budget = &store.budget;
            store.records.appendAssumeCapacity(record);
        }
        recovered.records.clearRetainingCapacity();
    }
    pub fn archivePresentation(self: *Host, record: *@import("session_lifecycle.zig").Record) !void {
        const origin = record.initial_origin orelse return error.MissingConversationOrigin;
        if (record.child == null) try self.presentations.addArchive(record.id, origin, .{});
        const state = if (record.child != null) try self.presentations.createChildPresentation(record, origin) else self.presentations.findConversation(record.id).?;
        if (!state.indexed_archive and state.historical_environment) return;
        var wire = try @import("wire_history.zig").History.copy(self.allocator, record.history.messages, "");
        errdefer wire.deinit();
        wire.usage = record.history.usage;
        const draft = if (record.draft) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (draft) |value| self.allocator.free(value);
        var controls: legacy.Controls = .{};
        errdefer controls.deinit(self.allocator);
        if (record.conversation_model) |model| try controls.restoreConversationModel(self.allocator, model);
        const presentation = @import("conversation_presentation.zig");
        state.history = try presentation.restoreHistory(self.allocator, record.presentation, record.last_turn, record.history.messages);
        if (state.panel_layout == null) state.panel_layout = presentation.restorePanelLayout(self.allocator, record.presentation);
        state.controls = controls;
        state.wire_history = wire;
        state.draft = draft;
        state.binding_revision = record.revision;
        state.ended = true;
        state.historical_environment = true;
        state.indexed_archive = false;
        state.phase = .stopped;
    }
    pub fn register(self: *Host, bridge: Bridge) !void {
        self.presentations.authority = &self.service;
        if (self.closing or self.bridgeFor(bridge.agent) != null) return error.AgentBridgeConflict;
        _ = self.service.runnerFor(bridge.agent) orelse return error.AgentNotFound;
        try self.bridges.append(self.allocator, bridge);
    }
    /// Caller first saves any presentation moved into the currently visible
    /// host. A live legacy worker must be drained, never declared stopped.
    pub fn migrate(self: *Host, state: *legacy.State, released: @import("session_lifecycle.zig").Released) !void {
        self.presentations.authority = &self.service;
        if (!released.worker_joined or !released.dispatch_closed or !released.local_released or !released.transcript_saved) return error.ResourceCleanupPending;
        if (state.phase == .running or state.phase == .approval) return error.LegacyWorkerStillRunning;
        if (state.wire_history.failure != null) return error.ConversationNotRecoverable;
        const record = try self.service.store.migrateWithOrigin(state.conversation_id, state.owner, state.binding_revision, state.selected and !state.ended and !state.closed, state.wire_history.messages, state.draft, state.current_turn.id, state.initial_owner orelse state.owner);
        state.binding_revision = record.revision;
        state.ended = record.binding == null;
        state.selected = record.binding != null;
    }
    pub fn pump(self: *Host) !void {
        if (self.pumping) return;
        self.pumping = true;
        defer self.pumping = false;
        var failure: ?anyerror = null;
        var bridge_index: usize = 0;
        while (bridge_index < self.bridges.items.len) : (bridge_index += 1) {
            const bridge = self.bridges.items[bridge_index];
            if (!bridge.disposed) bridge.pump(bridge.context) catch |err| {
                if (failure == null) failure = err;
            };
        }
        self.service.poll() catch |err| {
            if (failure == null) failure = err;
        };
        self.service.store.collectPresentations();
        for (self.service.store.records.items) |record| if (self.presentations.findConversation(record.id)) |state| {
            state.binding_revision = record.revision;
            if (record.binding) |binding| {
                state.owner = binding.owner;
            } else if (record.closed_revision != null) {
                state.ended = true;
                state.selected = false;
            }
        };
        if (failure) |err| return err;
    }
    pub fn closeWindow(self: *Host, window: identity.WindowId) !bool {
        var failure: ?anyerror = null;
        for (self.bridges.items) |*bridge| {
            if (bridge.disposed or bridge.window != window) continue;
            // Preserve the window's final draft before an idle End can commit.
            if (bridge.flush) |flush| {
                bridge.flush_pending = true;
                flush(bridge.context) catch |err| {
                    if (err == error.ResourceCleanupPending or err == error.JournalBusy) continue;
                    if (failure == null) failure = err;
                    const active = self.service.runnerFor(bridge.agent).?;
                    if (active.agent.current) |id| self.service.stop(self.service.store.fence(id) catch continue) catch {};
                    continue;
                };
                bridge.flush_pending = false;
            }
            const runner = self.service.runnerFor(bridge.agent).?;
            if (runner.agent.current) |id| {
                const ticket = self.service.store.fence(id) catch |err| {
                    if (failure == null) failure = err;
                    continue;
                };
                if (self.service.store.find(id).?.ending) |ending| {
                    bridge.ending = ending.operation;
                } else if (bridge.ending_fence == null or !bridge.ending_fence.?.eql(ticket)) bridge.ending = identity.HostOperationId.generate();
                bridge.ending_fence = ticket;
                self.service.endConversation(ticket, bridge.ending.?) catch |err| {
                    if (failure == null) failure = err;
                };
            }
        }
        self.pump() catch |err| {
            if (failure == null) failure = err;
        };
        if (failure) |err| return err;
        return self.windowReady(window);
    }
    pub fn windowReady(self: *Host, window: identity.WindowId) bool {
        var ready = true;
        for (self.bridges.items) |bridge| {
            if (bridge.disposed or bridge.window != window) continue;
            const runner = self.service.runnerFor(bridge.agent).?;
            if (bridge.flush_pending or runner.thread != null or runner.agent.busy or runner.pending_commit or runner.pending_notify or runner.agent.current != null or !bridge.released(bridge.context)) ready = false;
        }
        return ready and !self.service.store.presentationPending();
    }
    pub fn releaseWindow(self: *Host, window: identity.WindowId) !void {
        if (!try self.closeWindow(window)) return error.ResourceCleanupPending;
        for (self.bridges.items) |*bridge| if (!bridge.disposed and bridge.window == window) {
            try self.service.retire(bridge.agent);
            bridge.destroy(bridge.context);
            bridge.disposed = true;
        };
    }
    pub fn shutdown(self: *Host) !bool {
        self.closing = true;
        var ready = true;
        var failure: ?anyerror = null;
        // Iterate every owner, including agents hidden in another window.
        for (self.bridges.items) |bridge| if (!bridge.disposed) {
            const done = self.closeWindow(bridge.window) catch |err| {
                if (failure == null) failure = err;
                ready = false;
                continue;
            };
            ready = ready and done;
        };
        for (self.service.store.records.items) |record| if (record.binding) |binding| {
            if (self.service.runnerFor(binding.agent) != null) {
                ready = false;
                continue;
            }
            // Only a migration proven quiescent can have no executor at all.
            const ticket = self.service.store.fence(record.id) catch |err| {
                if (failure == null) failure = err;
                continue;
            };
            const operation = if (record.ending) |ending| ending.operation else identity.HostOperationId.generate();
            _ = self.service.store.beginEnd(ticket, operation) catch |err| {
                if (failure == null) failure = err;
                continue;
            };
            self.service.store.commitEnd(ticket, operation, .{ .worker_joined = true, .dispatch_closed = true, .local_released = true, .transcript_saved = true }) catch |err| {
                if (failure == null) failure = err;
            };
        };
        self.service.store.pollPresentations() catch |err| {
            if (failure == null) failure = err;
        };
        if (failure) |err| return err;
        return ready and !self.service.store.presentationPending();
    }
    pub fn deinit(self: *Host) !void {
        self.stuck_members.deinit();
        if (!try self.shutdown()) return error.ResourceCleanupPending;
        for (self.bridges.items) |*bridge| if (!bridge.disposed) {
            bridge.destroy(bridge.context);
            bridge.disposed = true;
        };
        self.service.deinit();
        self.presentations.deinit();
        self.bridges.deinit(self.allocator);
        if (self.journal) |*journal| journal.deinit();
        if (self.journal_io) |io| {
            if (self.journal_dir) |dir| dir.close(io.io());
            io.deinit();
            self.allocator.destroy(io);
        }
        if (self.data_root) |root| self.allocator.free(root);
    }
};
