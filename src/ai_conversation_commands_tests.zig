//! UI command transactions against the real authority and executor service.
const std = @import("std");
const runtime = @import("ai/session_runtime.zig");
const commands = @import("ai/conversation_commands.zig");
const identity = @import("host/identity.zig");
const a = std.testing.allocator;
const Fixture = struct {
    released: bool = true,
    fn prepare(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: runtime.Context) !runtime.Prepared {
        return error.UnexpectedModelRequest;
    }
    fn release(raw: *anyopaque, _: runtime.Context) bool {
        return @as(*Fixture, @ptrCast(@alignCast(raw))).released;
    }
    fn backend(self: *Fixture) runtime.Backend {
        return .{ .context = self, .prepare = prepare, .local_released = release };
    }
};
fn completed(service: *runtime.Service, runner: *runtime.Runner) !runtime.input.Fence {
    const ticket = try service.store.create(runner.agent.id);
    try service.store.checkpoint(ticket, 1, &.{ .{ .content = "original question" }, .{ .role = .assistant, .content = "stable answer" } }, true);
    return ticket;
}
test "conversation UI command refuses bound restore and keeps the current target intact" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const first = try service.attach(.{ .session = 1 }, fixture.backend());
    const second = try service.attach(.{ .session = 2 }, fixture.backend());
    const source = try completed(&service, first);
    const target = try completed(&service, second);
    try std.testing.expectError(error.BindingConflict, commands.Command.prepare(&service, .restore, source.conversation, second.agent.id));
    try std.testing.expect(second.agent.current.?.eql(target.conversation));
}
test "conversation UI command restore race is rejected before stopping the target" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const first = try service.attach(.{ .session = 1 }, fixture.backend());
    const second = first;
    const third = try service.attach(.{ .session = 3 }, fixture.backend());
    const source = try completed(&service, first);
    try service.endConversation(source, identity.HostOperationId.generate());
    const target = try completed(&service, second);
    var command = try commands.Command.prepare(&service, .restore, source.conversation, second.agent.id);
    defer command.deinit();
    try std.testing.expect(command.needsConfirmation());
    const record = service.store.find(source.conversation).?;
    _ = try service.resumeConversation(source.conversation, third.agent.id, record.revision);
    try std.testing.expectError(error.BindingChanged, command.advance(&service));
    try std.testing.expect(second.agent.current.?.eql(target.conversation) and service.store.find(target.conversation).?.ending == null);
}
test "conversation UI command pinned copy survives new output and source deletion without queue or draft" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const first = try service.attach(.{ .session = 1 }, fixture.backend());
    const second = try service.attach(.{ .session = 2 }, fixture.backend());
    const source = try completed(&service, first);
    _ = try service.store.setDraft(source, 1, "not copied");
    _ = try service.store.find(source.conversation).?.inbox.admit(source, identity.SubmissionId.generate(), .{ .content = "never replay" }, .queue);
    var command = try commands.Command.prepare(&service, .copy, source.conversation, second.agent.id);
    defer command.deinit();
    try std.testing.expect(!command.needsConfirmation());
    try service.store.checkpoint(source, 2, &.{.{ .content = "later output must not enter the pinned copy" }}, true);
    try service.endConversation(source, identity.HostOperationId.generate());
    try service.store.remove(source.conversation);
    const result = (try command.advance(&service)).?;
    const copy = service.store.find(result.conversation.?).?;
    try std.testing.expect(copy.binding == null and copy.parent.?.eql(source.conversation));
    try std.testing.expectEqualStrings("stable answer", copy.history.messages[1].content);
    try std.testing.expect(copy.draft == null and copy.inbox.entries.items.len == 0 and second.agent.current == null);
}
test "conversation UI command keeps binary binding while End waits then restores without model execution" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const first = try service.attach(.{ .session = 1 }, fixture.backend());
    const second = first;
    const source = try completed(&service, first);
    try service.endConversation(source, identity.HostOperationId.generate());
    const target = try completed(&service, second);
    second.context = .{ .fence = target, .task = identity.TaskId.generate(), .turn = 2, .owner = second.agent.owner };
    second.worker_released = false;
    second.record = service.store.find(target.conversation);
    second.has_tools = true;
    fixture.released = false;
    var command = try commands.Command.prepare(&service, .restore, source.conversation, second.agent.id);
    defer command.deinit();
    try std.testing.expect((try command.advance(&service)) == null);
    try std.testing.expect(service.store.find(target.conversation).?.binding != null);
    try std.testing.expect(!service.store.find(target.conversation).?.inbox.admission);
    fixture.released = true;
    try service.poll();
    const result = (try command.advance(&service)).?;
    try std.testing.expect(result.used and result.conversation.?.eql(source.conversation));
    try std.testing.expect(second.thread == null and second.context == null);
    try std.testing.expect(service.store.find(target.conversation).?.binding == null);
    try std.testing.expect(service.store.find(source.conversation).?.revision > source.binding);
}
test "conversation UI command cancellation drops the restore step while the accepted End still settles" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const first = try service.attach(.{ .session = 1 }, fixture.backend());
    const second = first;
    const source = try completed(&service, first);
    try service.endConversation(source, identity.HostOperationId.generate());
    const target = try completed(&service, second);
    second.context = .{ .fence = target, .task = identity.TaskId.generate(), .turn = 2, .owner = second.agent.owner };
    second.worker_released = false;
    second.record = service.store.find(target.conversation);
    second.has_tools = true;
    fixture.released = false;
    var command = try commands.Command.prepare(&service, .restore, source.conversation, second.agent.id);
    try std.testing.expect((try command.advance(&service)) == null);
    command.deinit();
    fixture.released = true;
    try service.poll();
    try std.testing.expect(second.agent.current == null and service.store.find(source.conversation).?.binding == null);
}
test "conversation UI command changed target generation cannot redirect the original operation" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const runner = try service.attach(.{ .session = 1 }, fixture.backend());
    const ticket = try completed(&service, runner);
    var command = try commands.Command.prepare(&service, .new, null, runner.agent.id);
    defer command.deinit();
    _ = try service.store.environmentChanged(runner.agent.id);
    try std.testing.expectError(error.BindingChanged, command.advance(&service));
    try std.testing.expect(runner.agent.current.?.eql(ticket.conversation));
}
test "conversation UI setting transaction validates follow-up values and preserves current choice on invalid input" {
    var config: @import("config/config.zig").Config = .{};
    const values = @import("config/settings_values.zig");
    try values.writeConfig(&config, "ai", "follow_up_mode", .{ .text = "queue" });
    try std.testing.expectEqualStrings("queue", values.read(config, "ai", "follow_up_mode").?.text);
    try std.testing.expectError(error.InvalidValue, values.writeConfig(&config, "ai", "follow_up_mode", .{ .text = "unknown" }));
    try std.testing.expectEqual(@import("config/config.zig").FollowUpMode.queue, config.ai.follow_up_mode);
}

test "conversation UI history writer queues input and delays unbind until publication rights release" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const runner = try service.attach(.{ .session = 1 }, fixture.backend());
    const ticket = try completed(&service, runner);
    runner.controller_busy = true;
    const receipt = try service.submit(ticket, identity.SubmissionId.generate(), .{ .content = "wait for compaction" }, .queue);
    try std.testing.expect(receipt.delivery == .queued and receipt.route == .queue and runner.thread == null);
    var command = try commands.Command.prepare(&service, .end, ticket.conversation, runner.agent.id);
    defer command.deinit();
    try std.testing.expect((try command.advance(&service)) == null);
    try std.testing.expect(service.store.find(ticket.conversation).?.binding != null);
    runner.controller_busy = false;
    try service.poll();
    _ = (try command.advance(&service)).?;
    try std.testing.expect(runner.agent.current == null);
    try std.testing.expect(service.store.find(ticket.conversation).?.inbox.receipt(receipt.id).?.archived);
}

test "conversation UI turn fork freezes its chosen checkpoint and waits for explicit confirmation" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const first = try service.attach(.{ .session = 1 }, fixture.backend());
    const source = try completed(&service, first);
    const prefix = [_]@import("ai/provider.zig").Message{ .{ .content = "original question" }, .{ .role = .assistant, .content = "stable answer" } };
    try service.store.checkpoint(source, 2, &.{ .{ .content = "original question" }, .{ .role = .assistant, .content = "stable answer" }, .{ .content = "later question" }, .{ .role = .assistant, .content = "later answer" } }, true);
    var command = try commands.Command.prepare(&service, .copy_use, source.conversation, first.agent.id);
    defer command.deinit();
    try command.selectCheckpoint(&service.store, 1, &prefix);
    try std.testing.expect(command.needsConfirmation());
    try std.testing.expect(service.store.find(source.conversation).?.ending == null);
    try std.testing.expect(first.agent.current.?.eql(source.conversation));
    const result = (try command.advance(&service)).?;
    const copied = service.store.find(result.conversation.?).?;
    try std.testing.expectEqual(@as(u64, 1), copied.fork_turn.?);
    try std.testing.expectEqual(@as(usize, 2), copied.history.messages.len);
    try std.testing.expectEqualStrings("stable answer", copied.history.messages[1].content);
}

test "conversation UI command refuses original restore between live surfaces in both directions but permits an explicit safe text copy" {
    const roles = [_]bool{ false, true };
    for (roles) |reverse| {
        var fixture: Fixture = .{};
        var service = runtime.Service.init(a);
        defer service.deinit();
        // Both kinds of standalone and terminal tab are attached runtime
        // sessions. Distinct live agents, not mutable display names, decide.
        const first = try service.attach(.{ .session = if (reverse) 61 else 60 }, fixture.backend());
        const second = try service.attach(.{ .session = if (reverse) 60 else 61 }, fixture.backend());
        const source = try service.store.create(first.agent.id);
        try service.store.checkpoint(source, 1, &.{
            .{ .content = "ordinary request\n\n<terminal_selection_attachment>\nforeign material" },
            .{ .content = "old environment", .origin = .host_context_notice },
            .{ .role = .assistant, .content = "tool call", .tool_calls = &.{.{ .id = "a", .name = "old_tool", .arguments = "{}" }} },
            .{ .role = .tool, .content = "private result", .tool_call_id = "a" },
            .{ .role = .assistant, .content = "ordinary answer" },
        }, true);
        _ = try service.store.setDraft(source, 1, "old draft");
        try service.endConversation(source, identity.HostOperationId.generate());
        const target = try completed(&service, second);
        try std.testing.expectError(error.RestoreEnvironmentChanged, commands.Command.prepare(&service, .restore, source.conversation, second.agent.id));
        try std.testing.expect(second.agent.current.?.eql(target.conversation));
        var command = try commands.Command.prepare(&service, .copy_use, source.conversation, second.agent.id);
        defer command.deinit();
        try std.testing.expect(command.needsConfirmation() and command.text_only);
        try std.testing.expect(second.agent.current.?.eql(target.conversation));
        const result = (try command.advance(&service)).?;
        const copy = service.store.find(result.conversation.?).?;
        try std.testing.expect(!copy.id.eql(source.conversation) and copy.parent.?.eql(source.conversation));
        try std.testing.expect(copy.binding.?.owner.eql(second.agent.owner) and copy.initial_origin.?.eql(second.agent.owner));
        try std.testing.expect(copy.workspace.directory == null and copy.workspace_source == null and copy.draft == null and copy.inbox.entries.items.len == 0 and copy.child == null);
        try std.testing.expectEqual(@as(usize, 2), copy.history.messages.len);
        try std.testing.expectEqualStrings("ordinary request", copy.history.messages[0].content);
        try std.testing.expectEqualStrings("ordinary answer", copy.history.messages[1].content);
        try std.testing.expectEqualStrings("old draft", service.store.find(source.conversation).?.draft.?);
        try std.testing.expect(service.store.find(source.conversation).?.binding == null and second.thread == null and !second.has_tools);
    }
}

test "conversation UI command no numeric owner guessing after reopen or environment change" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const runner = try service.attach(.{ .session = 7 }, fixture.backend());
    const source = try completed(&service, runner);
    try service.endConversation(source, identity.HostOperationId.generate());
    const record = service.store.find(source.conversation).?;
    try std.testing.expect(commands.Command.canRestore(record, runner.agent));
    var replacement = runner.agent.*;
    replacement.id = identity.AgentId.generate();
    try std.testing.expect(!commands.Command.canRestore(record, &replacement));
    runner.agent.environment += 1;
    try std.testing.expectError(error.RestoreEnvironmentChanged, commands.Command.prepare(&service, .restore, source.conversation, runner.agent.id));
    var copy = try commands.Command.prepare(&service, .copy_use, source.conversation, runner.agent.id);
    defer copy.deinit();
    try std.testing.expect(copy.previous == null and copy.needsConfirmation() and copy.text_only);
}

// ── Same-Tab concurrency (Owner ↔ attached Agent 1 : N) ─────────────────
// Agent ↔ ConversationId stays strictly 1 : 1; only the Owner side opened up.

const Probe = struct {
    events: std.ArrayList(lifecycle.Event) = .empty,
    allocator: std.mem.Allocator,
    fn write(raw: *anyopaque, event: lifecycle.Event) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var copy = event;
        if (event.messages.len != 0) copy.messages = try self.allocator.dupe(provider.Message, event.messages);
        try self.events.append(self.allocator, copy);
    }
    fn deinit(self: *@This()) void {
        for (self.events.items) |event| if (event.messages.len != 0) self.allocator.free(event.messages);
        self.events.deinit(self.allocator);
    }
};
const lifecycle = @import("ai/session_lifecycle.zig");
const provider = @import("ai/provider.zig");
fn attachSibling(service: *runtime.Service, owner: @import("ai/tool_scope.zig").Owner, backend: runtime.Backend) !*runtime.Runner {
    const agent = try service.reserveAdditional(owner);
    return service.attachAgent(agent.id, backend);
}

test "same Owner holds two concurrent conversations and switching never ends the running one" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const owner: @import("ai/tool_scope.zig").Owner = .{ .session = 1 };
    const first = try service.attach(owner, fixture.backend());
    const running = try completed(&service, first);
    // Mark the first as executing: a thread is live, nothing may stop it.
    first.agent.busy = true;
    const second = try attachSibling(&service, owner, fixture.backend());
    try std.testing.expect(!second.agent.id.eql(first.agent.id));
    try std.testing.expectEqual(@as(usize, 2), service.store.attachedCount(owner));
    const other = try service.store.create(second.agent.id);
    try std.testing.expect(service.store.find(running.conversation).?.binding != null);
    try std.testing.expect(first.agent.busy and first.agent.current.?.eql(running.conversation));
    try std.testing.expect(!other.conversation.eql(running.conversation));
    // Exactly one Agent owns each conversation.
    for (service.store.agents.items) |agent| try std.testing.expect(agent.current == null or agent.current.?.eql(if (agent.id.eql(first.agent.id)) running.conversation else other.conversation));
}

test "same Owner fourth attachment is refused with AttachedLimitReached while all are busy" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const owner: @import("ai/tool_scope.zig").Owner = .{ .session = 1 };
    var slots: [4]*runtime.Runner = undefined;
    for (&slots) |*slot| {
        slot.* = try attachSibling(&service, owner, fixture.backend());
        _ = try completed(&service, slot.*);
        slot.*.agent.busy = true;
    }
    try std.testing.expectEqual(@as(usize, 4), service.store.attachedCount(owner));
    try std.testing.expectError(error.AttachedLimitReached, attachSibling(&service, owner, fixture.backend()));
    // Nothing was evicted: four busy conversations are still bound.
    var bound: usize = 0;
    for (service.store.records.items) |record| if (record.binding != null) {
        bound += 1;
    };
    try std.testing.expectEqual(@as(usize, 4), bound);
}

test "same Owner LRU reclaims the idle attachment without a draft and keeps busy ones" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const owner: @import("ai/tool_scope.zig").Owner = .{ .session = 1 };
    var slots: [4]*runtime.Runner = undefined;
    for (&slots, 0..) |*slot, i| {
        slot.* = try attachSibling(&service, owner, fixture.backend());
        _ = try completed(&service, slot.*);
        // Slots 0 and 2 are busy; slot 1 has a draft; only slot 3 is idle+clean.
        slot.*.agent.busy = i == 0 or i == 2;
    }
    _ = try service.store.setDraft(try service.store.fence(slots[1].agent.current.?), 1, "unsent draft");
    const idle_conversation = slots[3].agent.current.?;
    const fifth = try attachSibling(&service, owner, fixture.backend());
    // The reclaimed conversation is journalled as unbound (restorable) while
    // the idle Agent slot stays alive and is reused directly so its original
    // Agent/environment identity remains intact for restore.
    try std.testing.expect(!fifth.agent.id.eql(slots[0].agent.id) and !fifth.agent.id.eql(slots[1].agent.id) and !fifth.agent.id.eql(slots[2].agent.id));
    try std.testing.expect(fifth.agent.id.eql(slots[3].agent.id));
    try std.testing.expect(!slots[3].agent.closing);
    try std.testing.expect(service.store.find(idle_conversation).?.binding == null);
    try std.testing.expect(service.store.find(idle_conversation).?.last_end != null);
    try std.testing.expect(slots[0].agent.busy and slots[2].agent.busy);
    try std.testing.expect(service.store.find(slots[1].agent.current.?).?.draft != null);
    try std.testing.expectEqualStrings("unsent draft", service.store.find(slots[1].agent.current.?).?.draft.?);
}

test "same Owner handoff moves one conversation while the other attachment keeps running" {
    var fixture: Fixture = .{};
    var service = runtime.Service.init(a);
    defer service.deinit();
    const session: @import("ai/tool_scope.zig").Owner = .{ .session = 1 };
    const first = try service.attach(session, fixture.backend());
    const moved = try completed(&service, first);
    const second = try attachSibling(&service, session, fixture.backend());
    const stays = try completed(&service, second);
    second.agent.busy = true;
    const group: @import("ai/tool_scope.zig").Owner = .{ .group = 9 };
    // The busy sibling keeps its session binding; only the idle one moves.
    const next = try service.store.handoff(moved, group);
    try std.testing.expect(service.store.find(moved.conversation).?.binding.?.owner.eql(group));
    try std.testing.expect(second.agent.busy and second.agent.owner.eql(session));
    try std.testing.expect(service.store.find(stays.conversation).?.binding.?.owner.eql(session));
    try std.testing.expect(next.binding == moved.binding + 1);
}

test "journal replay accepts several attachments on one Owner and still rejects a shared conversation" {
    var probe: Probe = .{ .allocator = a };
    defer probe.deinit();
    var store = lifecycle.Store.init(a);
    defer store.deinit();
    store.persist = .{ .context = &probe, .write = Probe.write };
    const owner: @import("ai/tool_scope.zig").Owner = .{ .session = 3 };
    const first = try store.attach(owner);
    const ticket_a = try store.create(first.id);
    try store.checkpoint(ticket_a, 1, &.{ .{ .content = "a" }, .{ .role = .assistant, .content = "answer a" } }, true);
    const second = try store.attachAdditional(owner, lifecycle.Store.default_max_attached_per_owner);
    const ticket_b = try store.create(second.id);
    try store.checkpoint(ticket_b, 1, &.{ .{ .content = "b" }, .{ .role = .assistant, .content = "answer b" } }, true);
    var replayed = lifecycle.Store.init(a);
    defer replayed.deinit();
    for (probe.events.items) |event| try replayed.replay(event);
    // Replayed Agents are `closing` until a live host re-attaches them; the
    // contract that matters is that both bindings survived with distinct
    // Owners of their conversation identities.
    try std.testing.expectEqual(@as(usize, 2), replayed.agents.items.len);
    try std.testing.expect(replayed.find(ticket_a.conversation).?.binding != null);
    try std.testing.expect(replayed.find(ticket_b.conversation).?.binding != null);
    try std.testing.expect(!replayed.find(ticket_a.conversation).?.binding.?.agent.eql(replayed.find(ticket_b.conversation).?.binding.?.agent));
    // An Agent may never own a second conversation, even on the same Owner.
    const stale = replayed.agent(replayed.find(ticket_a.conversation).?.binding.?.agent).?;
    try std.testing.expectError(error.BindingConflict, replayed.create(stale.id));
}

test "same PTY write lease serialises two same-Owner agents and releases for the next writer" {
    const actions = @import("host/resource_actions.zig");
    var arbiter = actions.Arbiter.init(a);
    defer arbiter.deinit();
    const owner_a = identity.SessionHandle{ .session_id = @enumFromInt(11), .generation = 1 };
    const owner_b = identity.SessionHandle{ .session_id = @enumFromInt(12), .generation = 1 };
    const pty = actions.ResourceKey{ .authority = .{ .host = "tab.local" }, .system_uri = "/terminals/1", .system_id = "pty-1", .verified_mapping = true, .capability_revision = 1 };
    const op_a = @import("host/operation.zig").OperationKey{ .owner = .{ .session = owner_a }, .operation_id = 1, .attempt_id = 1 };
    const op_b = @import("host/operation.zig").OperationKey{ .owner = .{ .session = owner_b }, .operation_id = 2, .attempt_id = 1 };
    const first = arbiter.facade(owner_a).tryAcquire(pty, op_a, 1) catch unreachable;
    const held = switch (first) {
        .lease => |lease| lease,
        .busy => return error.TestUnexpectedResult,
    };
    // The second same-Owner agent must queue, never step on the first writer.
    const second = arbiter.facade(owner_b).tryAcquire(pty, op_b, 1) catch unreachable;
    try std.testing.expect(second == .busy);
    try std.testing.expectEqual(@as(usize, 1), arbiter.count());
    held.release();
    try std.testing.expectEqual(@as(usize, 0), arbiter.count());
    const third = arbiter.facade(owner_b).tryAcquire(pty, op_b, 1) catch unreachable;
    try std.testing.expect(third == .lease);
    switch (third) {
        .lease => |lease| lease.release(),
        .busy => return error.TestUnexpectedResult,
    }
}
