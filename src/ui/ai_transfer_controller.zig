//! All transfer/session access is marshalled to the controller. Journal IO,
//! approval waits and bounded progress waits stay on the AI worker. Durable
//! dispatch intent is recorded with the final recheck before queue submission.
const std = @import("std");
const transfers = @import("../ai/host_transfer.zig");
const runtime = @import("../ai/host_transfer_runtime.zig");
const host = @import("../ai/host_tools.zig");
const approval = @import("../ai/host_approval.zig");
const provider = @import("../ai/provider.zig");
const Bridge = @import("ai_tools.zig").Bridge;
pub const Access = struct {
    registry: *transfers.Registry,
    backend: transfers.Backend,
    approvals: *approval.Broker,
    journal: *@import("../ai/lifecycle_runtime.zig").ProcessJournal,
    policy_revision: u64,
    /// Validate current conversation even when a replay has no queue entry.
    validate_context: *const fn (*anyopaque, host.Context) anyerror!void,
};
const Exchange = struct {
    access: Access,
    invocation: host.Invocation,
    allocator: std.mem.Allocator,
    prepared: ?transfers.Prepared = null,
    permit: ?approval.Permit = null,
    operation: ?*runtime.Operation = null,
    result: ?host.Result = null,
    timed_out: bool = false,
    settled: bool = false,
    fn validate(self: *@This()) !void {
        try self.access.validate_context(self.access.backend.context, self.invocation.context);
    }
    fn preflight(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.validate();
        const next = try self.access.registry.prepare(self.invocation, self.access.backend, self.allocator);
        if (self.prepared) |*previous| previous.deinit(self.allocator);
        self.prepared = next;
    }
    fn replay(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.validate();
        const operation = self.operation.?;
        if (self.access.registry.byOperation(self.invocation.context, operation.handle.operation_ref)) |entry| {
            self.result = try self.access.registry.resultEntry(self.invocation, entry, self.access.backend, self.allocator, false);
        } else self.result = try operation.failureResult(self.invocation, null, self.allocator);
    }
    fn dispatch(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.validate();
        const subject = self.prepared.?.subject();
        var current = try self.access.registry.prepare(self.invocation, self.access.backend, self.allocator);
        defer current.deinit(self.allocator);
        if (!std.mem.eql(u8, self.prepared.?.detail, current.detail)) return error.ReconfirmTransfer;
        switch (self.access.approvals.authorizeSubject(self.permit.?, self.invocation, subject, self.access.policy_revision)) {
            .allow => {},
            .approval_required => return error.ReconfirmTransfer,
            else => return error.ScopeChanged,
        }
        var approved = self.invocation;
        approved.approval_sequence = self.permit.?.sequence;
        if (approved.dispatch_fence) |fence| try fence.check();
        if (self.operation) |operation| try operation.dispatched();
        self.result = if (transfers.starts(self.prepared.?.request.kind)) try self.access.registry.submit(approved, self.operation.?.handle.operation_ref, self.prepared.?, self.access.backend, self.allocator) else try self.access.registry.cancel(approved, self.access.backend, self.allocator);
    }
    fn query(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.validate();
        self.result = try self.access.registry.query(self.invocation, self.access.backend, self.allocator, self.timed_out);
        errdefer {
            self.result.?.deinit(self.allocator);
            self.result = null;
        }
        self.settled = try self.access.registry.settledFor(self.invocation, self.access.backend);
    }
    fn list(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.validate();
        self.result = try self.access.registry.list(self.invocation, self.access.backend, self.allocator);
    }
};
pub fn execute(access: Access, bridge: *Bridge, invocation: host.Invocation, a: std.mem.Allocator, cancel: ?*provider.CancelToken) !host.Result {
    const request = transfers.parse(invocation) catch |err| return rejectedTransfer(invocation, err, a);
    var exchange: Exchange = .{ .access = access, .invocation = invocation, .allocator = a };
    defer if (exchange.prepared) |*prepared| prepared.deinit(a);
    if (request.kind == .list_transfers) {
        try bridge.callController(&exchange, Exchange.list, cancel);
        return exchange.result orelse error.InvalidControllerReceipt;
    }
    if (!transfers.mutates(request.kind)) {
        const clock: @import("../ai/retry.zig").Clock = .{};
        const deadline = clock.now() + @as(i128, request.wait_ms) * std.time.ns_per_ms;
        while (true) {
            exchange.timed_out = request.kind == .wait_transfer and clock.now() >= deadline;
            bridge.callController(&exchange, Exchange.query, cancel) catch |err| return rejectedTransfer(invocation, err, a);
            if (request.kind == .get_transfer or exchange.settled or exchange.timed_out) return exchange.result orelse error.InvalidControllerReceipt;
            exchange.result.?.deinit(a);
            exchange.result = null;
            try @import("../ai/retry.zig").wait(@intCast(@min(100, @max(1, @divFloor(deadline - clock.now(), std.time.ns_per_ms)))), cancel);
        }
    }
    var operation: ?runtime.Operation = null;
    defer if (operation) |*value| value.deinit(a);
    if (transfers.starts(request.kind)) {
        operation = try runtime.begin(access.journal, invocation, a);
        exchange.operation = &operation.?;
        if (operation.?.handle.reused) {
            try bridge.callController(&exchange, Exchange.replay, cancel);
            return exchange.result orelse error.InvalidControllerReceipt;
        }
    }
    bridge.callController(&exchange, Exchange.preflight, cancel) catch |err| {
        if (operation) |*value| {
            try value.failed(err);
            return value.failureResult(invocation, err, a);
        }
        return rejectedTransfer(invocation, err, a);
    };
    var reconfirm = false;
    while (true) {
        var subject = exchange.prepared.?.subject();
        subject.reconfirmation = reconfirm;
        const permit = bridge.requestHostRoute(invocation, subject, a, cancel) catch |err| {
            if (operation) |*value| {
                try value.failed(err);
                return value.failureResult(invocation, err, a);
            }
            return err;
        };
        defer access.approvals.finish(permit);
        exchange.permit = permit;
        bridge.callController(&exchange, Exchange.dispatch, cancel) catch |err| {
            if (err == error.ReconfirmTransfer) {
                bridge.callController(&exchange, Exchange.preflight, cancel) catch |failure| {
                    if (operation) |*value| {
                        try value.failed(failure);
                        return value.failureResult(invocation, failure, a);
                    }
                    return failure;
                };
                reconfirm = true;
                continue;
            }
            if (operation) |*value| {
                try value.failed(err);
                return value.failureResult(invocation, err, a);
            }
            return err;
        };
        break;
    }
    var result = exchange.result orelse return error.InvalidControllerReceipt;
    if (operation) |*value| value.accepted() catch |err| {
        result.deinit(a);
        value.failed(err) catch {};
        return value.failureResult(invocation, err, a);
    };
    return result;
}

fn rejectedTransfer(invocation: host.Invocation, failure: anyerror, a: std.mem.Allocator) !host.Result {
    const body = try std.json.Stringify.valueAlloc(a, .{
        .error_code = @errorName(failure),
        .message = @import("../ai/step_failure.zig").explanation(@errorName(failure)),
        .next_step = @import("../ai/step_failure.zig").nextStepHint(invocation.tool_id, @errorName(failure)),
        .side_effect_started = false,
        .local_released = true,
        .remote_effect_unknown = false,
    }, .{ .emit_null_optional_fields = false });
    errdefer a.free(body);
    const blocks = try a.alloc(host.Block, 1);
    blocks[0] = .{ .structured = body };
    return .{
        .status = if (failure == error.CancelledBeforeDispatch) .cancelled_unsent else .rejected,
        .blocks = blocks,
        .receipt = .{
            .conversation_id = invocation.context.conversation_id,
            .task_id = invocation.context.task_id,
            .operation_id = invocation.operation_id,
            .binding_revision = invocation.context.binding_revision,
        },
    };
}
