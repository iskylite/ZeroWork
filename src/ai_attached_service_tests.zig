const std = @import("std");
const attached = @import("ai/attached_service.zig");
const runtime = @import("ai/session_runtime.zig");
const provider = @import("ai/provider.zig");
const identity = @import("host/identity.zig");
const legacy = @import("ai/assistant_store.zig");
const tools = @import("ai/plugin_tools.zig");
const host = @import("ai/host_tools.zig");
const a = std.testing.allocator;

test "AiHost integration private history replay fixture preserves readable recovery" {
    const fixture = std.c.getenv("ZEROWORK_AI_HISTORY_REPLAY_FIXTURE") orelse return error.SkipZigTest;
    // Never open the supplied file for writing or locking. Recovery owns only
    // a second copy in the test directory, including any appended recovery facts.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, std.mem.span(fixture), a, .limited(64 * 1024 * 1024));
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ai-sessions.jsonl", .data = bytes });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    var conversations: usize = 0;
    {
        var recovered = attached.Host.init(a);
        defer recovered.deinit() catch unreachable;
        try recovered.ensurePersistence(path);
        conversations = recovered.service.store.records.items.len;
        try std.testing.expect(conversations != 0);
        try std.testing.expectEqual(@as(usize, 0), recovered.service.runners.items.len);
        std.debug.print("PRIVATE_HISTORY_REPLAY_PASS conversations={d} facts={d} workers=0\n", .{ conversations, recovered.service.store.task_facts.items.len });
    }
    var reopened = attached.Host.init(a);
    defer reopened.deinit() catch unreachable;
    try reopened.ensurePersistence(path);
    try std.testing.expectEqual(conversations, reopened.service.store.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), reopened.service.runners.items.len);
}

test "AiHost integration legacy task counters replay without changing history or executing work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    var conversation: identity.ConversationId = undefined;
    {
        var first = attached.Host.init(a);
        defer first.deinit() catch unreachable;
        try first.ensurePersistence(path);
        const agent = try first.service.store.attach(.{ .session = 7 });
        const ticket = try first.service.store.create(agent.id);
        conversation = ticket.conversation;
        try first.service.store.checkpoint(ticket, 1, &.{ .{ .content = "legacy question" }, .{ .role = .assistant, .content = "preserved answer" } }, true);
        const root = identity.TaskId.generate();
        try @import("ai/session_lifecycle.zig").Store.persistTask(&first.service.store, .{ .root = root, .task = root, .conversation = conversation, .agent = agent.id, .generation = 1, .status = .succeeded, .counters = .{ .requests = 2, .calls = 3 } });
    }
    const current = try tmp.dir.readFileAlloc(std.testing.io, "ai-sessions.jsonl", a, .unlimited);
    defer a.free(current);
    const old = try std.mem.replaceOwned(u8, a, current, "\"counters\":{", "\"counters\":{\"max_requests\":16,\"max_calls\":64,");
    defer a.free(old);
    try std.testing.expect(old.len > current.len);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ai-sessions.jsonl", .data = old });
    var recovered = attached.Host.init(a);
    defer recovered.deinit() catch unreachable;
    try recovered.ensurePersistence(path);
    try recovered.ensurePersistence(path);
    try std.testing.expectEqualStrings("preserved answer", recovered.service.store.find(conversation).?.history.messages[1].content);
    try std.testing.expectEqual(@as(usize, 1), recovered.service.store.task_facts.items.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.service.store.task_facts.items[0].fact.counters.requests);
    try std.testing.expectEqual(@as(usize, 0), recovered.service.runners.items.len);
    try std.testing.expect(recovered.persistence_failure == null);
}

test "AiHost integration failed journal initialization stays failed instead of replaying on each poll" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ai-sessions.jsonl", .data = "{\"schema\":255}\n" });
    var failed = attached.Host.init(a);
    defer failed.deinit() catch unreachable;
    try std.testing.expectError(error.InvalidSessionJournal, failed.ensurePersistence(path));
    try std.testing.expect(failed.journal == null and failed.data_root == null);
    // A changed file would make a repeated open observable. Only a fresh Host
    // retries recovery; ordinary layout polling keeps the captured failure.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ai-sessions.jsonl", .data = "" });
    for (0..16) |_| try std.testing.expectError(error.InvalidSessionJournal, failed.ensurePersistence(path));
    var fresh = attached.Host.init(a);
    defer fresh.deinit() catch unreachable;
    try fresh.ensurePersistence(path);
    try std.testing.expect(fresh.persistence_failure == null);
}
const Fixture = struct {
    controller_thread: std.Thread.Id,
    runner: ?*runtime.Runner = null,
    bridge: @import("ui/ai_tools.zig").Bridge,
    table: ?tools.RequestTable = null,
    definitions: []provider.ToolDefinition = &.{},
    released: bool = true,
    disposed: bool = false,
    completed: usize = 0,
    controller_calls: usize = 0,
    query: bool = false,
    capture_count: usize = 0,
    fail_answer_once: bool = false,
    fail_capture: bool = false,
    expect_answer_only: bool = false,
    shared: ?*attached.Host = null,
    final_draft: ?[]const u8 = null,
    flush_failure: ?anyerror = null,
    fail_projection_once: bool = false,
    projection_failure: ?anyerror = null,
    completion_attempts: usize = 0,
    worker_releases: usize = 0,
    late_release_checks: usize = 0,
    fail_worker_release: bool = false,
    pending_worker_release: bool = false,
    reasoning_test: bool = false,
    reasoning: @import("ai/live_reasoning.zig").State = .{},
    calls: std.atomic.Value(usize) = .init(0),
    release: std.atomic.Value(bool) = .init(false),
    fn init() Fixture {
        return .{ .controller_thread = std.Thread.getCurrentId(), .bridge = @import("ui/ai_tools.zig").Bridge.init(a) };
    }
    fn deinit(self: *Fixture) void {
        if (self.table) |*table| table.deinit();
        self.bridge.deinit();
    }
    fn backend(self: *Fixture) runtime.Backend {
        return .{ .context = self, .capture = capture, .prepare = prepare, .completed = complete, .local_released = localReleased, .release_worker = releaseWorker };
    }
    fn capture(raw: *anyopaque, context: runtime.Context) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        try std.testing.expectEqual(self.controller_thread, std.Thread.getCurrentId());
        self.capture_count += 1;
        if (self.fail_capture) return error.ContextUnavailable;
        if (self.query) {
            if (self.table) |*table| table.deinit();
            self.table = try tools.RequestTable.initWithHost(a, .{ .owner = context.owner, .members = .{} }, &.{}, &.{}, context.authority(), &.{.{ .authority = .conversation_context, .definition = .{ .id = "host.get_current_context", .schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}" } }});
            self.definitions = try tools.providerDefinitions(&self.table.?, self.table.?.arena.allocator());
        }
    }
    fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: std.Io, context: runtime.Context) !runtime.Prepared {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        try std.testing.expect(self.controller_thread != std.Thread.getCurrentId());
        return .{ .reasoning = if (self.reasoning_test) &self.reasoning else null, .provider = .{ .ctx = self, .chat = chat, .models = models }, .request = .{ .model = "test", .system = "", .messages = &.{}, .tools = self.definitions, .tool_table = if (self.table) |*table| table else null }, .scope = .{ .owner = context.owner, .members = .{} }, .host = if (self.query) .{ .context = self, .execute = unsupported, .execute_host = invoke } else null };
    }
    fn unsupported(_: *anyopaque, _: @import("ai/tool_loop.zig").Invocation, _: std.mem.Allocator, _: ?*provider.CancelToken) !@import("ai/tool_loop.zig").Outcome {
        return error.UnexpectedLegacyDispatch;
    }
    fn invoke(raw: *anyopaque, invocation: host.Invocation, _: std.mem.Allocator, cancel: ?*provider.CancelToken) !host.Result {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        const Exchange = struct {
            fixture: *Fixture,
            invocation: host.Invocation,
            fn run(ptr: *anyopaque) !void {
                const value: *@This() = @ptrCast(@alignCast(ptr));
                try std.testing.expectEqual(value.fixture.controller_thread, std.Thread.getCurrentId());
                const context = value.fixture.runner.?.context.?;
                try std.testing.expect(value.invocation.context.conversation_id.eql(context.fence.conversation));
                try std.testing.expect(value.invocation.context.task_id.eql(context.task));
                value.fixture.controller_calls += 1;
                if (value.fixture.reasoning_test) {
                    value.fixture.reasoning.set(if (value.fixture.controller_calls == 1) .high else null, value.fixture.controller_calls == 1);
                }
            }
        };
        var exchange: Exchange = .{ .fixture = self, .invocation = invocation };
        try self.bridge.callController(&exchange, Exchange.run, cancel);
        return .{ .status = .succeeded, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
    }
    fn models(_: *anyopaque, allocator: std.mem.Allocator) ![]provider.ModelInfo {
        return allocator.alloc(provider.ModelInfo, 0);
    }
    fn chat(raw: *anyopaque, request: provider.ChatRequest, sink: *const fn (*anyopaque, provider.Delta) void, sink_context: *anyopaque) !provider.ChatStats {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        const call = self.calls.fetchAdd(1, .acq_rel);
        while (!self.release.load(.acquire)) {
            if (request.cancel) |cancel| if (cancel.isCancelled()) return error.Cancelled;
            std.Thread.yield() catch {};
        }
        if (self.reasoning_test) {
            try std.testing.expectEqual(if (call == 0) @as(?provider.Effort, .low) else if (call == 1) @as(?provider.Effort, .high) else null, request.effort);
            try std.testing.expectEqual(@as(?bool, call < 2), request.thinking);
            if (call < 2) {
                sink(sink_context, .{ .tool_plan = .{ .index = 0, .call_id = if (call == 0) "reasoning-low" else "reasoning-high", .name = self.definitions[0].name(), .arguments = "{}" } });
                sink(sink_context, .done);
                return .{};
            }
        }
        if (self.fail_answer_once and call == 1) {
            self.fail_answer_once = false;
            return error.ProviderFailure;
        }
        if (self.expect_answer_only) try std.testing.expectEqual(@as(usize, 0), request.tools.len);
        if (self.query and call == 0) sink(sink_context, .{ .tool_plan = .{ .index = 0, .call_id = "owned-query", .name = self.definitions[0].name(), .arguments = "{}" } }) else sink(sink_context, .{ .text = "completed" });
        sink(sink_context, .done);
        return .{};
    }
    fn complete(raw: *anyopaque, runner: *runtime.Runner) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.completion_attempts += 1;
        if (self.projection_failure) |err| return err;
        try std.testing.expectEqual(self.controller_thread, std.Thread.getCurrentId());
        try std.testing.expect(runner.thread == null and runner.saved and !runner.agent.busy);
        if (self.fail_projection_once) {
            self.fail_projection_once = false;
            return error.ProjectionBusy;
        }
        self.completed += 1;
    }
    fn releaseWorker(raw: *anyopaque) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        const runner = self.runner.?;
        try std.testing.expectEqual(self.controller_thread, std.Thread.getCurrentId());
        try std.testing.expect(runner.thread == null and !runner.agent.busy and runner.saved and !runner.pending_commit and !runner.pending_notify);
        if (self.pending_worker_release) return error.ResourceCleanupPending;
        if (self.fail_worker_release) return error.BackendSaveFailed;
        if (self.table) |*table| table.deinit();
        self.table = null;
        self.definitions = &.{};
        try self.bridge.clear();
        self.worker_releases += 1;
    }
    fn localReleased(raw: *anyopaque, _: runtime.Context) bool {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.runner.?.worker_released) self.late_release_checks += 1;
        return self.released;
    }
    fn pump(raw: *anyopaque) !void {
        @as(*Fixture, @ptrCast(@alignCast(raw))).bridge.pump(undefined);
    }
    fn flush(raw: *anyopaque) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.flush_failure) |err| return err;
        const text = self.final_draft orelse return;
        const ticket = try self.shared.?.service.store.fence(self.runner.?.agent.current.?);
        const record = self.shared.?.service.store.find(ticket.conversation).?;
        _ = try self.shared.?.service.store.setDraft(ticket, record.draft_revision, text);
        self.final_draft = null;
    }
    fn disposable(raw: *anyopaque) bool {
        return @as(*Fixture, @ptrCast(@alignCast(raw))).released;
    }
    fn destroy(raw: *anyopaque) void {
        @as(*Fixture, @ptrCast(@alignCast(raw))).disposed = true;
    }
    fn attach(self: *Fixture, shared: *attached.Host, owner: @import("ai/tool_scope.zig").Owner, window: identity.WindowId) !*runtime.Runner {
        const runner = try shared.service.attach(owner, self.backend());
        self.runner = runner;
        self.shared = shared;
        try shared.register(.{ .agent = runner.agent.id, .window = window, .context = self, .pump = pump, .released = disposable, .destroy = destroy, .flush = flush });
        return runner;
    }
};
fn awaitStarted(fixture: *Fixture) !void {
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (fixture.calls.load(.acquire) == 0) {
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.WorkerTimeout;
        std.Thread.yield() catch {};
    }
}
fn awaitIdle(shared: *attached.Host, runner: *runtime.Runner) !void {
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (runner.thread != null or runner.agent.busy or runner.pending_commit or runner.pending_notify) {
        try shared.pump();
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.WorkerTimeout;
        std.Thread.yield() catch {};
    }
}
test "AiHost integration one process domain shares the service and group identity source" {
    const Domain = @import("ui/application_host.zig").Domain;
    const domain = try Domain.init(a, false);
    defer domain.deinit();
    try std.testing.expectEqual(try domain.aiService(), try domain.aiService());
    const Roster = @import("ui/group_model.zig").Roster;
    var first = Roster.init(a);
    defer first.deinit();
    var second = Roster.init(a);
    defer second.deinit();
    first.shared_identity = &domain.group_identity;
    second.shared_identity = &domain.group_identity;
    const id = (try first.createOrGet("same label", 0)).id;
    try std.testing.expect((try second.createOrGet("same label", 0)).id != id);
}
test "AiHost integration real workers share one writer and closing one window leaves another running" {
    var shared = attached.Host.init(a);
    var first = Fixture.init();
    defer first.deinit();
    var second = Fixture.init();
    defer second.deinit();
    defer shared.deinit() catch unreachable;
    const w1: identity.WindowId = @fromBackingInt(@intCast(1));
    const w2: identity.WindowId = @fromBackingInt(@intCast(2));
    const one = try first.attach(&shared, .{ .session = 1 }, w1);
    const two = try second.attach(&shared, .{ .session = 2 }, w2);
    const same = try shared.service.attach(.{ .session = 1 }, second.backend());
    try std.testing.expectEqual(one, same);
    try std.testing.expectEqual(@as(*anyopaque, &first), same.backend.context);
    try std.testing.expectError(error.AgentBridgeConflict, shared.register(.{ .agent = one.agent.id, .window = w2, .context = &second, .pump = Fixture.pump, .released = Fixture.disposable, .destroy = Fixture.destroy }));
    const t1 = try shared.service.store.create(one.agent.id);
    const t2 = try shared.service.store.create(two.agent.id);
    _ = try shared.service.submit(t1, identity.SubmissionId.generate(), .{ .content = "one" }, null);
    _ = try shared.service.submit(t2, identity.SubmissionId.generate(), .{ .content = "two" }, null);
    try awaitStarted(&first);
    try awaitStarted(&second);
    _ = try shared.closeWindow(w1);
    try awaitIdle(&shared, one);
    try shared.releaseWindow(w1);
    try std.testing.expect(first.disposed and !second.disposed and !two.worker.?.cancel.isCancelled() and two.agent.busy);
    second.release.store(true, .release);
    try awaitIdle(&shared, two);
    try std.testing.expectEqual(@as(usize, 1), second.completed);
}
test "AiHost integration controller bridge runs off worker and closes the real call result batch" {
    var shared = attached.Host.init(a);
    var fixture = Fixture.init();
    defer fixture.deinit();
    defer shared.deinit() catch unreachable;
    fixture.query = true;
    fixture.release.store(true, .release);
    const runner = try fixture.attach(&shared, .{ .session = 4 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "query host" }, null);
    try awaitIdle(&shared, runner);
    try std.testing.expectEqual(@as(usize, 1), fixture.controller_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
    const history = shared.service.store.find(ticket.conversation).?.history;
    try std.testing.expectEqualStrings("owned-query", history.messages[1].tool_calls[0].id);
    try std.testing.expectEqualStrings("owned-query", history.messages[2].tool_call_id.?);
    try std.testing.expectEqualStrings("completed", history.messages[3].content);
}
test "AiHost integration window close keeps binding until all its hidden owners release resources" {
    var shared = attached.Host.init(a);
    var first = Fixture.init();
    defer first.deinit();
    var second = Fixture.init();
    defer second.deinit();
    defer shared.deinit() catch unreachable;
    const window: identity.WindowId = @fromBackingInt(@intCast(7));
    const one = try first.attach(&shared, .{ .session = 1 }, window);
    const two = try second.attach(&shared, .{ .group = 1 }, window);
    second.query = true;
    second.released = false;
    const t1 = try shared.service.store.create(one.agent.id);
    const t2 = try shared.service.store.create(two.agent.id);
    _ = try shared.service.submit(t1, identity.SubmissionId.generate(), .{ .content = "visible" }, null);
    _ = try shared.service.submit(t2, identity.SubmissionId.generate(), .{ .content = "hidden" }, null);
    try awaitStarted(&first);
    try awaitStarted(&second);
    try std.testing.expect(!try shared.closeWindow(window));
    try awaitIdle(&shared, one);
    try awaitIdle(&shared, two);
    try std.testing.expect(shared.service.store.find(t2.conversation).?.binding != null and !shared.windowReady(window));
    second.released = true;
    try std.testing.expect(try shared.closeWindow(window));
    try shared.releaseWindow(window);
    try std.testing.expect(first.disposed and second.disposed);
}

test "AiHost integration window close waits for presentation flush after binding release" {
    var shared = attached.Host.init(a);
    var fixture = Fixture.init();
    defer fixture.deinit();
    defer shared.deinit() catch unreachable;
    const window: identity.WindowId = @fromBackingInt(7);
    _ = try fixture.attach(&shared, .{ .session = 1 }, window);
    fixture.flush_failure = error.ResourceCleanupPending;
    try std.testing.expect(!try shared.closeWindow(window));
    try std.testing.expect(!shared.windowReady(window));
    try std.testing.expectError(error.ResourceCleanupPending, shared.releaseWindow(window));
    try std.testing.expect(!fixture.disposed);
    fixture.flush_failure = null;
    try shared.releaseWindow(window);
    try std.testing.expect(fixture.disposed);
}

test "AiHost integration shutdown drains presentation writes without any bridge" {
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const conversation = identity.ConversationId.generate();
    const record = try shared.service.store.migrate(conversation, .{ .session = 1 }, 1, false, &.{}, null, 0);
    try std.testing.expectEqual(.queued, try shared.service.store.queuePresentation(record, .{ .content = 1 }, &.{}, .{ .user = true, .text = @constCast("saved on shutdown") }, &.{}));
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (!try shared.shutdown()) {
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.PresentationTimeout;
        std.Thread.yield() catch {};
    }
    try std.testing.expect(std.mem.indexOf(u8, record.presentation.?, "saved on shutdown") != null);
}

test "AiHost integration background presentation failure is preserved for its caller" {
    const Persist = struct {
        fn write(_: *anyopaque, event: @import("ai/session_lifecycle.zig").Event) !void {
            if (event.kind == .presentation) return error.NoSpaceLeft;
        }
    };
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    var ignored: u8 = 0;
    shared.service.store.persist = .{ .context = &ignored, .write = Persist.write };
    const record = try shared.service.store.migrate(identity.ConversationId.generate(), .{ .session = 1 }, 1, false, &.{}, null, 0);
    const version = @import("ai/conversation_presentation.zig").Version{ .content = 1 };
    try std.testing.expectEqual(.queued, try shared.service.store.queuePresentation(record, version, &.{}, null, &.{}));
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (!record.pending_presentation.?.done.load(.acquire)) {
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.PresentationTimeout;
        std.Thread.yield() catch {};
    }
    try shared.pump();
    try std.testing.expectError(error.NoSpaceLeft, shared.service.store.queuePresentation(record, version, &.{}, null, &.{}));
    try std.testing.expect(record.pending_presentation == null and record.presentation == null);
}

test "AiHost integration migration preserves identity history draft and invalidates old binding tickets" {
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    var old = legacy.Store.init(a);
    defer old.deinit();
    const state = try old.create(.{ .group = 42 });
    state.initial_owner = .{ .session = 7 };
    const id = state.conversation_id;
    state.wire_history = try @import("ai/wire_history.zig").History.copy(a, &.{ .{ .content = "old input" }, .{ .role = .assistant, .content = "actual answer" } }, "");
    state.draft = try a.dupe(u8, "keep this draft");
    state.phase = .done;
    state.current_turn.id = 19;
    const released: @import("ai/session_lifecycle.zig").Released = .{ .worker_joined = true, .dispatch_closed = true, .local_released = true, .transcript_saved = true };
    try shared.migrate(state, released);
    try shared.migrate(state, released);
    const record = shared.service.store.find(id).?;
    try std.testing.expectEqual(@as(usize, 1), shared.service.store.records.items.len);
    try std.testing.expect(record.id.eql(id) and state.binding_revision == record.revision and record.revision > 1);
    try std.testing.expectEqualStrings("actual answer", record.history.messages[1].content);
    try std.testing.expectEqualStrings("keep this draft", record.draft.?);
    try std.testing.expect(record.initial_origin.?.eql(.{ .session = 7 }) and record.binding.?.owner.eql(.{ .group = 42 }));
    state.phase = .running;
    try std.testing.expectError(error.LegacyWorkerStillRunning, shared.migrate(state, released));
    state.phase = .done;
    const operation = identity.HostOperationId.generate();
    const ticket = try shared.service.store.fence(id);
    _ = try shared.service.store.beginEnd(ticket, operation);
    try shared.service.store.commitEnd(ticket, operation, .{ .worker_joined = true, .dispatch_closed = true, .local_released = true, .transcript_saved = true });
}
test "AiHost integration ended legacy selection cannot reanimate a binding" {
    var store = legacy.Store.init(a);
    defer store.deinit();
    const state = try store.create(.{ .session = 3 });
    state.ended = true;
    state.selected = false;
    try std.testing.expect(!store.select(state.id));
    try std.testing.expect(state.ended and !state.selected);
}

test "AiHost integration pending completion cannot be overwritten by a new input or End" {
    var shared = attached.Host.init(a);
    var fixture = Fixture.init();
    defer fixture.deinit();
    defer shared.deinit() catch unreachable;
    fixture.fail_projection_once = true;
    fixture.release.store(true, .release);
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "one" }, null);
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (runner.state.load(.acquire) == .running) {
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.WorkerTimeout;
        std.Thread.yield() catch {};
    }
    try std.testing.expectError(error.ProjectionBusy, shared.pump());
    try std.testing.expect(runner.pending_notify);
    const turn = runner.context.?.turn;
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "must wait" }, null);
    try std.testing.expect(runner.context.?.turn == turn and runner.thread == null);
    try shared.service.endConversation(ticket, identity.HostOperationId.generate());
    try std.testing.expect(shared.service.store.find(ticket.conversation).?.binding != null);
    try shared.pump();
    try std.testing.expect(!runner.pending_notify and runner.agent.current == null and fixture.completed == 1);
}

test "AiHost integration one failed End persistence still cancels every owner in its window" {
    const Failing = struct {
        id: identity.ConversationId,
        fn write(raw: *anyopaque, event: @import("ai/session_lifecycle.zig").Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event.kind == .end_requested and event.conversation.eql(self.id)) return error.StorageUnavailable;
        }
    };
    var shared = attached.Host.init(a);
    var first = Fixture.init();
    defer first.deinit();
    var second = Fixture.init();
    defer second.deinit();
    defer shared.deinit() catch unreachable;
    const window: identity.WindowId = @fromBackingInt(@intCast(1));
    const one = try first.attach(&shared, .{ .session = 1 }, window);
    const two = try second.attach(&shared, .{ .session = 2 }, window);
    const ticket = try shared.service.store.create(one.agent.id);
    const other = try shared.service.store.create(two.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "one" }, null);
    _ = try shared.service.submit(other, identity.SubmissionId.generate(), .{ .content = "two" }, null);
    try awaitStarted(&first);
    try awaitStarted(&second);
    var failing: Failing = .{ .id = ticket.conversation };
    shared.service.store.persist = .{ .context = &failing, .write = Failing.write };
    try std.testing.expectError(error.StorageUnavailable, shared.closeWindow(window));
    try std.testing.expect((one.worker == null or one.worker.?.cancel.isCancelled()) and (two.worker == null or two.worker.?.cancel.isCancelled()));
    shared.service.store.persist = null;
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (!(try shared.closeWindow(window))) {
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.WorkerTimeout;
        std.Thread.yield() catch {};
    }
    try std.testing.expect(one.agent.current == null and two.agent.current == null);
}

test "AiHost integration durable orphan recovery retains canonical history and archives old input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    var first = attached.Host.init(a);
    try first.ensurePersistence(path);
    const agent = try first.service.store.attach(.{ .session = 7 });
    const ticket = try first.service.store.create(agent.id);
    try first.service.store.checkpoint(ticket, 9, &.{ .{ .content = "saved input" }, .{ .role = .assistant, .content = "saved answer" } }, true);
    _ = try first.service.store.setDraft(ticket, 1, "unsent draft");
    const receipt = try first.service.store.find(ticket.conversation).?.inbox.admit(ticket, identity.SubmissionId.generate(), .{ .content = "never auto-run" }, .queue);
    const frozen = try tmp.dir.readFileAlloc(std.testing.io, "ai-sessions.jsonl", a, .limited(1024 * 1024));
    defer a.free(frozen);
    try first.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ai-sessions.jsonl", .data = frozen });
    var recovered = attached.Host.init(a);
    defer recovered.deinit() catch unreachable;
    try recovered.ensurePersistence(path);
    const record = recovered.service.store.find(ticket.conversation).?;
    try std.testing.expect(record.binding == null and record.closed_revision != null and !record.needs_recovery);
    try std.testing.expectEqualStrings("saved answer", record.history.messages[1].content);
    try std.testing.expectEqualStrings("unsent draft", record.draft.?);
    try std.testing.expect(record.inbox.receipt(receipt.id).?.archived and recovered.service.runners.items.len == 0);
    const presentation = recovered.presentations.findConversation(ticket.conversation).?;
    try std.testing.expect(presentation.historical_environment and presentation.ended and !presentation.selected);
}

test "AiHost integration answer recovery preserves Task and never repeats the real controller tool" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.query = true;
    fixture.fail_answer_once = true;
    fixture.release.store(true, .release);
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "query once" }, null);
    try awaitIdle(&shared, runner);
    try std.testing.expectEqual(error.ProviderFailure, runner.failure.?);
    const original = runner.context.?;
    try std.testing.expectEqual(@as(usize, 1), fixture.controller_calls);
    fixture.expect_answer_only = true;
    try shared.service.resumeAnswer(ticket);
    try awaitIdle(&shared, runner);
    try std.testing.expect(runner.failure == null);
    try std.testing.expect(runner.context.?.task.eql(original.task));
    try std.testing.expectEqual(original.turn, runner.context.?.turn);
    try std.testing.expectEqual(@as(usize, 1), fixture.controller_calls);
    try std.testing.expectEqualStrings("completed", shared.service.store.find(ticket.conversation).?.history.messages[3].content);
}

test "AiHost integration final draft is flushed before an idle window can unbind" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const window: identity.WindowId = @fromBackingInt(@intCast(1));
    const runner = try fixture.attach(&shared, .{ .session = 1 }, window);
    const ticket = try shared.service.store.create(runner.agent.id);
    fixture.final_draft = "typed just before close";
    try std.testing.expect(try shared.closeWindow(window));
    const record = shared.service.store.find(ticket.conversation).?;
    try std.testing.expect(record.binding == null and record.closed_revision != null);
    try std.testing.expectEqualStrings("typed just before close", record.draft.?);
    try shared.service.store.remove(ticket.conversation);
    try shared.pump();
    try std.testing.expect(runner.record == null and runner.context == null and runner.worker == null);
}

test "AiHost integration pinned earlier fork excludes later history and queued authority" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    const first = [_]provider.Message{ .{ .content = "first" }, .{ .role = .assistant, .content = "first result" } };
    try shared.service.store.checkpoint(ticket, 1, &first, true);
    const record = shared.service.store.find(ticket.conversation).?;
    const pinned_revision = record.content_revision;
    try shared.service.store.checkpoint(ticket, 2, &.{ first[0], first[1], .{ .content = "later" }, .{ .role = .assistant, .content = "later result" } }, true);
    _ = try record.inbox.admit(ticket, identity.SubmissionId.generate(), .{ .content = "unexecuted" }, .queue);
    try shared.service.endConversation(ticket, identity.HostOperationId.generate());
    try std.testing.expectError(error.CheckpointChanged, shared.service.store.forkCheckpointAndUse(record.id, pinned_revision, 1, &first, runner.agent.id));
    const forked = try shared.service.store.forkCheckpointAndUse(record.id, record.content_revision, 1, &first, runner.agent.id);
    const copy = shared.service.store.find(forked.conversation).?;
    try std.testing.expect(!copy.id.eql(record.id) and record.binding == null);
    try std.testing.expectEqual(@as(usize, 2), copy.history.messages.len);
    try std.testing.expectEqual(@as(usize, 0), copy.inbox.entries.items.len);
    try std.testing.expectEqual(@as(u64, 1), copy.fork_turn.?);
}

test "AiHost integration accepted input survives controller capture failure and can still End" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.fail_capture = true;
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    const id = identity.SubmissionId.generate();
    const receipt = try shared.service.submit(ticket, id, .{ .content = "must retain this accepted input" }, null);
    try std.testing.expect(receipt.id.eql(id) and receipt.pause == .failure);
    try std.testing.expect(runner.pending_notify and runner.thread == null and runner.saved);
    try shared.pump();
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls.load(.acquire));
    try std.testing.expectEqualStrings("must retain this accepted input", shared.service.store.find(ticket.conversation).?.inbox.entries.items[0].payload.messages[0].content);
    try shared.service.endConversation(ticket, identity.HostOperationId.generate());
    try std.testing.expect(shared.service.store.find(ticket.conversation).?.binding == null);
}

test "AiHost integration journal limit backs off completion retries and retains the same turn" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.release.store(true, .release);
    fixture.projection_failure = error.JournalLimit;
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(1));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "保存失败也不能重发模型请求" }, null);
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (runner.state.load(.acquire) == .running) {
        if (start.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toMilliseconds() > 3000) return error.WorkerTimeout;
        std.Thread.yield() catch {};
    }
    try std.testing.expectError(error.JournalLimit, shared.pump());
    const turn = runner.context.?.turn;
    try std.testing.expect(runner.pending_notify and runner.saved and !runner.agent.busy and runner.persistenceRetryDelayNs() > 0);
    for (0..1000) |_| try shared.pump();
    try std.testing.expectEqual(@as(usize, 1), fixture.completion_attempts);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.acquire));
    try std.testing.expectEqual(turn, runner.context.?.turn);
    try std.testing.expectEqualStrings("completed", shared.service.store.find(ticket.conversation).?.history.messages[1].content);
    fixture.projection_failure = null;
    runner.persistence_retry_at_ns = 0;
    try shared.pump();
    try std.testing.expect(!runner.pending_notify);
    try std.testing.expectEqual(@as(usize, 1), fixture.completed);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.acquire));
}

test "conversation presentation persists across restart fork source deletion and rebind without starting tools" {
    const presentation = @import("ai/conversation_presentation.zig");
    const Turn = @import("ai/conversation_turn.zig").Turn;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    var turn: Turn = .{ .id = 9, .sent_at_ms = 100, .ended_at_ms = 200, .elapsed_ms = 100, .input_tokens = 40, .output_tokens = 20 };
    defer turn.deinit(a);
    try turn.applyEvent(a, .{ .call_id = "query", .name = "host.read_terminal", .detail = "已读取", .phase = .succeeded, .at_ms = 150 });
    const bytes = try presentation.capture(a, &.{}, .{ .user = true, .text = @constCast("持久问话 ✅"), .turn = turn }, &.{.{ .text = "持久答复" }});
    defer a.free(bytes);
    var first = attached.Host.init(a);
    try first.ensurePersistence(path);
    const agent = try first.service.store.attach(.{ .session = 7 });
    const ticket = try first.service.store.create(agent.id);
    try first.service.store.checkpoint(ticket, 9, &.{ .{ .content = "持久问话 ✅" }, .{ .role = .assistant, .content = "持久答复" } }, true);
    try first.service.store.savePresentation(ticket.conversation, bytes);
    var pin = try first.service.store.pinFork(ticket.conversation);
    defer pin.deinit();
    const copy = try first.service.store.publishFork(&pin, null);
    try first.deinit();
    var recovered = attached.Host.init(a);
    defer recovered.deinit() catch unreachable;
    try recovered.ensurePersistence(path);
    const source = recovered.service.store.find(ticket.conversation).?;
    try std.testing.expectEqualStrings(bytes, source.presentation.?);
    try recovered.service.store.remove(source.id);
    const target = try recovered.service.store.attach(.{ .session = 8 });
    const record = recovered.service.store.find(copy).?;
    _ = try recovered.service.store.resumeConversation(copy, target.id, record.revision);
    const state = recovered.presentations.findConversation(copy).?;
    try std.testing.expectEqual(@as(usize, 2), state.history.items.len);
    try std.testing.expectEqualStrings("持久问话 ✅", state.history.items[0].text);
    try std.testing.expectEqual(@as(u64, 100), state.history.items[0].turn.?.elapsed_ms);
    try std.testing.expectEqual(@as(?u64, 40), state.history.items[0].turn.?.input_tokens);
    try std.testing.expectEqualStrings("已读取", state.history.items[0].turn.?.steps.items[0].detail);
    try std.testing.expectEqual(@as(usize, 0), recovered.service.runners.items.len);
}

test "durable context usage restores real journal baseline and persists model invalidation with unchanged display" {
    const usage = @import("ai/context_usage.zig");
    const Cache = @import("ai/composer_usage_cache.zig").Cache;
    const Config = @import("ai/provider_config.zig").ProviderConfig;
    const presentation = @import("ai/conversation_presentation.zig");
    const config: Config = .{ .kind = .openai_compat, .endpoint = "http://127.0.0.1:9", .model = "fixture", .auth = .none };
    const request: provider.ChatRequest = .{ .model = "fixture", .system = "system", .messages = &.{.{ .content = "question" }} };
    const baseline: usage.Baseline = .{ .sample = try usage.Sample.capture(request, 24000), .model_key = usage.modelKey(config) };
    const bytes = try presentation.capture(a, &.{.{ .user = true, .text = @constCast("question") }}, null, &.{});
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    var conversation: identity.ConversationId = undefined;
    {
        var first = attached.Host.init(a);
        defer first.deinit() catch unreachable;
        try first.ensurePersistence(path);
        const agent = try first.service.store.attach(.{ .session = 7 });
        const ticket = try first.service.store.create(agent.id);
        conversation = ticket.conversation;
        try first.service.store.checkpoint(ticket, 1, &.{ request.messages[0], .{ .role = .assistant, .content = "answer" } }, true);
        try first.service.store.savePresentation(ticket.conversation, bytes);
        // The display bytes already exist: a newly measured baseline must still save.
        try first.service.store.savePresentationWithUsage(conversation, bytes, baseline);
    }
    {
        var recovered = attached.Host.init(a);
        defer recovered.deinit() catch unreachable;
        try recovered.ensurePersistence(path);
        const record = recovered.service.store.find(conversation).?;
        const state = recovered.presentations.findConversation(conversation).?;
        try std.testing.expectEqual(@as(usize, 24000), record.history.usage.?.sample.input_tokens);
        try std.testing.expectEqual(@as(usize, 24000), state.wire_history.usage.?.sample.input_tokens);
        var cache: Cache = .{};
        const summary = cache.readWithFixed(&state.wire_history, config, baseline.sample.fixed);
        try std.testing.expectEqual(@as(?usize, 24000), summary.measured_tokens);
        try std.testing.expect(summary.tokens > 24000);
        var changed = config;
        changed.model = "other-model";
        try std.testing.expect(cache.readWithFixed(&state.wire_history, changed, baseline.sample.fixed).measured_tokens == null);
        try recovered.service.store.savePresentationWithUsage(conversation, record.presentation.?, state.wire_history.usage);
        try std.testing.expect(record.history.usage == null);
        try std.testing.expectEqual(@as(usize, 0), recovered.service.runners.items.len);
    }
    {
        var again = attached.Host.init(a);
        defer again.deinit() catch unreachable;
        try again.ensurePersistence(path);
        const state = again.presentations.findConversation(conversation).?;
        try std.testing.expect(state.wire_history.usage == null);
        var cache: Cache = .{};
        try std.testing.expect(cache.readWithFixed(&state.wire_history, config, baseline.sample.fixed).measured_tokens == null);
    }
}

test "durable context usage rejects stale full history metadata during journal replay" {
    const usage = @import("ai/context_usage.zig");
    const config: @import("ai/provider_config.zig").ProviderConfig = .{ .kind = .openai_compat, .endpoint = "http://127.0.0.1:9", .model = "fixture", .auth = .none };
    const request: provider.ChatRequest = .{ .model = "fixture", .system = "system", .messages = &.{.{ .content = "question" }} };
    const original = [_]provider.Message{ request.messages[0], .{ .role = .assistant, .content = "answer" } };
    const baseline: usage.Baseline = .{ .sample = try usage.Sample.capture(request, 24000), .model_key = usage.modelKey(config) };
    const stored = usage.Stored.capture(&original, baseline).?;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    var conversation: identity.ConversationId = undefined;
    {
        var first = attached.Host.init(a);
        defer first.deinit() catch unreachable;
        try first.ensurePersistence(path);
        const agent = try first.service.store.attach(.{ .session = 7 });
        const ticket = try first.service.store.create(agent.id);
        conversation = ticket.conversation;
        // Only the unmeasured answer changed, so a prefix-only check would pass.
        try first.service.store.checkpoint(ticket, 1, &.{ request.messages[0], .{ .role = .assistant, .content = "edited" } }, true);
        const persist = first.service.store.persist.?;
        try persist.write(persist.context, .{ .kind = .presentation, .conversation = conversation, .revision = ticket.binding, .presentation = "{\"schema\":1,\"messages\":[]}", .context_usage = stored });
    }
    var recovered = attached.Host.init(a);
    defer recovered.deinit() catch unreachable;
    try recovered.ensurePersistence(path);
    const state = recovered.presentations.findConversation(conversation).?;
    try std.testing.expect(state.wire_history.usage == null);
    try std.testing.expectEqualStrings("edited", state.wire_history.messages[1].content);
    try std.testing.expectEqual(@as(usize, 0), recovered.service.runners.items.len);
}

test "v0.4 Worker releases on End and only explicit input rebuilds the stable slot" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.release.store(true, .release);
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    try std.testing.expect(runner.worker == null and runner.worker_generation == 0);
    const ticket = try shared.service.store.create(runner.agent.id);
    try shared.pump();
    try std.testing.expect(runner.worker == null and fixture.calls.load(.acquire) == 0);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "saved task" }, null);
    try awaitIdle(&shared, runner);
    const generation = runner.worker_generation;
    try std.testing.expect(runner.worker != null and generation == 1);
    const operation = identity.HostOperationId.generate();
    try shared.service.endConversation(ticket, operation);
    try std.testing.expect(runner.worker == null and runner.context == null and runner.record == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.worker_releases);
    const record = shared.service.store.find(ticket.conversation).?;
    try std.testing.expectEqualStrings("completed", record.history.messages[1].content);
    const restored = try shared.service.resumeConversation(record.id, runner.agent.id, record.revision);
    try shared.pump();
    try std.testing.expect(runner.worker == null and fixture.calls.load(.acquire) == 1);
    _ = try shared.service.submit(restored, identity.SubmissionId.generate(), .{ .content = "new task" }, null);
    try awaitIdle(&shared, runner);
    try std.testing.expect(runner.worker != null and runner.worker_generation == generation + 1);
    // A completed old End is idempotent, and cannot cancel the new generation.
    try shared.service.endConversation(ticket, operation);
    try std.testing.expect(!runner.worker.?.cancel.isCancelled() and runner.agent.current.?.eql(restored.conversation));
    try std.testing.expectError(error.BindingChanged, shared.service.stop(ticket));
    try std.testing.expectError(error.BindingChanged, shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "late input" }, null));
    try std.testing.expectEqual(@as(usize, 2), fixture.calls.load(.acquire));
}

test "v0.4 Worker stays released when durable unbind fails and retries the original fence" {
    const Failing = struct {
        fn write(_: *anyopaque, event: @import("ai/session_lifecycle.zig").Event) !void {
            if (event.kind == .unbind) return error.StorageUnavailable;
        }
    };
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.release.store(true, .release);
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "persist before unbind" }, null);
    try awaitIdle(&shared, runner);
    const operation = identity.HostOperationId.generate();
    var sentinel: u8 = 0;
    shared.service.store.persist = .{ .context = &sentinel, .write = Failing.write };
    try std.testing.expectError(error.StorageUnavailable, shared.service.endConversation(ticket, operation));
    const record = shared.service.store.find(ticket.conversation).?;
    try std.testing.expect(record.binding != null and record.ending != null and runner.worker == null);
    try std.testing.expect(runner.context.?.approvals == null and runner.context.?.questions == null);
    try std.testing.expectError(error.ConversationEnding, shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "cannot restart" }, null));
    try std.testing.expectError(error.StorageUnavailable, shared.pump());
    try std.testing.expectEqual(@as(usize, 1), fixture.worker_releases);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.late_release_checks);
    shared.service.store.persist = null;
    try shared.service.endConversation(ticket, operation);
    try std.testing.expect(record.binding == null and runner.worker == null and runner.context == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.worker_releases);
}

test "v0.4 Worker waits for backend save and real release without discarding recovery state" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.query = true;
    fixture.release.store(true, .release);
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    const runner = try fixture.attach(&shared, .{ .session = 1 }, @fromBackingInt(@intCast(1)));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "tool evidence" }, null);
    try awaitIdle(&shared, runner);
    fixture.released = false;
    const operation = identity.HostOperationId.generate();
    try shared.service.endConversation(ticket, operation);
    try std.testing.expect(runner.worker != null and runner.agent.current != null and fixture.worker_releases == 0);
    fixture.released = true;
    fixture.pending_worker_release = true;
    try shared.pump();
    try std.testing.expect(runner.worker != null and runner.record.?.binding != null);
    fixture.pending_worker_release = false;
    fixture.fail_worker_release = true;
    try std.testing.expectError(error.BackendSaveFailed, shared.pump());
    try std.testing.expect(runner.worker != null and runner.worker.?.manager.tool_run != null and runner.record.?.binding != null);
    fixture.fail_worker_release = false;
    try shared.pump();
    try std.testing.expect(runner.worker == null and runner.agent.current == null and fixture.table == null and fixture.definitions.len == 0);
    try std.testing.expectEqual(@as(usize, 1), fixture.worker_releases);
    try std.testing.expectEqual(@as(usize, 1), fixture.controller_calls);
    try shared.pump();
    try std.testing.expectEqual(@as(usize, 1), fixture.controller_calls);
}

test "AI reasoning controller edits apply to the next provider round of a running group conversation" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    var shared = attached.Host.init(a);
    defer shared.deinit() catch unreachable;
    fixture.query = true;
    fixture.reasoning_test = true;
    fixture.reasoning.set(.low, true);
    const runner = try fixture.attach(&shared, .{ .group = 7 }, @fromBackingInt(1));
    const ticket = try shared.service.store.create(runner.agent.id);
    _ = try shared.service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "check group" }, .steer);
    fixture.release.store(true, .release);
    try awaitIdle(&shared, fixture.runner.?);
    try std.testing.expect(fixture.runner.?.failure == null);
    try std.testing.expectEqual(@as(usize, 3), fixture.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), fixture.controller_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.capture_count);
}

test "AI local file reference durable journal reopens a fork with its original bytes and authorized lineage" {
    const refs = @import("host/local_file_reference.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var key: refs.Key = undefined;
    var original: identity.ConversationId = undefined;
    var fork: identity.ConversationId = undefined;
    var token: []const u8 = undefined;
    var body: []const u8 = undefined;
    var spans: [1]refs.Span = undefined;
    const arguments = "{\"path\":\"relative.txt\"}";
    {
        var first = attached.Host.init(a);
        defer first.deinit() catch unreachable;
        try first.ensurePersistence(path);
        key = first.local_file_reference_key orelse return error.ReferenceKeyUnavailable;
        const agent = try first.service.store.attach(.{ .session = 7 });
        const ticket = try first.service.store.create(agent.id);
        original = ticket.conversation;
        token = try refs.seal(temp, key, .{
            .conversation = original,
            .absolute = "/sample/relative.txt",
            .requested = "relative.txt",
            .identity = .{ .device = 1, .inode = 2 },
        });
        body = try std.fmt.allocPrint(temp, "receipt {s}", .{token});
        spans = .{.{ .start = "receipt ".len, .len = @intCast(token.len) }};
        try first.service.store.checkpoint(ticket, 1, &.{
            .{ .content = "legacy prompt" },
            .{ .role = .assistant, .content = "", .tool_calls = &.{.{ .id = "call", .name = "host__local_uread_utext", .arguments = arguments }} },
            .{ .role = .tool, .content = body, .tool_call_id = "call", .file_reference_spans = &spans },
        }, true);
        fork = try first.service.store.fork(original, first.service.store.find(original).?.content_revision);
    }
    var reopened = attached.Host.init(a);
    defer reopened.deinit() catch unreachable;
    try reopened.ensurePersistence(path);
    try std.testing.expectEqualSlices(u8, &key, &reopened.local_file_reference_key.?);
    const stored = reopened.service.store.find(fork).?.history.messages;
    try std.testing.expectEqualStrings("legacy prompt", stored[0].content);
    try std.testing.expectEqual(@as(usize, 0), stored[0].file_reference_spans.len);
    try std.testing.expectEqualStrings(arguments, stored[1].tool_calls[0].arguments);
    try std.testing.expectEqualStrings(body, stored[2].content);
    try std.testing.expectEqualSlices(refs.Span, &spans, stored[2].file_reference_spans);
    const projection = reopened.referenceProjection(fork).?;
    try std.testing.expect(projection.contains(original));
    const projected = try projection.project(temp, stored[2].content, stored[2].file_reference_spans);
    try std.testing.expectEqualStrings("receipt ", projected[0..spans[0].start]);
    const locator = try refs.open(temp, key, fork, projected[spans[0].start..]);
    try std.testing.expectEqualStrings("relative.txt", locator.requested);
    try std.testing.expectError(error.InvalidFileReference, refs.open(temp, key, fork, token));
}

test "conversation model and share follow the durable conversation lifecycle" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(io, &path)];
    const inherited = identity.ConversationId.generate();
    const removed = identity.ConversationId.generate();
    const old_model: @import("ai/provider_config.zig").ConversationModel.Choice = .{ .key = .{ .provider_id = "local", .model_id = "removed" }, .configured = true };
    const share = @import("ai/conversation_share.zig");
    {
        var app = attached.Host.init(a);
        defer app.deinit() catch unreachable;
        try app.ensurePersistence(root);
        _ = try app.service.store.migrate(inherited, .{ .session = 1 }, 1, false, &.{}, null, 0);
        _ = try app.service.store.migrate(removed, .{ .session = 2 }, 1, false, &.{}, "保留草稿", 0);
        try app.service.store.saveConversationModel(inherited, .{ .used_default = old_model });
        try app.service.store.saveConversationModel(removed, .{ .explicit = old_model });
        try app.service.store.saveConversationModel(removed, .selection_required);
        for ([_]identity.ConversationId{ inherited, removed }) |id| {
            const url = try share.save(a, io, root, id, &.{.{ .user = true, .text = @constCast("会话历史") }}, null, &.{}, null);
            defer a.free(url);
            try std.testing.expect(std.mem.startsWith(u8, url, "file://"));
        }
    }
    var app = attached.Host.init(a);
    defer app.deinit() catch unreachable;
    try app.ensurePersistence(root);
    const restored = app.presentations.findConversation(inherited).?;
    try std.testing.expect(restored.controls.used_default.?.eql(old_model.key));
    try std.testing.expect(restored.controls.modelWasRemoved(.{}));
    const blocked = app.presentations.findConversation(removed).?;
    try std.testing.expectError(error.ModelSelectionRequired, blocked.controls.resolveModel(.{}));
    try std.testing.expectEqualStrings("保留草稿", blocked.draft.?);

    var shares = try tmp.dir.openDir(io, "ai-shares", .{});
    defer shares.close(io);
    const hex = std.fmt.bytesToHex(removed.bytes, .lower);
    const filename = hex ++ ".md";
    try shares.deleteFile(io, filename);
    try shares.createDir(io, filename, .default_dir);
    try std.testing.expectError(error.IsDir, app.service.store.remove(removed));
    try std.testing.expect(app.service.store.find(removed) != null);
    try shares.deleteDir(io, filename);
    const url = try share.save(a, io, root, removed, &.{.{ .user = true, .text = @constCast("会话历史") }}, null, &.{}, null);
    defer a.free(url);
    try app.service.store.remove(removed);
    try std.testing.expect(app.service.store.find(removed) == null);
    try std.testing.expectError(error.FileNotFound, shares.statFile(io, filename, .{}));
    const other_hex = std.fmt.bytesToHex(inherited.bytes, .lower);
    _ = try shares.statFile(io, other_hex ++ ".md", .{});
}

test "indexed AI persistence accepts new conversations independently of invalid legacy data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(path);
    const index = @import("ai/history_index.zig");
    const old_bytes = "{\"schema\":255}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = index.Source.legacy.path(), .data = old_bytes });

    var live = attached.Host.init(a);
    defer live.deinit() catch unreachable;
    try live.ensureIndexedPersistence(path);
    const agent = try live.service.store.attach(.{ .session = 7 });
    const ticket = try live.service.store.create(agent.id);
    try live.service.store.checkpoint(ticket, 1, &.{.{ .content = "new chat" }}, true);

    var catalog = index.Catalog.init(a);
    defer catalog.deinit();
    const cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.InvalidSessionJournal, catalog.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel));
    try std.testing.expectEqualStrings("new chat", live.service.store.find(ticket.conversation).?.history.messages[0].content);
    const legacy_bytes = try tmp.dir.readFileAlloc(std.testing.io, index.Source.legacy.path(), a, .limited(1024));
    defer a.free(legacy_bytes);
    try std.testing.expectEqualStrings(old_bytes, legacy_bytes);
    const active_bytes = try tmp.dir.readFileAlloc(std.testing.io, index.Source.active.path(), a, .limited(16 * 1024));
    defer a.free(active_bytes);
    try std.testing.expect(std.mem.indexOf(u8, active_bytes, "new chat") != null);
}

test "standalone stored conversation pin survives journal replay and incremental history indexing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index = @import("ai/history_index.zig");
    const Journal = @import("ai/session_journal.zig").Journal;
    const LifecycleStore = @import("ai/session_lifecycle.zig").Store;
    const path = index.Source.active.path();
    const cancel = std.atomic.Value(bool).init(false);
    var primary = LifecycleStore.init(a);
    defer primary.deinit();
    var journal = try Journal.openStreaming(a, std.testing.io, tmp.dir, path);
    defer journal.deinit();
    try journal.bindActive(&primary);
    const agent = try primary.attach(.{ .session = 17 });
    const ticket = try primary.create(agent.id);
    try primary.checkpoint(ticket, 1, &.{.{ .content = "history stays intact" }}, true);
    const revision = primary.find(ticket.conversation).?.revision;
    try primary.setHistoryPinned(ticket.conversation, true);
    try primary.setHistoryPinned(ticket.conversation, true);
    try std.testing.expectEqual(revision, primary.find(ticket.conversation).?.revision);
    try std.testing.expect((try primary.fence(ticket.conversation)).eql(ticket));
    {
        var catalog = index.Catalog.init(a);
        defer catalog.deinit();
        try catalog.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);
        try std.testing.expect(catalog.find(ticket.conversation).?.history_pinned);
        const spans = try catalog.family(ticket.conversation, a);
        defer a.free(spans);
        var replayed = LifecycleStore.init(a);
        defer replayed.deinit();
        _ = try Journal.replayIndexed(a, std.testing.io, tmp.dir, catalog.bounds, spans, &cancel, &replayed);
        const stored = replayed.find(ticket.conversation).?;
        try std.testing.expect(stored.history_pinned and stored.needs_recovery);
        try std.testing.expectEqualStrings("history stays intact", stored.history.messages[0].content);
    }
    try primary.setHistoryPinned(ticket.conversation, false);
    var refreshed = index.Catalog.init(a);
    defer refreshed.deinit();
    try refreshed.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);
    try std.testing.expect(!refreshed.find(ticket.conversation).?.history_pinned);
}

test "history index rebuilds automatically when source inode changes or index is corrupt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index = @import("ai/history_index.zig");
    const Journal = @import("ai/session_journal.zig").Journal;
    const LifecycleStore = @import("ai/session_lifecycle.zig").Store;
    const path = index.Source.active.path();
    const index_path = "ai-sessions-active-index-v3.jsonl";
    const cancel = std.atomic.Value(bool).init(false);

    var old_conv: @import("host/identity.zig").ConversationId = undefined;
    {
        var primary = LifecycleStore.init(a);
        defer primary.deinit();
        var journal = try Journal.openStreaming(a, std.testing.io, tmp.dir, path);
        defer journal.deinit();
        try journal.bindActive(&primary);
        const agent = try primary.attach(.{ .session = 1 });
        const ticket = try primary.create(agent.id);
        old_conv = ticket.conversation;
        try primary.checkpoint(ticket, 1, &.{.{ .content = "old replaced conversation with extra padding text so the replacement file is smaller" }}, true);
    }
    {
        var catalog = index.Catalog.init(a);
        defer catalog.deinit();
        try catalog.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);
        try std.testing.expect(catalog.find(old_conv) != null);
    }

    var new_conv: @import("host/identity.zig").ConversationId = undefined;
    {
        var replacement = LifecycleStore.init(a);
        defer replacement.deinit();
        const staging = "ai-sessions-active.jsonl.new";
        var journal = try Journal.openStreaming(a, std.testing.io, tmp.dir, staging);
        defer journal.deinit();
        try journal.bindActive(&replacement);
        const agent = try replacement.attach(.{ .session = 2 });
        const ticket = try replacement.create(agent.id);
        new_conv = ticket.conversation;
        try replacement.checkpoint(ticket, 1, &.{.{ .content = "new chat" }}, true);
    }
    try tmp.dir.rename("ai-sessions-active.jsonl.new", tmp.dir, path, std.testing.io);

    {
        var rebuilt = index.Catalog.init(a);
        defer rebuilt.deinit();
        try rebuilt.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);
        try std.testing.expectEqual(@as(u64, 0), rebuilt.resumed_bytes);
        try std.testing.expect(rebuilt.source_bytes > 0);
        try std.testing.expect(rebuilt.find(old_conv) == null);
        try std.testing.expect(rebuilt.find(new_conv) != null);
    }
    {
        var resumed = index.Catalog.init(a);
        defer resumed.deinit();
        try resumed.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);
        try std.testing.expect(resumed.resumed_bytes > 0);
        try std.testing.expectEqual(@as(u64, 0), resumed.source_bytes);
        try std.testing.expect(resumed.find(new_conv) != null);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = index_path, .data = "{corrupt-json\n" });
    {
        var recovered = index.Catalog.init(a);
        defer recovered.deinit();
        try recovered.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);
        try std.testing.expectEqual(@as(u64, 0), recovered.resumed_bytes);
        try std.testing.expect(recovered.source_bytes > 0);
        try std.testing.expect(recovered.find(new_conv) != null);
    }
}

test "history index extracts last_active_ms from recorded_at_ms and legacy presentation without pin pollution" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index = @import("ai/history_index.zig");
    const Journal = @import("ai/session_journal.zig").Journal;
    const LifecycleStore = @import("ai/session_lifecycle.zig").Store;
    const cancel = std.atomic.Value(bool).init(false);

    var live_conv: @import("host/identity.zig").ConversationId = undefined;
    {
        var primary = LifecycleStore.init(a);
        defer primary.deinit();
        var journal = try Journal.openStreaming(a, std.testing.io, tmp.dir, index.Source.active.path());
        defer journal.deinit();
        try journal.bindActive(&primary);
        const agent = try primary.attach(.{ .session = 31 });
        const ticket = try primary.create(agent.id);
        live_conv = ticket.conversation;
        try primary.checkpoint(ticket, 1, &.{.{ .content = "new recorded conversation" }}, true);
    }

    const legacy_id_hex = "0102030405060708090a0b0c0d0e0f10";
    const legacy_line =
        "{\"schema\":1,\"event\":{\"kind\":\"presentation\",\"conversation\":\"" ++ legacy_id_hex ++
        "\",\"revision\":2,\"presentation\":\"{\\\"messages\\\":[{\\\"turn\\\":{\\\"sent_at_ms\\\":1700000001000,\\\"ended_at_ms\\\":1700000009000}}]}\"}}\n" ++
        "{\"schema\":1,\"recorded_at_ms\":1999999999999,\"event\":{\"kind\":\"history_pin\",\"conversation\":\"" ++ legacy_id_hex ++
        "\",\"revision\":2,\"history_pinned\":true}}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = index.Source.legacy.path(), .data = legacy_line });

    var catalog = index.Catalog.init(a);
    defer catalog.deinit();
    try catalog.scan(std.testing.io, tmp.dir, try index.sourceBounds(std.testing.io, tmp.dir), &cancel);

    const legacy_conv = try @import("host/identity.zig").ConversationId.parse(legacy_id_hex);
    const legacy_entry = catalog.find(legacy_conv).?;
    try std.testing.expectEqual(@as(u64, 1700000009000), legacy_entry.last_active_ms);
    try std.testing.expect(legacy_entry.history_pinned);

    const live_entry = catalog.find(live_conv).?;
    try std.testing.expect(live_entry.last_active_ms > 0);
}

test "assistant store ActivityKey orders by active_ms, live_order, archive rank/offset, then id descending" {
    const ActivityKey = legacy.ActivityKey;

    const older_ms: ActivityKey = .{ .active_ms = 1000, .live_order = 9, .archive_source_rank = 1, .archive_offset = 900, .id = 9 };
    const newer_ms: ActivityKey = .{ .active_ms = 2000, .live_order = 1, .archive_source_rank = 0, .archive_offset = 10, .id = 1 };
    try std.testing.expect(ActivityKey.moreRecent(newer_ms, older_ms));
    try std.testing.expect(!ActivityKey.moreRecent(older_ms, newer_ms));

    const older_live: ActivityKey = .{ .active_ms = 2000, .live_order = 2, .archive_source_rank = 1, .archive_offset = 500, .id = 9 };
    const newer_live: ActivityKey = .{ .active_ms = 2000, .live_order = 3, .archive_source_rank = 0, .archive_offset = 1, .id = 1 };
    try std.testing.expect(ActivityKey.moreRecent(newer_live, older_live));

    const legacy_archive: ActivityKey = .{ .active_ms = 0, .live_order = 0, .archive_source_rank = 0, .archive_offset = 999, .id = 9 };
    const active_archive: ActivityKey = .{ .active_ms = 0, .live_order = 0, .archive_source_rank = 1, .archive_offset = 10, .id = 1 };
    try std.testing.expect(ActivityKey.moreRecent(active_archive, legacy_archive));

    const lower_offset: ActivityKey = .{ .active_ms = 0, .live_order = 0, .archive_source_rank = 1, .archive_offset = 100, .id = 9 };
    const higher_offset: ActivityKey = .{ .active_ms = 0, .live_order = 0, .archive_source_rank = 1, .archive_offset = 200, .id = 1 };
    try std.testing.expect(ActivityKey.moreRecent(higher_offset, lower_offset));

    const lower_id: ActivityKey = .{ .active_ms = 0, .live_order = 0, .archive_source_rank = 1, .archive_offset = 200, .id = 2 };
    const higher_id: ActivityKey = .{ .active_ms = 0, .live_order = 0, .archive_source_rank = 1, .archive_offset = 200, .id = 5 };
    try std.testing.expect(ActivityKey.moreRecent(higher_id, lower_id));
}
