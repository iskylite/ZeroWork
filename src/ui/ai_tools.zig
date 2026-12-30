//! The assistant consumes registered tool contributions and captured typed
//! services. Builtin engines are opaque provider-contributed bridge instances.
const std = @import("std");
const Application = @import("application_host.zig");
const identity = @import("../host/identity.zig");
const loop = @import("../ai/tool_loop.zig");
const provider = @import("../ai/provider.zig");
const scope = @import("../ai/tool_scope.zig");
const tools = @import("../ai/plugin_tools.zig");
const legacy = @import("../ai/legacy_adapter.zig");
const typed = @import("../host/plugin_services.zig");
const content = @import("../host/content_context.zig");
const operations = @import("../host/operation_store.zig");
const approvals = @import("../ai/host_approval.zig");
const routing = approvals.routing;
const host_tools = @import("../ai/host_tools.zig");
const terminal_files = @import("../ai/terminal_file_tools.zig");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;
const SignalEvent = @import("../host/signal_event.zig").SignalEvent;
pub const cleanup_wait_id = "host.wait_tool_cleanup";
const cleanup_wait = host_tools.Contribution{ .authority = .conversation_context, .definition = .{
    .id = cleanup_wait_id,
    .effect = .read_state,
    .description = "Wait up to 15 seconds for the host to release previous native tool resources that temporarily block opening sessions. This only observes cleanup. When released, the host refreshes tools at the next round in this same task. If still pending, report the delay or wait again when appropriate.",
    .schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}",
} };
const restricted_with_group = @import("../ai/host_queries.zig").contributions ++ [_]host_tools.Contribution{@import("../ai/host_lifecycle.zig").create_group_contribution};
const restricted_group_cleanup = @import("../ai/host_queries.zig").contributions ++ [_]host_tools.Contribution{cleanup_wait};
fn restrictedContributions(binding: HostBinding) []const host_tools.Contribution {
    if (binding.context.binding == .group and binding.context.child_origin == null) return &restricted_group_cleanup;
    if (binding.context.binding == .session and binding.context.child_origin == null) for (binding.contributions) |item| {
        if (std.mem.eql(u8, item.definition.id, "host.create_group")) return &restricted_with_group;
    };
    return &@import("../ai/host_queries.zig").contributions;
}
pub const HostBinding = struct {
    context: host_tools.Context,
    handler_context: *anyopaque,
    invoke: *const fn (*anyopaque, host_tools.Invocation, std.mem.Allocator) anyerror!host_tools.Result,
    invoke_worker: ?*const fn (*anyopaque, *Bridge, host_tools.Invocation, std.mem.Allocator, ?*provider.CancelToken) anyerror!host_tools.Result = null,
    contributions: []const host_tools.Contribution,
    managed_local_files: bool = false,
    refresh: ?*const fn (*anyopaque, *Bridge, *const tools.RequestTable, std.mem.Allocator, ?*provider.CancelToken) anyerror!?loop.AuthorityRefresh = null,
    acknowledge_notice: ?*const fn (*anyopaque, u64, ?*provider.CancelToken) anyerror!void = null,
    accepted_result: ?*const fn (*anyopaque, host_tools.Context, []const u8, *const host_tools.Result, ?*provider.CancelToken) anyerror!void = null,
    validate_context: ?*const fn (*anyopaque, host_tools.Context) anyerror!void = null,
};
pub const Approval = legacy.Approval;
const Child = struct {
    owner: identity.SessionHandle,
    adapter: ?legacy.Adapter = null,
    invocation_context: legacy.InvocationContext = undefined,
    member: tools.Member,
    live_services: std.ArrayList(typed.Binding) = .empty,
    automation: ?content.AutomationGrant = null,
    automation_started_ms: u64 = 0,
    automation_steps: u8 = 0,
    automation_interrupted: bool = false,
    managed_file_revoked: bool = false,
};
const ApprovalExchange = struct { invocation: tools.DynamicInvocation, ticket: *tools.ApprovalTicket, sequence: u64, decision: enum { pending, approved, rejected } = .pending, event: SignalEvent = .{} };
const ControllerExchange = struct {
    target: tools.TargetBinding,
    invocation: tools.Invocation,
    allocator: std.mem.Allocator,
    ready: std.atomic.Value(bool) = .init(false),
    event: SignalEvent = .{},
    result: ?tools.ToolResult = null,
    failure: ?anyerror = null,
    cancel: ?*provider.CancelToken,
    observation_deadline_ms: i64 = 0,
    preparation_deadline_ms: i64 = 0,
    next_observation_ms: i64 = 0,
    sent: bool = false,
};
const HostExchange = struct {
    invocation: host_tools.Invocation,
    allocator: std.mem.Allocator,
    cancel: ?*provider.CancelToken,
    processing: bool = false,
    ready: bool = false,
    event: SignalEvent = .{},
    result: ?host_tools.Result = null,
    failure: ?anyerror = null,
};
const ControllerTask = struct {
    context: *anyopaque,
    invoke: *const fn (*anyopaque) anyerror!void,
    processing: bool = false,
    ready: bool = false,
    event: SignalEvent = .{},
    failure: ?anyerror = null,
};
const CommandTarget = struct {
    operation: u64,
    owner: identity.SessionHandle,
    command: [32]u8,
    disconnected: bool = false,
};
pub const Bridge = struct {
    allocator: std.mem.Allocator,
    output_store: ?*@import("../ai/batch_output.zig").Store = null,
    events: ?*@import("../ai/step_events.zig").Mailbox = null,
    children: std.ArrayList(*Child) = .empty,
    captured_scope: ?scope.Scope = null,
    capability_fingerprint: u64 = 0,
    table: ?tools.RequestTable = null,
    wire: []provider.ToolDefinition = &.{},
    files: ?*@import("file_application_host.zig").Host = null,
    policy: tools.Policy = .{},
    live_permission: @import("../ai/permission.zig").LiveMode = .{},
    execution_mode: @import("../config/config.zig").ExecutionMode = .auto,
    /// Captured per request. Strict until configured from the request snapshot.
    interactive_batch_fallback: bool = false,
    batch_fallback_active: bool = false,
    session_retention: @import("../config/config.zig").SessionRetention = .auto_idle,
    route_broker: ?*approvals.Broker = null,
    route_source: ?identity.SessionHandle = null,
    active_route: ?struct { permit: approvals.Permit, invocation: host_tools.Invocation, subject: approvals.Subject } = null,
    policy_revision: u64 = 1,
    roster: ?*@import("group_model.zig").Roster = null,
    roster_revision: u64 = 0,
    mutex: UnfairMutex = .unlocked,
    pending: ?*ApprovalExchange = null,
    controller: ?*ControllerExchange = null,
    host_binding: ?HostBinding = null,
    reconnect_app: ?*Application.ApplicationHost = null,
    command_targets: std.ArrayList(CommandTarget) = .empty,
    disconnected_members: std.ArrayList(identity.SessionHandle) = .empty,
    host_exchange: ?*HostExchange = null,
    controller_task: ?*ControllerTask = null,
    pending_binding: ?scope.Owner = null,
    running: ?tools.DynamicInvocation = null,
    sequence: u64 = 0,
    approval_target: [4096]u8 = undefined,
    stopped: std.atomic.Value(bool) = .init(false),
    // These flags outlive the entire tool loop and its queued KVM input. The
    // per-call CancelToken can be a stack child carrying a borrowed deadline.
    automation_cancel: ?*const std.atomic.Value(bool) = null,
    automation_finished: std.atomic.Value(bool) = .init(true),
    owned_history: operations.Store,
    shared_history: ?*operations.Store = null,
    validation_arena: std.heap.ArenaAllocator,
    capture_arena: std.heap.ArenaAllocator,
    /// Joined Tasks can still own an adapter whose native cleanup is pending.
    /// Keep that exact capture alive while a fresh Task queries host metadata.
    retired: std.ArrayList(*Bridge) = .empty,
    cleanup_test_release: ?[:0]const u8 = null,
    cleanup_clear_pending: bool = false,
    queries_only: bool = false,
    /// Worker-only lookup into the active conversation transcript; never a path
    /// reader. API-2 still owns target, generation, policy and approval gates.
    image_lookup: ?struct {
        context: *anyopaque,
        find: *const fn (*anyopaque, identity.SessionHandle, []const u8) anyerror!@import("../ai/image_attachments.zig").ContentRef,
    } = null,

    pub fn observeVerification(self: *Bridge, app: *Application.ApplicationHost, anchor: @import("../ai/readonly_verification.zig").Anchor) !@import("../ai/readonly_verification.zig").Observation {
        for (self.retired.items) |retained| {
            return retained.observePreparedVerification(app, anchor) catch |err| switch (err) {
                error.VerificationSourceUnavailable, error.VerificationIdentityMismatch => continue,
                else => return err,
            };
        }
        return self.observePreparedVerification(app, anchor);
    }
    fn observePreparedVerification(self: *Bridge, app: *Application.ApplicationHost, anchor: @import("../ai/readonly_verification.zig").Anchor) !@import("../ai/readonly_verification.zig").Observation {
        for (self.children.items) |child| {
            if (!child.owner.eql(anchor.owner)) continue;
            const adapter = child.adapter orelse return error.VerificationSourceUnavailable;
            const read = adapter.vtable.observe_verification orelse return error.VerificationSourceUnavailable;
            return read(adapter.context, app, anchor);
        }
        return error.VerificationSourceUnavailable;
    }
    pub fn init(allocator: std.mem.Allocator) Bridge {
        return .{ .allocator = allocator, .owned_history = operations.Store.init(allocator), .validation_arena = .init(allocator), .capture_arena = .init(allocator) };
    }
    /// Main thread, after preparing a new Task and before spawning its worker.
    /// The caller's Stop flag must live until this bridge releases its grants.
    pub fn beginAutomationRun(self: *Bridge, cancel: *const std.atomic.Value(bool)) void {
        self.automation_cancel = cancel;
        self.automation_finished.store(false, .release);
    }
    /// Worker-safe: called when the complete tool loop returns, never between
    /// provider rounds. Proof validation observes this without borrowing stack.
    pub fn endAutomationRun(self: *Bridge) void {
        self.automation_finished.store(true, .release);
    }
    pub fn operationHistory(self: *Bridge) *operations.Store {
        return self.shared_history orelse &self.owned_history;
    }
    pub fn queryOperation(self: *Bridge, allocator: std.mem.Allocator, owner: identity.SessionHandle, operation_id: u64) !?operations.Snapshot {
        return self.operationHistory().snapshot(allocator, owner, operation_id);
    }
    fn lock(self: *Bridge) void {
        self.mutex.lock();
    }
    pub fn configurePolicy(self: *Bridge, engine: @import("../ai/permission.zig").Engine, revision: u64) void {
        if (revision != self.policy_revision) for (self.children.items) |child| releaseAutomation(child, true);
        self.policy = .{ .engine = engine, .full_control = engine.mode == .auto };
        self.live_permission.reset();
        self.policy_revision = revision;
    }
    pub fn permissionPolicy(self: *const Bridge) tools.Policy {
        var result = self.policy;
        result.engine = self.live_permission.apply(result.engine);
        result.full_control = result.engine.mode == .auto;
        return result;
    }
    pub fn setPermissionMode(self: *Bridge, mode: @import("../ai/permission.zig").Mode) void {
        self.live_permission.set(mode);
        if (self.route_broker) |broker| broker.updatePermissionPolicy(self.permissionPolicy().engine);
    }
    pub fn configureFiles(self: *Bridge, files: ?*@import("file_application_host.zig").Host) void {
        self.files = files;
    }
    pub fn configureHost(self: *Bridge, binding: HostBinding) !void {
        if (self.captured_scope != null or self.host_exchange != null) return error.ToolCleanupPending;
        try binding.context.validate();
        if (self.output_store == null) {
            const store = try self.allocator.create(@import("../ai/batch_output.zig").Store);
            store.* = @import("../ai/batch_output.zig").Store.init(self.allocator);
            self.output_store = store;
        }
        self.host_binding = binding;
        if (self.queries_only) self.host_binding.?.contributions = restrictedContributions(binding);
    }
    /// Submitted is the current trusted composer submission. A model or tool
    /// argument has no entry point for creating an intent grant.
    pub fn configureRouting(self: *Bridge, broker: *approvals.Broker, context: host_tools.Context, submitted: []const u8, selected: ?identity.SessionHandle) !void {
        return self.configureScopeRouting(broker, context, submitted, selected, null);
    }
    pub fn configureScopeRouting(self: *Bridge, broker: *approvals.Broker, context: host_tools.Context, submitted: []const u8, selected: ?identity.SessionHandle, captured: ?scope.Scope) !void {
        self.route_source = if (context.binding == .session) selected else null;
        try broker.execution_route.captureScopeIntent(context, submitted, self.route_source, self.session_retention, captured);
        self.route_broker = broker;
        broker.updatePermissionPolicy(self.permissionPolicy().engine);
    }
    /// Called at the worker's consumed-user-input boundary, before the next
    /// model request. Model arguments and tool output never reach this path.
    pub fn captureFollowupRouting(self: *Bridge, submitted: []const u8) void {
        self.lock();
        const binding = self.host_binding;
        const broker = self.route_broker;
        const source = self.route_source;
        const captured = self.captured_scope;
        self.mutex.unlock();
        if (binding == null or broker == null or captured == null) return;
        if (source) |handle| _ = captured.?.validate(&.{@backingInt(handle.session_id)}) catch return;
        broker.?.execution_route.captureScopeIntent(binding.?.context, submitted, source, self.session_retention, captured) catch {};
    }
    /// Before backend preflight, freeze any trusted intent to this exact
    /// command. The backend still owns capability, forbidden and mode gates.
    pub fn prepareHostRoute(self: *Bridge, invocation: host_tools.Invocation, subject: *approvals.Subject, target: identity.SessionHandle, proposed: routing.Route, allocator: std.mem.Allocator) !?host_tools.Result {
        return self.prepareHostRouteWithFallback(invocation, subject, target, proposed, false, allocator);
    }
    fn prepareHostRouteWithFallback(self: *Bridge, invocation: host_tools.Invocation, subject: *approvals.Subject, target: identity.SessionHandle, proposed: routing.Route, fallback_allowed: bool, allocator: std.mem.Allocator) !?host_tools.Result {
        if (self.queries_only) return error.ToolNotAvailable;
        const broker = self.route_broker orelse return null;
        var fixed = routing.fixedRoute(self.execution_mode, proposed);
        if (self.execution_mode == .interactive and proposed == .batch and self.interactive_batch_fallback and fallback_allowed) fixed = .batch;
        // The UI preflight only proposes new_terminal for a ready session
        // created by this exact task. Its lifecycle approval permits the
        // independent target; the command still needs its own approval.
        if (invocation.context.child_origin != null and proposed == .new_terminal and fixed == .current_terminal) fixed = proposed;
        const resolution = broker.execution_route.resolve(invocation.context, target, subject.detail, fixed);
        if (!resolution.trusted) if (broker.execution_route.followupTargetChange(invocation.context, target)) |needs_creation|
            return try planChange(invocation, allocator, .new_terminal, needs_creation, false);
        if (resolution.trusted and (resolution.route != proposed or resolution.needs_creation)) return try planChange(invocation, allocator, resolution.route, resolution.needs_creation, false);
        if (!resolution.trusted and resolution.route != proposed) return try planChange(invocation, allocator, resolution.route, false, self.execution_mode == .interactive);
        const choice: routing.Choice = resolution.choice orelse .{ .route = resolution.route, .source = .{ .session = target }, .retention = self.session_retention };
        if (resolution.trusted and !resolution.approved) try broker.execution_route.select(invocation.context, choice, subject.detail, false);
        subject.route = .{ .proposed = proposed, .choice = choice, .target = target, .selectable = self.execution_mode == .ask and !resolution.trusted };
        return null;
    }
    pub fn requestHostRoute(self: *Bridge, invocation: host_tools.Invocation, subject: approvals.Subject, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !approvals.Permit {
        if (self.queries_only) return error.ToolNotAvailable;
        const broker = self.route_broker orelse return error.RouteSelectionUnavailable;
        if (try broker.beginGrantedSubject(invocation, subject, self.policy_revision, allocator)) |permit| return permit;
        // This wait is part of the same tool call, but no command has been
        // submitted yet. Publish the actual approval stage before blocking.
        self.emitHostStep(invocation, .approval, "等待你确认");
        const permit = try broker.requestSubject(invocation, subject, self.policy_revision, allocator, cancel);
        self.emitHostStep(invocation, .approved, "已批准，准备提交");
        return permit;
    }
    pub fn hostRouteChange(self: *Bridge, invocation: host_tools.Invocation, subject: approvals.Subject, permit: approvals.Permit, allocator: std.mem.Allocator) !?host_tools.Result {
        const proposed = (subject.route orelse return null).proposed;
        const selected = try (self.route_broker orelse return error.RouteSelectionUnavailable).selectedRoute(permit);
        if (selected.route != proposed) return try planChange(invocation, allocator, selected.route, selected.route == .new_terminal or selected.create_new, false);
        return null;
    }
    pub fn consumeHostRoute(self: *Bridge, invocation: host_tools.Invocation, target: identity.SessionHandle, command: []const u8) void {
        if (self.route_broker) |broker| broker.execution_route.consume(invocation.context, target, command);
    }
    fn planChange(invocation: host_tools.Invocation, allocator: std.mem.Allocator, selected: routing.Route, requires_creation: bool, choose_interactive_target: bool) !host_tools.Result {
        const blocked_new_target = selected == .current_terminal and std.mem.eql(u8, invocation.tool_id, "host.run_in_terminal");
        const next_tool = try tools.toolHints(allocator, if (blocked_new_target) &.{} else if (requires_creation and selected == .batch) &.{ "host.create_group", "host.open_session", "run_command" } else if (selected == .batch) &.{"run_command"} else if (selected == .current_terminal or !requires_creation) &.{"host.run_in_terminal"} else &.{ "host.create_group", "host.open_session", "host.run_in_terminal" });
        defer allocator.free(next_tool);
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .error_code = "requires_plan_change", .state = "cancelled_unsent", .selected_route = @tagName(selected), .requires_new_session = requires_creation, .host_fact = if (choose_interactive_target) "本次设置为交互式，批处理命令没有发送。请按任务选择当前终端或先创建工作会话，再对就绪的目标调用 next_tool。命令权限仍由宿主验证。" else if (blocked_new_target) "当前运行方式未授权在所选新会话执行，命令未发送。不要重复相同调用，也不要向正在运行前台命令的原终端输入；说明需要调整运行方式或明确选择。" else "当前运行方式已确定，当前工具没有派发。请直接使用 next_tool 指定的工具；无需为了重新确认运行模式查询上下文。仅补充缺少的目标、能力或创建依赖信息，命令权限仍由宿主验证。", .next_tool = next_tool, .side_effect_started = false }, .{});
        errdefer allocator.free(body);
        const blocks = try allocator.alloc(host_tools.Block, 1);
        blocks[0] = .{ .structured = body };
        return .{ .status = .cancelled_unsent, .blocks = blocks, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
    }
    /// Called only after the previous participant worker joined. Failure to
    /// release a native adapter narrows the next Task; it never drops ownership.
    pub fn beginRequest(self: *Bridge) !void {
        if (self.quiescent() != true) return error.ToolCleanupPending;
        self.reapRetired();
        self.clearPrepared() catch |err| {
            if (err != error.ToolCleanupPending) return err;
            try self.retainPrepared();
        };
        self.cleanup_clear_pending = false;
        self.command_targets.clearRetainingCapacity();
        self.disconnected_members.clearRetainingCapacity();
        self.queries_only = self.refreshQueriesOnly();
    }

    pub fn noteTransportLoss(self: *Bridge, owner: identity.SessionHandle) !bool {
        for (self.disconnected_members.items) |previous| if (previous.eql(owner)) return false;
        try self.disconnected_members.append(self.allocator, owner);
        for (self.command_targets.items) |*entry| {
            if (entry.owner.eql(owner)) entry.disconnected = true;
        }
        return true;
    }

    // Controller thread only. For an identical command, a prior capture on
    // another member distinguishes independent work from a redirected retry.
    pub fn checkCommandTarget(self: *Bridge, app: *Application.ApplicationHost, context: host_tools.Context, operation: u64, owner: identity.SessionHandle, command: [32]u8) !void {
        if (context.binding != .group) return;
        for (self.command_targets.items) |*entry| {
            if (app.transportLostFor(entry.owner)) entry.disconnected = true;
        }
        const lost = app.transportLostFor(owner);
        try validateCommandTarget(self.command_targets.items, operation, owner, command);
        for (self.command_targets.items) |entry| {
            if (entry.operation == operation and entry.owner.eql(owner)) break;
        } else {
            try self.command_targets.append(self.allocator, .{ .operation = operation, .owner = owner, .command = command, .disconnected = lost });
        }
        try app.checkReconnectSuccessor(context, owner);
    }

    fn validateCommandTarget(entries: []const CommandTarget, operation: u64, owner: identity.SessionHandle, command: [32]u8) !void {
        var known_route = false;
        var operation_target = false;
        var operation_disconnected = false;
        var conflicting_route = false;
        for (entries) |entry| {
            if (entry.operation == operation) {
                operation_target = operation_target or entry.owner.eql(owner);
                operation_disconnected = operation_disconnected or entry.disconnected;
            }
            if (!std.mem.eql(u8, &entry.command, &command)) continue;
            if (entry.owner.session_id == owner.session_id) {
                if (entry.disconnected and entry.owner.eql(owner)) return error.ReconnectTargetUnavailable;
                known_route = true;
            } else if (entry.disconnected) conflicting_route = true;
        }
        if (operation_disconnected and !operation_target) return error.ReconnectTargetChanged;
        if (conflicting_route and !known_route) return error.ReconnectTargetChanged;
    }
    fn retainPrepared(self: *Bridge) !void {
        // While one old Task is unsettled, every subsequent Task is metadata
        // only and creates no adapters. Never accumulate native owners.
        if (self.retired.items.len != 0) return error.ToolCleanupPending;
        const retained = try self.allocator.create(Bridge);
        errdefer self.allocator.destroy(retained);
        try self.retired.append(self.allocator, retained);
        retained.* = Bridge.init(self.allocator);
        retained.children = self.children;
        retained.captured_scope = self.captured_scope;
        retained.capture_arena.deinit();
        retained.capture_arena = self.capture_arena;
        retained.table = self.table;
        retained.wire = self.wire;
        retained.roster = self.roster;
        retained.roster_revision = self.roster_revision;
        retained.policy = self.policy;
        retained.policy_revision = self.policy_revision;
        retained.shared_history = self.shared_history orelse &self.owned_history;
        retained.stopped.store(self.stopped.load(.acquire), .release);
        self.children = .empty;
        self.capture_arena = .init(self.allocator);
        self.captured_scope = null;
        self.table = null;
        self.wire = &.{};
        self.host_binding = null;
        self.roster = null;
        self.pending_binding = null;
        self.queries_only = true;
    }
    fn reapRetired(self: *Bridge) void {
        var index: usize = 0;
        while (index < self.retired.items.len) {
            const retained = self.retired.items[index];
            retained.clear() catch {
                index += 1;
                continue;
            };
            retained.deinit();
            self.allocator.destroy(retained);
            _ = self.retired.orderedRemove(index);
        }
    }
    pub fn prepare(self: *Bridge, app: *Application.ApplicationHost, owner: identity.SessionHandle) !void {
        // Scope IDs select a directory entry; they cannot refresh a stale
        // caller's generation into the replacement session's authority.
        for (app.workspace.tabs.items) |tab| {
            if (tab.content_owner == .session and tab.content_owner.session.eql(owner)) break;
        } else return error.StaleSession;
        var captured: scope.Scope = .{ .owner = .{ .session = @backingInt(owner.session_id) }, .members = .{} };
        captured.members.ids[0] = @backingInt(owner.session_id);
        captured.members.len = 1;
        try self.prepareScope(app, captured);
    }
    pub fn prepareGroup(self: *Bridge, app: *Application.ApplicationHost, roster: *@import("group_model.zig").Roster, captured: scope.Scope) !void {
        if (captured.owner != .group) return error.InvalidGroupOwner;
        const group = roster.findById(std.math.cast(u32, captured.owner.group) orelse return error.UnknownGroup) orelse return error.UnknownGroup;
        self.roster = roster;
        self.roster_revision = group.membership_revision;
        try self.prepareScope(app, captured);
    }
    pub fn prepareScope(self: *Bridge, app: *Application.ApplicationHost, input: scope.Scope) !void {
        if (self.captured_scope != null or self.pending != null or self.controller != null) return error.ToolCleanupPending;
        const captured = try input.clone(self.capture_arena.allocator());
        self.shared_history = &app.domain.operation_history;
        self.captured_scope = captured;
        self.stopped.store(false, .release);
        errdefer self.clear() catch {};
        var definitions: std.ArrayList(tools.ToolDefinition) = .empty;
        defer definitions.deinit(self.allocator);
        var members: std.ArrayList(tools.Member) = .empty;
        defer members.deinit(self.allocator);
        var has_terminal_source = false;
        var has_batch_source = false;
        var has_transfer_source = false;
        var terminal_sources: std.ArrayList(identity.SessionHandle) = .empty;
        var execution_sources: std.ArrayList(identity.SessionHandle) = .empty;
        var attachment_sources: std.ArrayList(identity.SessionHandle) = .empty;
        const capture_allocator = self.capture_arena.allocator();
        for (captured.memberIds()) |id| {
            if (self.queries_only) break;
            const owner = for (app.workspace.tabs.items) |tab| {
                if (tab.content_owner == .session and @backingInt(tab.content_owner.session.session_id) == id) break tab.content_owner.session;
            } else return error.StaleSession;
            // Resolve the scoped ID to the exact frozen grant before loading
            // any adapter. Child-owned sessions have their own live task grant.
            if (captured.explicit_inventory and !captured.explicit_targets.contains(owner)) {
                const binding = self.host_binding orelse return error.TargetOutsideAssistant;
                if (!captured.child_inventory or !app.childOwnsReadySession(binding.context, owner)) return error.TargetOutsideAssistant;
            }
            const manifest = app.sessions.manifestFor(owner) orelse continue;
            if (!manifest.integration.ai) continue;
            if (@import("ai_transfer_source.zig").resolve(app, owner, false)) |_| {
                has_transfer_source = true;
            } else |_| {}
            for (manifest.tools) |binding| if (std.mem.eql(u8, binding.definition_id, "read_terminal")) {
                has_terminal_source = true;
                try terminal_sources.append(self.capture_arena.allocator(), owner);
                break;
            };
            for (manifest.tools) |binding| if (std.mem.eql(u8, binding.definition_id, "run_command")) {
                has_batch_source = true;
                break;
            };
            // Reading terminal output does not imply PTY execution or Shell
            // attachment. Capture the native service's actual optional API.
            for (app.workspace.tabs.items) |tab| {
                if (tab.content_owner != .session or !tab.content_owner.session.eql(owner)) continue;
                const service = nativeTerminal(tab);
                if (if (app.sessions.queryService(owner, .terminal) == .available) service else null) |terminal| {
                    if (supportsPty(terminal)) try execution_sources.append(capture_allocator, owner);
                    if (tab.runtime) |runtime| if (runtime.vtable.attachShell != null) try attachment_sources.append(capture_allocator, owner);
                }
                break;
            }
            // Metadata authority is independent of terminal service readiness.
            // A failed/opening session remains in the real captured scope but
            // contributes no executable target until its services are ready.
            const bindings = app.sessions.typedBindingsFor(owner) orelse continue;
            const child = try self.allocator.create(Child);
            child.* = .{ .owner = owner, .member = .{ .owner = owner, .plugin_id = manifest.id, .context = manifest.session_factory.?.context, .bindings = manifest.tools, .services = bindings, .capability_revision = app.sessions.capabilityRevisionFor(owner) orelse 0, .policy_revision = self.policy_revision } };
            self.children.append(self.allocator, child) catch |err| {
                self.allocator.destroy(child);
                return err;
            };
            try child.live_services.appendSlice(self.allocator, bindings);
            child.member.services = child.live_services.items;
            if (manifest.ai_adapter_factory) |factory| {
                child.adapter = try factory(self.allocator);
                const adapter = child.adapter.?;
                // The adapter is per exact target. An independent AI session
                // owns the request but is not the terminal transport.
                adapter.vtable.delegate(adapter.context, if (captured.owner == .group or captured.explicit_inventory) captured.owner else null);
                adapter.vtable.files(adapter.context, if (self.files) |files| files else null);
                adapter.vtable.prepare(adapter.context, app, owner) catch |err| switch (err) {
                    error.ServiceUnavailable, error.AdapterNotConnected, error.RequiredServiceUnavailable, error.WorkerBusy => {
                        // A fresh adapter has dispatched no operation. Keep it
                        // owned if even this failed preparation cannot release.
                        try adapter.vtable.clear(adapter.context);
                        adapter.vtable.destroy(adapter.context, self.allocator);
                        child.live_services.deinit(self.allocator);
                        self.allocator.destroy(child);
                        _ = self.children.pop();
                        continue;
                    },
                    else => return err,
                };
                child.invocation_context = .{ .host = adapter.vtable.interface(adapter.context), .captured_scope = captured, .policy_revision = self.policy_revision, .output_context = if (self.output_store != null and self.host_binding != null) .{ .store = self.output_store.?, .conversation_id = self.host_binding.?.context.conversation_id, .owner = owner } else null };
                child.member.context = &child.invocation_context;
            }
            if (self.host_binding) |binding| {
                if (binding.managed_local_files and std.mem.eql(u8, manifest.id, "local")) {
                    var allowed: std.ArrayList(tools.ToolBinding) = .empty;
                    for (child.member.bindings) |tool_binding| {
                        const tool_id = tool_binding.definition_id;
                        if (terminal_files.managedHostId(tool_id) != null and terminal_files.managedContribution(binding.contributions, tool_id) == null) continue;
                        try allowed.append(capture_allocator, tool_binding);
                    }
                    child.member.bindings = try allowed.toOwnedSlice(capture_allocator);
                }
            }
            for (manifest.tool_definitions) |definition| {
                var found = false;
                for (definitions.items) |existing| if (std.mem.eql(u8, existing.id, definition.id)) {
                    if (!tools.sameDefinition(existing, definition)) return error.ToolDefinitionConflict;
                    found = true;
                    break;
                };
                if (!found) try definitions.append(self.allocator, definition);
            }
            try members.append(self.allocator, child.member);
        }
        if (self.host_binding) |*binding| {
            // Retain declared history capabilities while opening/failed, but
            // advertise execution and attachment only for native API sources.
            const a = self.capture_arena.allocator();
            var contributions: std.ArrayList(host_tools.Contribution) = .empty;
            for (binding.contributions) |original| {
                var contribution = original;
                const id = contribution.definition.id;
                if (!has_transfer_source and @import("../ai/host_transfer.zig").supports(id)) continue;
                if (!has_terminal_source and @import("../ai/host_terminal_queries.zig").supports(id)) continue;
                if (!has_terminal_source and std.mem.eql(u8, id, @import("../ai/builtin_tools.zig").id)) continue;
                if (!has_batch_source and @import("../ai/batch_output.zig").supports(id)) continue;
                if (@import("../ai/host_terminal_queries.zig").supports(id) or std.mem.eql(u8, id, @import("../ai/builtin_tools.zig").id)) contribution.session_targets = terminal_sources.items;
                if (@import("../ai/host_execution.zig").supports(id)) {
                    if (std.mem.eql(u8, id, "host.attach_shell")) {
                        if (attachment_sources.items.len == 0) continue;
                        contribution.session_targets = attachment_sources.items;
                    } else if (contribution.definition.effect == .read_state) {
                        // Exact admitted execution receipts are readable even
                        // while their terminal has no live execution service.
                        if (!has_terminal_source) continue;
                    } else {
                        if (execution_sources.items.len == 0) continue;
                        if (std.mem.eql(u8, id, "host.run_in_terminal")) contribution.session_targets = execution_sources.items;
                    }
                }
                try contributions.append(a, contribution);
            }
            binding.contributions = try contributions.toOwnedSlice(a);
        }
        if (self.host_binding) |binding| {
            if (binding.managed_local_files) {
                for (definitions.items) |*definition| {
                    const contribution = terminal_files.managedContribution(binding.contributions, definition.id) orelse continue;
                    var local = false;
                    var ssh = false;
                    for (members.items) |member| {
                        for (member.bindings) |tool_binding| {
                            if (!std.mem.eql(u8, tool_binding.definition_id, definition.id)) continue;
                            if (std.mem.eql(u8, member.plugin_id, "local")) local = true;
                            if (std.mem.eql(u8, member.plugin_id, "ssh")) ssh = true;
                            break;
                        }
                    }
                    if (local) definition.* = try terminal_files.managedDefinition(capture_allocator, definition.*, contribution.definition, ssh);
                }
            }
        }
        self.table = if (self.host_binding) |binding| try tools.RequestTable.initWithHost(self.allocator, captured, definitions.items, members.items, binding.context, binding.contributions) else try tools.RequestTable.init(self.allocator, captured, definitions.items, members.items);
        self.wire = try tools.providerDefinitions(&self.table.?, self.table.?.arena.allocator());
        self.capability_fingerprint = self.capabilityFingerprint(app);
    }
    fn nativeTerminal(tab: *const @import("workspace.zig").SessionTab) ?@import("../host/terminal_service.zig").Service {
        if (tab.terminal) |view| if (view.terminal_surface) |surface| return surface.composite.raw;
        return if (tab.runtime) |runtime| runtime.terminalService() catch null else null;
    }
    fn supportsPty(service: @import("../host/terminal_service.zig").Service) bool {
        return service.vtable.execution_request != null and service.vtable.execution_renew != null and service.vtable.execution_revoke != null and service.vtable.execution_output != null and service.vtable.execution_snapshot != null;
    }
    /// Includes members without ready services so a later ready/revoked source
    /// triggers catalog and prompt refresh, even without a membership change.
    pub fn capabilityFingerprint(self: *const Bridge, app: *Application.ApplicationHost) u64 {
        var hash = std.hash.Wyhash.init(0);
        const captured = self.captured_scope orelse return 0;
        for (captured.memberIds()) |id| {
            for (app.workspace.tabs.items) |tab| {
                if (tab.content_owner != .session or @backingInt(tab.content_owner.session.session_id) != id) continue;
                const owner = tab.content_owner.session;
                const state = app.sessions.queryState(owner);
                const service = nativeTerminal(tab);
                const facts = [_]u64{ id, owner.generation, app.sessions.capabilityRevisionFor(owner) orelse 0, if (state) |value| @backingInt(value.lifecycle) else 0, @intFromBool(if (service) |value| supportsPty(value) else false), @intFromBool(if (tab.runtime) |runtime| runtime.vtable.attachShell != null else false) };
                hash.update(std.mem.asBytes(&facts));
                break;
            }
        }
        return hash.final();
    }
    pub fn requestTable(self: *Bridge) ?*const tools.RequestTable {
        return if (self.table) |*table| table else null;
    }
    pub fn fill(self: *Bridge, out: []provider.ToolDefinition) !usize {
        if (out.len < self.wire.len) return error.ToolDefinitionCapacity;
        @memcpy(out[0..self.wire.len], self.wire);
        return self.wire.len;
    }
    pub fn toolIds(self: *Bridge, tool: scope.Tool) !scope.Targets {
        var ids: scope.Targets = .{};
        const table = self.requestTable() orelse return ids;
        const entry = table.lookup(@tagName(tool)) orelse return ids;
        if (entry.targets.len > scope.max_targets) return error.TargetProjectionRequired;
        for (entry.targets) |target| {
            ids.ids[ids.len] = @backingInt(target.owner.session_id);
            ids.len += 1;
        }
        return ids;
    }
    pub fn remoteFilesAvailable(self: *Bridge) bool {
        const table = self.requestTable() orelse return false;
        const entry = table.lookup("read_remote_file") orelse return false;
        return entry.targets.len != 0;
    }
    pub fn interface(self: *Bridge) loop.Host {
        return .{ .context = self, .execute = unsupportedLegacy, .execute_dynamic = executeDynamic, .execute_host = executeHost, .refresh_authority = refreshAuthority, .acknowledge_notice = acknowledgeNotice, .accepted_host_result = acceptedResult };
    }
    fn refreshAuthority(raw: *anyopaque, table: *const tools.RequestTable, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !?loop.AuthorityRefresh {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        const binding = self.host_binding orelse return null;
        const refresh_fn = binding.refresh orelse return null;
        return refresh_fn(binding.handler_context, self, table, allocator, cancel);
    }
    fn acknowledgeNotice(raw: *anyopaque, revision: u64, cancel: ?*provider.CancelToken) !void {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        const binding = self.host_binding orelse return;
        if (binding.acknowledge_notice) |acknowledge| try acknowledge(binding.handler_context, revision, cancel);
    }
    fn acceptedResult(raw: *anyopaque, context: host_tools.Context, name: []const u8, result: *const host_tools.Result, cancel: ?*provider.CancelToken) !void {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        const binding = self.host_binding orelse return;
        if (binding.accepted_result) |accepted| try accepted(binding.handler_context, context, name, result, cancel);
    }
    /// The participant worker is parked at a round boundary. Replace only
    /// prepared resources; retain its mutex, mailboxes and controller exchange.
    pub fn replacePrepared(self: *Bridge, next: *Bridge) !void {
        return self.replacePreparedImpl(next, false);
    }
    pub fn refreshQueriesOnly(self: *const Bridge) bool {
        // Set only by the test-mode app to exercise the native catalog flow.
        if (self.cleanup_test_release) |marker| if (std.c.access(marker.ptr, 0) != 0) return true;
        return self.cleanup_clear_pending or self.nativeCleanupPending();
    }
    pub fn nativeCleanupPending(self: *const Bridge) bool {
        if (self.retired.items.len != 0) return true;
        for (self.children.items) |child| if (child.adapter) |adapter| {
            if (adapter.vtable.impact(adapter.context, child.owner).ai != 0) return true;
        };
        return false;
    }
    /// The worker already admitted this exact catalog. Refuse a replacement
    /// that would silently remove tools from the request it prepared.
    pub fn replacePreparedExact(self: *Bridge, next: *Bridge) !void {
        return self.replacePreparedImpl(next, true);
    }
    fn replacePreparedImpl(self: *Bridge, next: *Bridge, exact: bool) !void {
        if (self.pending != null or self.controller != null or self.host_exchange != null or self.running != null) return error.ToolCleanupPending;
        if (exact and !next.queries_only and self.refreshQueriesOnly()) return error.ToolCleanupPending;
        self.clearPrepared() catch |err| {
            if (err != error.ToolCleanupPending) return err;
            if (exact and !next.queries_only) {
                // The worker staged a full catalog. Keep that unpublished and
                // stage a restricted one before moving the old capture.
                self.cleanup_clear_pending = true;
                return err;
            }
            try self.retainPrepared();
            if (!exact) try next.restrictToHostQueries();
        };
        if (self.refreshQueriesOnly() and !next.queries_only) try next.restrictToHostQueries();
        self.children.deinit(self.allocator);
        self.capture_arena.deinit();
        self.lock();
        self.children = next.children;
        next.children = .empty;
        self.table = next.table;
        next.table = null;
        self.wire = next.wire;
        next.wire = &.{};
        self.captured_scope = next.captured_scope;
        self.capability_fingerprint = next.capability_fingerprint;
        next.captured_scope = null;
        self.capture_arena = next.capture_arena;
        next.capture_arena = .init(next.allocator);
        self.roster = next.roster;
        self.roster_revision = next.roster_revision;
        self.policy = next.policy;
        self.execution_mode = next.execution_mode;
        self.policy_revision = next.policy_revision;
        self.shared_history = next.shared_history;
        self.host_binding = next.host_binding;
        next.host_binding = null;
        for (self.children.items) |child| child.invocation_context.output_context = if (self.output_store != null and self.host_binding != null) .{ .store = self.output_store.?, .conversation_id = self.host_binding.?.context.conversation_id, .owner = child.owner } else null;
        self.queries_only = next.queries_only;
        self.cleanup_clear_pending = false;
        self.pending_binding = null;
        self.mutex.unlock();
    }
    fn restrictToHostQueries(self: *Bridge) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const captured = try (self.captured_scope orelse return error.AssistantOwnerChanged).clone(arena.allocator());
        const roster = self.roster;
        const revision = self.roster_revision;
        var binding = self.host_binding orelse return error.InvalidHostAuthority;
        const contributions = restrictedContributions(binding);
        try self.clearPrepared();
        self.queries_only = true;
        binding.contributions = contributions;
        self.host_binding = binding;
        self.captured_scope = try captured.clone(self.capture_arena.allocator());
        self.roster = roster;
        self.roster_revision = revision;
        self.table = try tools.RequestTable.initWithHost(self.allocator, self.captured_scope.?, &.{}, &.{}, binding.context, binding.contributions);
        self.wire = try tools.providerDefinitions(&self.table.?, self.table.?.arena.allocator());
    }
    fn executeHost(raw: *anyopaque, invocation: host_tools.Invocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !host_tools.Result {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        self.emitHostStep(invocation, .assembling, "");
        const result = self.dispatchHost(invocation, allocator, cancel) catch |err| {
            self.emitHostStep(invocation, if (err == error.CancelledBeforeDispatch) .cancelled else .failed, @errorName(err));
            return err;
        };
        // The presentation can read this receipt while the worker still owns
        // its ledger. Keep the full execution result when the tool completes.
        const execution_result = @import("../ai/execution_result_projection.zig").supports(invocation.tool_id);
        const detail = if (result.status != .succeeded or execution_result) std.json.Stringify.valueAlloc(allocator, .{ .status = result.status, .content = result.blocks, .receipt = result.receipt }, .{}) catch null else null;
        defer if (detail) |value| allocator.free(value);
        const answer = if (result.status == .succeeded and @import("../ai/user_interaction.zig").supports(invocation.tool_id) and result.blocks.len == 1 and result.blocks[0] == .structured)
            result.blocks[0].structured
        else
            "";
        self.emitHostStep(invocation, switch (result.status) {
            .succeeded => .succeeded,
            .rejected => .rejected,
            .cancelled_unsent => .cancelled,
            else => .failed,
        }, detail orelse answer);
        return result;
    }
    fn dispatchHost(self: *Bridge, invocation: host_tools.Invocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !host_tools.Result {
        if (invocation.dispatch_fence) |fence| try fence.check();
        self.lock();
        const binding = self.host_binding;
        const stopped = self.stopped.load(.acquire);
        self.mutex.unlock();
        const current = binding orelse return error.ToolNotAvailable;
        if (stopped or !current.context.eql(invocation.context)) return error.ScopeChanged;
        if (std.mem.eql(u8, invocation.tool_id, cleanup_wait_id)) {
            if (!self.queries_only or invocation.authority != .conversation_context or invocation.context.binding != .group or invocation.context.child_origin != null) return error.ToolNotAvailable;
            return self.waitToolCleanup(invocation, allocator, cancel);
        }
        if (self.queries_only and !@import("../ai/host_queries.zig").supports(invocation.tool_id) and !@import("../ai/user_interaction.zig").supports(invocation.tool_id) and !(invocation.authority == .lifecycle and invocation.context.binding == .session and invocation.context.child_origin == null and std.mem.eql(u8, invocation.tool_id, "host.create_group"))) return error.ToolNotAvailable;
        if (current.invoke_worker) |worker_fn| return worker_fn(current.handler_context, self, invocation, allocator, cancel);
        return self.exchangeHost(invocation, allocator, cancel);
    }
    fn waitToolCleanup(self: *Bridge, invocation: host_tools.Invocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !host_tools.Result {
        const Probe = struct {
            bridge: *Bridge,
            context: host_tools.Context,
            pending: bool = true,
            fn check(raw: *anyopaque) !void {
                const value: *@This() = @ptrCast(@alignCast(raw));
                const live = value.bridge.host_binding orelse return error.ScopeChanged;
                if (!live.context.eql(value.context) or value.bridge.pending_binding != null or value.bridge.stopped.load(.acquire)) return error.ScopeChanged;
                if (live.validate_context) |validate| try validate(live.handler_context, value.context);
                value.pending = value.bridge.refreshQueriesOnly();
            }
        };
        self.emitHostStep(invocation, .running, "等待宿主释放旧工具资源");
        var probe: Probe = .{ .bridge = self, .context = invocation.context };
        const deadline = timeNow(self) + 15_000;
        const waiting = provider.CancelToken.beginResourceWait(cancel);
        defer waiting.end();
        while (true) {
            if (invocation.dispatch_fence) |fence| try fence.check();
            try self.callController(&probe, Probe.check, cancel);
            if (!probe.pending or timeNow(self) >= deadline) break;
            @import("../ai/retry.zig").wait(50, cancel) catch return error.CancelledBeforeDispatch;
        }
        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .state = if (probe.pending) "cleanup_pending" else "cleanup_released",
            .timed_out = probe.pending,
            .catalog_refresh = if (probe.pending) "blocked" else "next_round_same_task",
        }, .{});
        errdefer allocator.free(body);
        const blocks = try allocator.alloc(host_tools.Block, 1);
        blocks[0] = .{ .structured = body };
        return .{ .status = .succeeded, .blocks = blocks, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
    }
    pub fn queryHost(self: *Bridge, invocation: host_tools.Invocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !host_tools.Result {
        return self.exchangeHost(invocation, allocator, cancel);
    }
    pub fn readBatchOutput(self: *Bridge, app: *Application.ApplicationHost, invocation: host_tools.Invocation, a: std.mem.Allocator) !host_tools.Result {
        const batch = @import("../ai/batch_output.zig");
        const parsed = try batch.parse(a, invocation.arguments);
        defer parsed.deinit();
        const store = self.output_store orelse return error.OutputExpired;
        const source = try store.source(invocation.context.conversation_id, parsed.value.output_ref);
        _ = try (self.captured_scope orelse return error.ScopeChanged).validate(&.{@backingInt(source.session_id)});
        const child = for (self.children.items) |item| {
            if (item.owner.eql(source)) break item;
        } else return error.StaleReference;
        const manifest = app.sessions.manifestFor(source) orelse return error.StaleReference;
        if (!manifest.integration.ai or app.sessions.queryService(source, .exec) != .available) return error.CapabilityUnavailable;
        const allowed = for (child.member.bindings) |binding| {
            if (std.mem.eql(u8, binding.definition_id, "run_command")) break true;
        } else false;
        if (!allowed) return error.PermissionDenied;
        const body = try store.read(invocation.context.conversation_id, parsed.value, a);
        errdefer a.free(body);
        const blocks = try a.alloc(host_tools.Block, 1);
        blocks[0] = .{ .structured = body };
        return .{ .status = .succeeded, .blocks = blocks, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
    }
    /// A busy lock or a live mailbox cannot prove Task resource settlement.
    pub fn quiescent(self: *Bridge) ?bool {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock();
        return self.pending == null and self.controller == null and self.running == null and self.host_exchange == null and self.controller_task == null;
    }
    /// A tool worker may ask for a bounded controller operation, but callbacks
    /// only validate/prepare/commit/enqueue; they must never join that worker.
    pub fn callController(self: *Bridge, context: *anyopaque, invoke_fn: *const fn (*anyopaque) anyerror!void, cancel: ?*provider.CancelToken) !void {
        var task: ControllerTask = .{ .context = context, .invoke = invoke_fn };
        defer task.event.deinit();
        self.lock();
        if (self.controller_task != null or self.stopped.load(.acquire)) {
            self.mutex.unlock();
            return error.CancelledBeforeDispatch;
        }
        self.controller_task = &task;
        self.mutex.unlock();
        @import("../platform/presentation_wakeup.zig").notify();
        defer {
            self.lock();
            self.controller_task = null;
            self.mutex.unlock();
        }
        while (true) {
            self.lock();
            if (task.ready) {
                self.mutex.unlock();
                break;
            }
            if (!task.processing and (self.stopped.load(.acquire) or (if (cancel) |value| value.isCancelled() else false))) {
                self.mutex.unlock();
                return error.CancelledBeforeDispatch;
            }
            self.mutex.unlock();
            _ = task.event.timedWaitMs(20);
        }
        if (task.failure) |err| return err;
    }
    /// Called by the tool worker after an occupied preflight. Each probe is a
    /// short UI-thread call; waiting itself never blocks the UI scheduler.
    pub fn waitOccupiedPreflight(self: *Bridge, context: *anyopaque, invoke_fn: *const fn (*anyopaque) anyerror!void, invocation: host_tools.Invocation, cancel: ?*provider.CancelToken, timeout_ms: u32) !void {
        const start = @import("../platform/realtime.zig").monotonicNs();
        const deadline = start + @as(i128, @min(timeout_ms, 30000)) * std.time.ns_per_ms;
        while (true) {
            if (self.stopped.load(.acquire) or (if (cancel) |token| token.isCancelled() else false)) return error.CancelledBeforeDispatch;
            if (invocation.dispatch_fence) |fence| try fence.check();
            if (@import("../platform/realtime.zig").monotonicNs() >= deadline) return error.TerminalWaitTimedOut;
            self.callController(context, invoke_fn, cancel) catch |err| {
                // After a proven occupied interval, SSH may release its lease
                // before the next prompt arrives. Keep observing the pinned
                // shell within the same deadline; never attach automatically.
                if (err != error.TerminalBusy and err != error.WorkerBusy and err != error.ShellPromptNotObserved) return err;
                var duration: std.c.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
                _ = std.c.nanosleep(&duration, null);
                continue;
            };
            if (self.stopped.load(.acquire) or (if (cancel) |token| token.isCancelled() else false)) return error.CancelledBeforeDispatch;
            if (invocation.dispatch_fence) |fence| try fence.check();
            if (@import("../platform/realtime.zig").monotonicNs() >= deadline) return error.TerminalWaitTimedOut;
            return;
        }
    }
    fn pumpControllerTask(self: *Bridge) void {
        self.lock();
        const task = self.controller_task orelse {
            self.mutex.unlock();
            return;
        };
        if (task.ready or task.processing) {
            self.mutex.unlock();
            return;
        }
        task.processing = true;
        self.mutex.unlock();
        const result = task.invoke(task.context);
        self.lock();
        if (result) |_| {} else |err| task.failure = err;
        task.ready = true;
        task.event.set();
        self.mutex.unlock();
    }
    pub fn bindingChanged(self: *Bridge, owner: scope.Owner) void {
        self.lock();
        defer self.mutex.unlock();
        if (self.captured_scope) |captured| {
            if (captured.owner.eql(owner)) return;
        }
        self.pending_binding = owner;
        for (self.children.items) |child| releaseAutomation(child, true);
    }
    pub fn hostExecutionStarted(self: *Bridge, invocation: host_tools.Invocation) void {
        if (invocation.terminal_target != null) {
            self.lock();
            const running = self.running;
            self.mutex.unlock();
            if (running) |current| {
                self.emitStep(current, .running, "");
                return;
            }
        }
        self.emitHostStep(invocation, .running, "");
    }
    /// Public for the conflict arbiter: a host-side suspension must surface
    /// the same approval-stage step event as a broker approval wait.
    pub fn emitHostStep(self: *Bridge, invocation: host_tools.Invocation, phase: @import("../ai/step_events.zig").Phase, detail: []const u8) void {
        const events = self.events orelse return;
        events.push(.{ .call_id = invocation.call_id, .name = invocation.tool_id, .command = invocation.arguments_json, .detail = detail, .phase = phase, .at_ms = @intCast(timeNow(self)) }) catch {};
    }
    fn exchangeHost(self: *Bridge, invocation: host_tools.Invocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !host_tools.Result {
        var exchange: HostExchange = .{ .invocation = invocation, .allocator = allocator, .cancel = cancel };
        defer exchange.event.deinit();
        self.lock();
        const binding = self.host_binding orelse {
            self.mutex.unlock();
            return error.ToolNotAvailable;
        };
        if (self.host_exchange != null or self.stopped.load(.acquire) or !binding.context.eql(invocation.context)) {
            self.mutex.unlock();
            return error.ScopeChanged;
        }
        self.host_exchange = &exchange;
        self.mutex.unlock();
        @import("../platform/presentation_wakeup.zig").notify();
        defer {
            self.lock();
            self.host_exchange = null;
            self.mutex.unlock();
        }
        while (true) {
            self.lock();
            if (exchange.ready) {
                self.mutex.unlock();
                break;
            }
            if (!exchange.processing and (self.stopped.load(.acquire) or (if (cancel) |token| token.isCancelled() else false))) {
                self.mutex.unlock();
                return error.CancelledBeforeDispatch;
            }
            self.mutex.unlock();
            _ = exchange.event.timedWaitMs(20);
        }
        if (exchange.failure) |err| return err;
        return exchange.result orelse error.ToolOutcomeUnknown;
    }
    fn pumpHost(self: *Bridge) void {
        self.lock();
        const current = self.host_exchange orelse {
            self.mutex.unlock();
            return;
        };
        if (current.ready or current.processing) {
            self.mutex.unlock();
            return;
        }
        const binding = self.host_binding orelse {
            current.failure = error.ScopeChanged;
            current.ready = true;
            current.event.set();
            self.mutex.unlock();
            return;
        };
        if (self.stopped.load(.acquire) or (if (current.cancel) |token| token.isCancelled() else false) or !binding.context.eql(current.invocation.context)) {
            current.failure = error.CancelledBeforeDispatch;
            current.ready = true;
            current.event.set();
            self.mutex.unlock();
            return;
        }
        current.processing = true;
        self.mutex.unlock();
        // A controller callback must never run while the worker's exchange
        // mutex is held. Read-only callbacks cannot stop/join this worker.
        const result = binding.invoke(binding.handler_context, current.invocation, current.allocator);
        self.lock();
        if (result) |value| current.result = value else |err| current.failure = err;
        current.ready = true;
        current.event.set();
        self.mutex.unlock();
    }
    fn unsupportedLegacy(_: *anyopaque, _: loop.Invocation, _: std.mem.Allocator, _: ?*provider.CancelToken) !loop.Outcome {
        return error.ToolNotInRequest;
    }
    fn executeDynamic(raw: *anyopaque, invocation: tools.DynamicInvocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) ![]tools.ToolResult {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        return self.executeDynamicInner(invocation, allocator, cancel) catch |err| {
            self.emitStep(invocation, if (err == error.CancelledBeforeDispatch or (if (cancel) |token| token.isCancelled() else false)) .cancelled else .failed, @errorName(err));
            return err;
        };
    }
    fn executeDynamicInner(self: *Bridge, invocation: tools.DynamicInvocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) ![]tools.ToolResult {
        if (self.queries_only) return error.ToolNotAvailable;
        const batch_command = std.mem.eql(u8, invocation.parsed.entry.definition.id, "run_command");
        if (batch_command and self.execution_mode == .interactive and (self.route_broker == null or invocation.parsed.targets.len != 1)) return error.ModeConflict;
        _ = self.validation_arena.reset(.retain_capacity);
        self.lock();
        self.running = invocation;
        self.mutex.unlock();
        defer {
            self.lock();
            self.running = null;
            self.mutex.unlock();
        }
        for (self.children.items) |child| child.invocation_context.cancel = cancel;
        // The active run lends this token; prepared adapters outlive the run.
        defer for (self.children.items) |child| {
            child.invocation_context.cancel = null;
        };
        self.emitStep(invocation, .assembling, "");
        if (self.host_binding) |binding| {
            if (binding.managed_local_files) {
                if (terminal_files.managedHostId(invocation.parsed.entry.definition.id)) |host_id| {
                    const target = try terminalTarget(invocation);
                    if (std.mem.eql(u8, target.binding.plugin_id, "local")) {
                        const results = try self.executeManagedTerminal(binding, invocation, target.owner, host_id, allocator, cancel);
                        self.emitDynamicResults(invocation, results, allocator);
                        return results;
                    }
                    // A mixed request advertises Local fields for Local IDs.
                    // SSH continues to enforce its original schema and token.
                    terminal_files.validateLegacyArguments(allocator, invocation.parsed.entry.definition.id, invocation.parsed.json.value, invocation.arguments.len) catch |err| {
                        const results = try rejectedTerminal(allocator, invocation, target.owner, err);
                        self.emitDynamicResults(invocation, results, allocator);
                        return results;
                    };
                }
            }
        }
        var route_subject: approvals.Subject = undefined;
        var route_label: [128]u8 = undefined;
        var route_invocation: host_tools.Invocation = undefined;
        var route_permit: ?approvals.Permit = null;
        defer {
            self.active_route = null;
            self.batch_fallback_active = false;
            if (route_permit) |permit| self.route_broker.?.finish(permit);
        }
        if (batch_command and invocation.table.captured_scope.owner == .group and self.host_binding != null) {
            try tools.preflight(invocation.table, invocation.parsed, try liveScope(self), try liveMembers(self));
            const command = invocation.parsed.json.value.object.get("command") orelse return error.InvalidToolArguments;
            if (command != .string) return error.InvalidToolArguments;
            const normalized = try @import("../host/terminal_execution.zig").normalizeCommand(allocator, command.string);
            defer allocator.free(normalized);
            var owners: [scope.max_targets]identity.SessionHandle = undefined;
            for (invocation.parsed.targets.slice(), owners[0..invocation.parsed.targets.len]) |id, *owner| {
                owner.* = for (invocation.parsed.entry.targets) |entry| {
                    if (@backingInt(entry.owner.session_id) == id) break entry.owner;
                } else return error.ToolCapabilityUnavailable;
            }
            var check: BatchTargetCheck = .{ .bridge = self, .operation = invocation.operation_id, .targets = owners[0..invocation.parsed.targets.len], .command = @import("../host/terminal_execution.zig").digest(normalized) };
            try self.callController(&check, BatchTargetCheck.run, cancel);
        }
        if (batch_command and self.route_broker != null) {
            // Check target and capability before showing a route card.
            try tools.preflight(invocation.table, invocation.parsed, try liveScope(self), try liveMembers(self));
            _ = try tools.callNeedsApproval(invocation.parsed, self.permissionPolicy(), invocation.table.captured_scope.owner == .group);
            if (invocation.parsed.targets.len != 1) {
                if (self.execution_mode == .ask or self.route_broker.?.execution_route.followupSnapshot() != null) return error.TargetSelectionRequired;
            } else {
                const id = invocation.parsed.targets.slice()[0];
                const target = for (invocation.parsed.entry.targets) |entry| {
                    if (@backingInt(entry.owner.session_id) == id) break entry.owner;
                } else return error.ToolCapabilityUnavailable;
                const command_value = invocation.parsed.json.value.object.get("command") orelse return error.InvalidToolArguments;
                if (command_value != .string) return error.InvalidToolArguments;
                const binding = self.host_binding orelse return error.InvalidHostAuthority;
                route_invocation = .{ .context = binding.context, .authority = .execution_control, .operation_id = invocation.operation_id, .turn_id = invocation.turn_id, .call_id = invocation.call_id, .tool_id = "run_command", .arguments = invocation.parsed.json.value, .arguments_json = invocation.arguments, .arguments_hash = invocation.parsed.arguments_hash, .canonical_arguments_hash = try @import("../ai/canonical_arguments.zig").digest(allocator, invocation.parsed.json.value) };
                route_subject = .{ .kind = .terminal_command, .target = try std.fmt.bufPrint(&route_label, "会话 #{d} · generation {d}", .{ @backingInt(target.session_id), target.generation }), .detail = command_value.string };
                var fallback_allowed = false;
                if (self.execution_mode == .interactive and self.interactive_batch_fallback) {
                    const normalized = try @import("../host/terminal_execution.zig").normalizeCommand(allocator, command_value.string);
                    defer allocator.free(normalized);
                    var check: BatchFallbackCheck = .{ .bridge = self, .owner = target, .operation = invocation.operation_id, .command = @import("../host/terminal_execution.zig").digest(normalized) };
                    try self.callController(&check, BatchFallbackCheck.run, cancel);
                    fallback_allowed = check.occupied;
                }
                if (try self.prepareHostRouteWithFallback(route_invocation, &route_subject, target, .batch, fallback_allowed, allocator)) |changed| return try self.dynamicRouteResult(invocation, target, changed, allocator);
                self.batch_fallback_active = self.execution_mode == .interactive and fallback_allowed;
                if (self.execution_mode == .ask or route_subject.route.?.choice.route == .batch and self.route_broker.?.execution_route.resolve(binding.context, target, command_value.string, .batch).trusted) {
                    const permit = try self.requestHostRoute(route_invocation, route_subject, allocator, cancel);
                    route_permit = permit;
                    if (try self.hostRouteChange(route_invocation, route_subject, permit, allocator)) |changed| return try self.dynamicRouteResult(invocation, target, changed, allocator);
                    self.active_route = .{ .permit = permit, .invocation = route_invocation, .subject = route_subject };
                }
            }
        }
        const runtime: tools.Runtime = .{ .context = self, .live_scope = liveScope, .live_members = liveMembers, .current_policy = currentPolicy, .now_ms = timeNow, .approval = askApproval, .operations = self.operationHistory(), .invoke = invoke };
        if (route_permit != null) {
            const target = route_subject.route.?.target;
            self.consumeHostRoute(route_invocation, target, route_subject.detail);
        }
        const results = try runtime.execute(invocation, allocator, cancel);
        self.emitDynamicResults(invocation, results, allocator);
        return results;
    }

    fn terminalTarget(invocation: tools.DynamicInvocation) !tools.TargetBinding {
        if (invocation.parsed.targets.len != 1) return error.InvalidTargetCount;
        const id = invocation.parsed.targets.slice()[0];
        for (invocation.parsed.entry.targets) |target| {
            if (@backingInt(target.owner.session_id) == id) return target;
        }
        return error.ToolCapabilityUnavailable;
    }

    /// Recheck the exact session target and service generation while the
    /// shared host service prepares the operation and again before dispatch.
    pub fn validateManagedTerminal(self: *Bridge, owner: identity.SessionHandle) !void {
        self.lock();
        defer self.mutex.unlock();
        if (self.stopped.load(.acquire) or self.queries_only) return error.CancelledBeforeDispatch;
        const binding = self.host_binding orelse return error.ScopeChanged;
        if (!binding.managed_local_files or binding.invoke_worker == null) return error.ToolNotAvailable;
        const running = self.running orelse return error.ScopeChanged;
        const context = running.table.host_context orelse return error.ScopeChanged;
        if (!context.eql(binding.context)) return error.ScopeChanged;
        const target = try terminalTarget(running);
        if (!target.owner.eql(owner) or !std.mem.eql(u8, target.binding.plugin_id, "local")) return error.StaleToolAuthority;
        if (terminal_files.managedContribution(binding.contributions, running.parsed.entry.definition.id) == null) return error.ToolNotAvailable;
        if (running.dispatch_fence) |fence| try fence.check();
        var current_scope = self.captured_scope orelse return error.ScopeChanged;
        if (self.pending_binding) |pending| current_scope.owner = pending;
        const member = for (self.children.items) |child| {
            if (!child.owner.eql(owner)) continue;
            if (child.managed_file_revoked) return error.ToolExecutionDenied;
            break child.member;
        } else return error.StaleToolAuthority;
        try tools.preflight(running.table, running.parsed, current_scope, &.{member});
        // The host broker owns confirmation against prepared file evidence.
        // The terminal's independent permission check still gates access.
        _ = try tools.callNeedsApproval(running.parsed, self.permissionPolicy(), current_scope.owner == .group);
    }

    fn executeManagedTerminal(self: *Bridge, binding: HostBinding, invocation: tools.DynamicInvocation, owner: identity.SessionHandle, host_id: []const u8, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) ![]tools.ToolResult {
        self.validateManagedTerminal(owner) catch |err| return rejectedTerminal(allocator, invocation, owner, err);
        if (cancel) |token| if (token.isCancelled()) return rejectedTerminal(allocator, invocation, owner, error.CancelledBeforeDispatch);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var arguments: std.json.Value = .{ .object = .empty };
        var fields = invocation.parsed.json.value.object.iterator();
        while (fields.next()) |field| {
            if (!std.mem.eql(u8, field.key_ptr.*, "session_ids")) try arguments.object.put(a, field.key_ptr.*, field.value_ptr.*);
        }
        if (std.mem.eql(u8, host_id, "host.local_write_text") and !arguments.object.contains("mode")) {
            try arguments.object.put(a, "mode", .{ .string = "create" });
        }
        if ((std.mem.eql(u8, host_id, "host.local_write_text") or std.mem.eql(u8, host_id, "host.local_edit_text")) and !arguments.object.contains("request_key") and invocation.call_id.len != 0) {
            const derived = tools.deriveRequestKey(invocation.call_id);
            try arguments.object.put(a, "request_key", .{ .string = try a.dupe(u8, &derived) });
        }
        const contribution = terminal_files.managedContribution(binding.contributions, invocation.parsed.entry.definition.id) orelse return rejectedTerminal(allocator, invocation, owner, error.ToolNotAvailable);
        const encoded = try std.json.Stringify.valueAlloc(a, arguments, .{});
        if (encoded.len > contribution.definition.max_argument_bytes) return rejectedTerminal(allocator, invocation, owner, error.InvalidToolArguments);
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, a, contribution.definition.schema, .{});
        tools.validateArguments(schema, arguments) catch |err| return rejectedTerminal(allocator, invocation, owner, err);
        if (contribution.definition.validate) |validate| validate(arguments) catch |err| return rejectedTerminal(allocator, invocation, owner, err);
        var raw_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(encoded, &raw_hash, .{});
        const request: host_tools.Invocation = .{
            .dispatch_fence = invocation.dispatch_fence,
            .workspace_revision = invocation.workspace_revision,
            .terminal_target = owner,
            .context = binding.context,
            .authority = .local_files,
            .operation_id = invocation.operation_id,
            .turn_id = invocation.turn_id,
            .call_id = invocation.call_id,
            .tool_id = host_id,
            .arguments = arguments,
            .arguments_json = encoded,
            .arguments_hash = raw_hash,
            .canonical_arguments_hash = try @import("../ai/canonical_arguments.zig").digest(a, arguments),
        };
        var result = self.dispatchHost(request, allocator, cancel) catch |err| switch (err) {
            error.ScopeChanged, error.CancelledBeforeDispatch, error.ToolNotAvailable, error.ToolExecutionDenied, error.PermissionDenied, error.StaleToolAuthority, error.WorkspaceChanged, error.ToolApprovalRejected => return rejectedTerminal(allocator, invocation, owner, err),
            else => return err,
        };
        defer result.deinit(allocator);
        try result.validate(request.context, request.operation_id);
        if (result.images.len != 0) return error.InvalidHostToolResult;
        const results = try allocator.alloc(tools.ToolResult, 1);
        errdefer allocator.free(results);
        const blocks = try allocator.alloc(tools.ContentBlock, result.blocks.len);
        for (result.blocks, blocks) |block, *out| out.* = switch (block) {
            .text => |value| .{ .text = value },
            .structured => |value| .{ .structured = value },
        };
        allocator.free(result.blocks);
        result.blocks = &.{};
        results[0] = .{ .status = result.status, .blocks = blocks, .managed_local_file = true, .receipt = .{
            .owner = owner,
            .operation_id = request.operation_id,
            .local_released = result.receipt.local_released,
            .remote_effect_unknown = result.receipt.remote_effect_unknown,
        } };
        @import("../ai/tool_trace.zig").emit(.{ .event = "dynamic_result", .call_id = invocation.call_id, .tool_id = invocation.parsed.entry.definition.id, .owner = owner, .operation_id = request.operation_id, .status = result.status, .local_released = result.receipt.local_released, .remote_effect_unknown = result.receipt.remote_effect_unknown });
        return results;
    }

    fn rejectedTerminal(allocator: std.mem.Allocator, invocation: tools.DynamicInvocation, owner: identity.SessionHandle, reason: anyerror) ![]tools.ToolResult {
        const results = try allocator.alloc(tools.ToolResult, 1);
        errdefer allocator.free(results);
        const blocks = try allocator.alloc(tools.ContentBlock, 1);
        errdefer allocator.free(blocks);
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .error_code = @errorName(reason), .side_effect_started = false, .committed = false }, .{});
        blocks[0] = .{ .structured = body };
        results[0] = .{
            .status = if (reason == error.CancelledBeforeDispatch) .cancelled_unsent else .rejected,
            .blocks = blocks,
            .receipt = .{ .owner = owner, .operation_id = invocation.operation_id },
        };
        return results;
    }

    fn emitDynamicResults(self: *Bridge, invocation: tools.DynamicInvocation, results: []const tools.ToolResult, allocator: std.mem.Allocator) void {
        var detail: std.ArrayList(u8) = .empty;
        defer detail.deinit(allocator);
        var phase: @import("../ai/step_events.zig").Phase = .succeeded;
        for (results) |result| {
            if (result.status != .succeeded) phase = if (result.status == .rejected) .rejected else if (result.status == .cancelled_unsent) .cancelled else .failed;
            const label = std.fmt.allocPrint(allocator, "#{d} · {s}\n", .{ @backingInt(result.receipt.owner.session_id), @tagName(result.status) }) catch "";
            defer if (label.len != 0) allocator.free(label);
            detail.appendSlice(allocator, label) catch {};
            for (result.blocks) |block| switch (block) {
                .text, .structured => |bytes| {
                    detail.appendSlice(allocator, bytes) catch {};
                    detail.append(allocator, '\n') catch {};
                },
                else => {},
            };
        }
        self.emitStep(invocation, phase, detail.items);
    }
    fn dynamicRouteResult(self: *Bridge, invocation: tools.DynamicInvocation, target: identity.SessionHandle, changed: host_tools.Result, allocator: std.mem.Allocator) ![]tools.ToolResult {
        var owned = changed;
        defer owned.deinit(allocator);
        // A route change returns before Runtime.execute. Publish its real
        // unsent receipt too, rather than leaving the plan's arguments as error.
        const detail = try std.json.Stringify.valueAlloc(allocator, .{ .status = changed.status, .content = changed.blocks, .receipt = changed.receipt }, .{});
        defer allocator.free(detail);
        self.emitStep(invocation, .cancelled, detail);
        const blocks = try allocator.alloc(tools.ContentBlock, changed.blocks.len);
        errdefer allocator.free(blocks);
        for (changed.blocks, blocks) |block, *output| output.* = switch (block) {
            .structured => |value| .{ .structured = try allocator.dupe(u8, value) },
            .text => |value| .{ .text = try allocator.dupe(u8, value) },
        };
        const results = try allocator.alloc(tools.ToolResult, 1);
        results[0] = .{ .status = .cancelled_unsent, .blocks = blocks, .receipt = .{ .owner = target, .operation_id = invocation.operation_id } };
        return results;
    }
    fn emitStep(self: *Bridge, invocation: tools.DynamicInvocation, phase: @import("../ai/step_events.zig").Phase, detail: []const u8) void {
        const events = self.events orelse return;
        const name = invocation.parsed.entry.definition.id;
        const args = invocation.parsed.json.value;
        const command = if (args == .object) blk: {
            for ([_][]const u8{ "command", "path" }) |key| if (args.object.get(key)) |value| if (value == .string) break :blk value.string;
            break :blk invocation.arguments;
        } else invocation.arguments;
        events.push(.{ .call_id = invocation.call_id, .name = name, .command = command, .detail = detail, .phase = phase, .at_ms = @intCast(timeNow(self)) }) catch {};
    }
    fn liveScope(raw: *anyopaque) !scope.Scope {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        if (self.stopped.load(.acquire)) return error.CancelledBeforeDispatch;
        self.lock();
        defer self.mutex.unlock();
        var captured = self.captured_scope orelse return error.AssistantOwnerChanged;
        if (self.pending_binding) |owner| captured.owner = owner;
        return captured;
    }
    fn liveMembers(raw: *anyopaque) ![]const tools.Member {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.mutex.unlock();
        const a = self.validation_arena.allocator();
        const members = try a.alloc(tools.Member, self.children.items.len);
        for (self.children.items, members) |child, *member| {
            member.* = child.member;
            member.services = try a.dupe(typed.Binding, child.member.services);
        }
        return members;
    }
    fn currentPolicy(raw: *anyopaque) tools.Policy {
        return @as(*Bridge, @ptrCast(@alignCast(raw))).permissionPolicy();
    }
    fn timeNow(_: *anyopaque) i64 {
        return @intCast(@divTrunc(@import("../platform/realtime.zig").monotonicNs(), std.time.ns_per_ms));
    }
    fn askApproval(raw: *anyopaque, invocation: tools.DynamicInvocation, ticket: *tools.ApprovalTicket, cancel: ?*provider.CancelToken) !bool {
        if (invocation.dispatch_fence) |fence| try fence.check();
        const waiting = provider.CancelToken.beginUserWait(cancel);
        defer waiting.end();
        const self: *Bridge = @ptrCast(@alignCast(raw));
        if (self.active_route) |route| {
            if (!std.mem.eql(u8, &ticket.arguments_hash, &route.invocation.arguments_hash)) return error.StaleApproval;
            const broker = self.route_broker.?;
            while (true) {
                try broker.waitForDecision(route.permit, cancel);
                if (self.stopped.load(.acquire)) return error.CancelledBeforeDispatch;
                if (invocation.dispatch_fence) |fence| try fence.check();
                switch (broker.authorizeSubject(route.permit, route.invocation, route.subject, self.policy_revision)) {
                    .approval_required => continue,
                    .allow => {
                        ticket.policy_bypass = broker.approvalIsAutomatic(route.permit) catch |err| {
                            if (err == error.StaleApproval) continue;
                            return err;
                        };
                        return true;
                    },
                    else => return error.ScopeChanged,
                }
            }
        }
        self.lock();
        if (self.pending != null or self.stopped.load(.acquire)) {
            self.mutex.unlock();
            return error.CancelledBeforeDispatch;
        }
        self.sequence = try identity.advance(self.sequence +| @intFromBool(self.sequence == 0));
        var exchange: ApprovalExchange = .{ .invocation = invocation, .ticket = ticket, .sequence = self.sequence };
        defer exchange.event.deinit();
        self.pending = &exchange;
        self.emitStep(invocation, .approval, "等待用户确认");
        @import("../ai/tool_trace.zig").emit(.{ .event = "dynamic_approval_pending", .call_id = invocation.call_id, .tool_id = invocation.parsed.entry.definition.id, .owner = invocation.table.captured_scope.owner, .sequence = exchange.sequence, .arguments_hash = std.fmt.bytesToHex(ticket.arguments_hash, .lower), .expires_at_ms = ticket.expires_at_ms });
        self.mutex.unlock();
        @import("../platform/presentation_wakeup.zig").notify();
        defer {
            self.lock();
            self.pending = null;
            self.mutex.unlock();
        }
        while (true) {
            if (invocation.dispatch_fence) |fence| try fence.check();
            const decision = decision: {
                self.lock();
                defer self.mutex.unlock();
                const captured = self.captured_scope orelse return error.ScopeChanged;
                if (self.pending_binding != null or !captured.owner.eql(invocation.table.captured_scope.owner)) return error.ScopeChanged;
                for (ticket.targets[0..ticket.len]) |target| {
                    const member = for (self.children.items) |child| {
                        if (child.owner.eql(target.owner)) break child.member;
                    } else return error.StaleToolAuthority;
                    if (!member.authorized or member.capability_revision != target.capability_revision or member.policy_revision != target.policy_revision) return error.StaleToolAuthority;
                }
                if (exchange.decision == .pending and !try tools.callNeedsApproval(invocation.parsed, self.permissionPolicy(), invocation.table.captured_scope.owner == .group)) {
                    ticket.policy_bypass = true;
                    exchange.decision = .approved;
                }
                break :decision exchange.decision;
            };
            if (self.stopped.load(.acquire) or (if (cancel) |token| token.isCancelled() else false)) return error.CancelledBeforeDispatch;
            switch (decision) {
                .approved => return true,
                .rejected => return false,
                .pending => _ = exchange.event.timedWaitMs(20),
            }
        }
    }
    pub fn pendingApproval(self: *Bridge) ?Approval {
        self.lock();
        defer self.mutex.unlock();
        const current = self.pending orelse return null;
        if (current.decision != .pending or self.stopped.load(.acquire)) return null;
        const group = current.invocation.table.captured_scope.owner == .group;
        var target_writer: std.Io.Writer = .fixed(&self.approval_target);
        for (current.ticket.targets[0..current.ticket.len], 0..) |target, index| {
            var label: []const u8 = "会话";
            for (self.children.items) |child| if (child.owner.eql(target.owner)) {
                label = if (child.adapter) |adapter| adapter.vtable.label(adapter.context) else child.member.plugin_id;
                break;
            };
            if (index != 0) target_writer.writeAll("、") catch {};
            target_writer.writeAll(label) catch {};
            if (group) target_writer.print(" · #{d}", .{@backingInt(target.owner.session_id)}) catch {};
        }
        const tool_id = current.invocation.parsed.entry.definition.id;
        const arguments = current.invocation.parsed.json.value;
        const command = if (std.mem.eql(u8, tool_id, "run_command") and arguments == .object) blk: {
            const value = arguments.object.get("command") orelse break :blk current.invocation.arguments;
            break :blk if (value == .string) value.string else current.invocation.arguments;
        } else current.invocation.arguments;
        return .{ .expired = false, .group = group, .target = target_writer.buffered(), .tool_id = tool_id, .owner = current.ticket.targets[0].owner, .cwd = null, .sequence = current.sequence, .arguments_hash = current.invocation.parsed.arguments_hash, .command = command, .call_id = current.invocation.call_id };
    }
    pub fn decide(self: *Bridge, sequence: u64, hash: [32]u8, approved: bool) !void {
        self.lock();
        defer self.mutex.unlock();
        const current = self.pending orelse return error.StaleApproval;
        if (current.sequence != sequence or current.decision != .pending or !std.mem.eql(u8, &hash, &current.ticket.arguments_hash) or self.stopped.load(.acquire)) return error.StaleApproval;
        current.decision = if (approved) .approved else .rejected;
        current.event.set();
        self.emitStep(current.invocation, if (approved) .approved else .rejected, if (approved) "用户已批准" else "用户已拒绝");
        @import("../ai/tool_trace.zig").emit(.{ .event = "dynamic_approval_decision", .call_id = current.invocation.call_id, .tool_id = current.invocation.parsed.entry.definition.id, .sequence = sequence, .approved = approved, .arguments_hash = std.fmt.bytesToHex(hash, .lower) });
    }
    const BatchTargetCheck = struct {
        bridge: *Bridge,
        operation: u64,
        targets: []const identity.SessionHandle,
        command: [32]u8,

        fn run(raw: *anyopaque) !void {
            const check: *@This() = @ptrCast(@alignCast(raw));
            const binding = check.bridge.host_binding orelse return error.ScopeChanged;
            const app = check.bridge.reconnect_app orelse return error.ScopeChanged;
            for (check.targets) |owner| try check.bridge.checkCommandTarget(app, binding.context, check.operation, owner, check.command);
        }
    };

    const BatchFallbackCheck = struct {
        bridge: *Bridge,
        owner: identity.SessionHandle,
        operation: u64,
        command: [32]u8,
        occupied: bool = false,

        fn run(raw: *anyopaque) !void {
            const check: *@This() = @ptrCast(@alignCast(raw));
            const binding = check.bridge.host_binding orelse return error.ScopeChanged;
            const app = check.bridge.reconnect_app orelse return error.ScopeChanged;
            try check.bridge.checkCommandTarget(app, binding.context, check.operation, check.owner, check.command);
            const legacy_id = app.legacyForHandle(check.owner) orelse return error.StaleReference;
            const state = app.sessions.queryState(check.owner) orelse return error.StaleReference;
            const tab = app.workspace.sessionTab(legacy_id) orelse return error.StaleReference;
            if (!tab.content_owner.eql(.{ .session = check.owner }) or tab.generation != check.owner.generation or tab.archived or tab.closing or tab.failed or tab.owned_pending) return error.StaleReference;
            if (state.lifecycle != .ready and state.lifecycle != .attached) return error.SessionNotReady;
            const service = if (tab.terminal) |view| if (view.terminal_surface) |surface| blk: {
                if (!surface.owner.eql(check.owner)) return error.StaleReference;
                break :blk surface.composite.raw;
            } else if (tab.runtime) |runtime| try runtime.terminalService() else return error.IntegrationUnavailable else if (tab.runtime) |runtime| try runtime.terminalService() else return error.IntegrationUnavailable;
            if (service.binding.kind != .terminal or service.binding.resource_owner != .session or !service.binding.resource_owner.session.eql(check.owner) or !app.sessions.bindingIsLive(service.binding)) return error.StaleBinding;
            const snapshot = try service.executionSnapshot();
            if (!snapshot.owner.eql(check.owner)) return error.StaleReference;
            check.occupied = interactiveBatchOccupied(snapshot);
        }
    };

    fn invoke(raw: *anyopaque, target: tools.TargetBinding, request: tools.Invocation, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !tools.ToolResult {
        const self: *Bridge = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, request.tool_id, "run_command")) {
            if (self.batch_fallback_active) {
                const command = request.arguments.object.get("command") orelse return error.InvalidToolArguments;
                if (command != .string) return error.InvalidToolArguments;
                const normalized = try @import("../host/terminal_execution.zig").normalizeCommand(allocator, command.string);
                defer allocator.free(normalized);
                var check: BatchFallbackCheck = .{ .bridge = self, .owner = target.owner, .operation = request.operation_id, .command = @import("../host/terminal_execution.zig").digest(normalized) };
                try self.callController(&check, BatchFallbackCheck.run, cancel);
                if (!self.interactive_batch_fallback or !check.occupied) return error.ModeConflict;
            }
            if (self.host_binding != null and self.host_binding.?.context.binding == .group) {
                const command = request.arguments.object.get("command") orelse return error.InvalidToolArguments;
                if (command != .string) return error.InvalidToolArguments;
                const normalized = try @import("../host/terminal_execution.zig").normalizeCommand(allocator, command.string);
                defer allocator.free(normalized);
                var check: BatchTargetCheck = .{ .bridge = self, .targets = &.{target.owner}, .operation = request.operation_id, .command = @import("../host/terminal_execution.zig").digest(normalized) };
                try self.callController(&check, BatchTargetCheck.run, cancel);
            }
        }
        if (target.binding.execution == .worker) {
            if (self.stopped.load(.acquire) or (if (cancel) |token| token.isCancelled() else false)) return error.CancelledBeforeDispatch;
            {
                self.lock();
                defer self.mutex.unlock();
                if (self.running) |running| {
                    if (running.dispatch_fence) |fence| try fence.check();
                    const captured = self.captured_scope orelse return error.ScopeChanged;
                    if (self.pending_binding != null or !captured.owner.eql(running.table.captured_scope.owner)) return error.ScopeChanged;
                    const child = for (self.children.items) |candidate| {
                        if (candidate.owner.eql(target.owner)) break candidate;
                    } else return error.StaleToolAuthority;
                    var selected = running.parsed;
                    selected.targets.ids[0] = @backingInt(target.owner.session_id);
                    selected.targets.len = 1;
                    try tools.preflight(running.table, selected, captured, &.{child.member});
                    const required = try tools.callNeedsApproval(selected, self.permissionPolicy(), captured.owner == .group);
                    if (required and !request.user_approved) return error.ToolApprovalRequired;
                }
                try tools.markSent(self.operationHistory(), request.owner, request.operation_id, request.call_id, request.tool_id, request.arguments_hash);
            }
            if (self.stopped.load(.acquire) or (if (cancel) |token| token.isCancelled() else false)) return error.CancelledBeforeDispatch;
            if (self.running) |running| self.emitStep(running, .running, "");
            if (std.mem.eql(u8, request.tool_id, @import("../ai/image_offload.zig").tool_id)) {
                const lookup = self.image_lookup orelse return error.RequiredServiceUnavailable;
                const reference = request.arguments.object.get("image_ref").?.string;
                const image = lookup.find(lookup.context, request.owner, reference) catch |err| switch (err) {
                    error.ImageReferenceNotFound => return @import("../ai/image_offload.zig").readResult(allocator, request, null),
                    else => return err,
                };
                return @import("../ai/image_offload.zig").readResult(allocator, request, image);
            }
            return target.binding.handler(target.context, request, allocator);
        }
        var exchange: ControllerExchange = .{ .target = target, .invocation = request, .allocator = allocator, .cancel = cancel };
        defer exchange.event.deinit();
        if (request.effect == .observe_image) exchange.preparation_deadline_ms = timeNow(self) + 5000;
        if (request.effect == .observe_image and request.arguments == .object) if (request.arguments.object.get("wait_ms")) |value| {
            if (value == .integer and value.integer > 0 and value.integer <= 30000) exchange.observation_deadline_ms = timeNow(self) + value.integer;
        };
        self.lock();
        if (self.controller != null or self.stopped.load(.acquire)) {
            self.mutex.unlock();
            return error.CancelledBeforeDispatch;
        }
        self.controller = &exchange;
        self.mutex.unlock();
        @import("../platform/presentation_wakeup.zig").notify();
        defer {
            self.lock();
            self.controller = null;
            self.mutex.unlock();
        }
        while (!exchange.ready.load(.acquire)) _ = exchange.event.timedWaitMs(20);
        if (exchange.failure) |err| return err;
        return exchange.result orelse error.ToolOutcomeUnknown;
    }
    pub fn pump(self: *Bridge, app: *Application.ApplicationHost) void {
        self.reconnect_app = app;
        self.lock();
        const group = if (self.roster) |roster| if (self.captured_scope) |captured|
            roster.findById(@intCast(captured.owner.group))
        else
            null else null;
        for (self.children.items) |child| {
            const current = app.sessions.typedBindingsFor(child.owner);
            const pane_id = app.legacyForHandle(child.owner);
            const member_still_allowed = if (group) |entry| for (entry.members.items) |member| {
                if (member.active and member.pane_id == pane_id) break true;
            } else false else self.roster == null;
            child.member.authorized = member_still_allowed and current != null and pane_id != null;
            child.member.capability_revision = app.sessions.capabilityRevisionFor(child.owner) orelse 0;
            child.member.policy_revision = app.workspace.app_config.agentPolicyRevision();
            if (child.automation) |grant| {
                if (self.stopped.load(.acquire) or !child.member.authorized or child.member.policy_revision != self.policy_revision or self.pending_binding != null or !grant.proof.valid()) releaseAutomation(child, true);
            }
            child.live_services.clearRetainingCapacity();
            if (current) |bindings| child.live_services.appendSlice(self.allocator, bindings) catch {
                child.member.authorized = false;
            };
            child.member.services = child.live_services.items;
        }
        if (self.controller) |current| if (!current.ready.load(.acquire) and (current.next_observation_ms <= timeNow(self) or self.stopped.load(.acquire) or (if (current.cancel) |token| token.isCancelled() else false))) {
            if (self.stopped.load(.acquire) or (if (current.cancel) |token| token.isCancelled() else false)) current.failure = error.CancelledBeforeDispatch else {
                // Controller effects recheck the current owner and full group
                // authority in the immediately preceding runtime preflight.
                const live_members = self.allocator.alloc(tools.Member, self.children.items.len) catch {
                    current.failure = error.OutOfMemory;
                    current.ready.store(true, .release);
                    current.event.set();
                    self.mutex.unlock();
                    return;
                };
                defer self.allocator.free(live_members);
                for (self.children.items, 0..) |child, index| live_members[index] = child.member;
                const running = self.running orelse {
                    current.failure = error.ToolOperationAlreadyRecorded;
                    current.ready.store(true, .release);
                    current.event.set();
                    self.mutex.unlock();
                    return;
                };
                var parsed = running.parsed;
                parsed.targets.ids[0] = @backingInt(current.invocation.owner.session_id);
                parsed.targets.len = 1;
                var live_scope = self.captured_scope.?;
                if (self.pending_binding) |owner| live_scope.owner = owner;
                tools.preflight(running.table, parsed, live_scope, live_members) catch |err| {
                    current.failure = err;
                    current.ready.store(true, .release);
                    current.event.set();
                    self.mutex.unlock();
                    return;
                };
                // Effect comes from the registered, frozen definition. The
                // invocation field is descriptive and cannot grant authority.
                const effect = running.parsed.entry.definition.effect;
                if (current.invocation.effect != effect or !std.mem.eql(u8, current.invocation.tool_id, running.parsed.entry.definition.id)) {
                    current.failure = error.ToolEffectMismatch;
                    current.ready.store(true, .release);
                    current.event.set();
                    self.mutex.unlock();
                    return;
                }
                if (!current.sent) {
                    const authorization: ?anyerror = tryDispatch: {
                        if (running.dispatch_fence) |fence| fence.check() catch |err| break :tryDispatch err;
                        const required = tools.callNeedsApproval(parsed, self.permissionPolicy(), running.table.captured_scope.owner == .group) catch |err| break :tryDispatch err;
                        break :tryDispatch if (required and !current.invocation.user_approved) error.ToolApprovalRequired else null;
                    };
                    if (authorization) |err| {
                        current.failure = err;
                        current.ready.store(true, .release);
                        current.event.set();
                        self.mutex.unlock();
                        return;
                    }
                }
                if (effect == .remote_input) {
                    const child = for (self.children.items) |candidate| {
                        if (candidate.owner.eql(current.invocation.owner)) break candidate;
                    } else {
                        current.failure = error.StaleBinding;
                        current.ready.store(true, .release);
                        current.event.set();
                        self.mutex.unlock();
                        return;
                    };
                    self.authorizeAutomation(app, child, current.cancel) catch |err| {
                        current.failure = err;
                        current.ready.store(true, .release);
                        current.event.set();
                        self.mutex.unlock();
                        return;
                    };
                    current.invocation.automation_proof = child.automation.?.proof;
                }
                if (!current.sent) tools.markSent(self.operationHistory(), current.invocation.owner, current.invocation.operation_id, current.invocation.call_id, current.invocation.tool_id, current.invocation.arguments_hash) catch |err| {
                    current.failure = err;
                    current.ready.store(true, .release);
                    current.event.set();
                    self.mutex.unlock();
                    return;
                };
                if (!current.sent) self.emitStep(running, .running, "");
                current.sent = true;
                const target_binding = current.target;
                const target_invocation = current.invocation;
                const target_allocator = current.allocator;
                self.mutex.unlock();
                const handler_result = target_binding.binding.handler(target_binding.context, target_invocation, target_allocator);
                self.lock();
                current.result = handler_result catch |err| blk: {
                    current.failure = err;
                    break :blk null;
                };
                if (current.result) |result| if (result.status == .outcome_unknown or result.receipt.remote_effect_unknown) {
                    for (self.children.items) |child| if (child.owner.eql(current.invocation.owner)) releaseAutomation(child, true);
                };
            }
            const retry_ms = if (current.result) |result| result.observation_retry_ms else null;
            const preparing = if (current.result) |result| result.observation_preparing else false;
            const observation_deadline = if (preparing) @max(current.preparation_deadline_ms, current.observation_deadline_ms) else current.observation_deadline_ms;
            if (current.failure == null and current.invocation.effect == .observe_image and retry_ms != null and timeNow(self) < observation_deadline) {
                current.result.?.deinit(current.allocator);
                current.result = null;
                current.next_observation_ms = timeNow(self) + @min(retry_ms.?, 250);
            } else {
                if (current.failure == null and current.result != null) {
                    @import("../ai/kvm_tool_feedback.zig").finishWait(current.allocator, current.invocation.tool_id, &current.result.?, observation_deadline > 0) catch |err| {
                        current.failure = err;
                    };
                }
                current.ready.store(true, .release);
                current.event.set();
            }
        };
        self.mutex.unlock();
        self.pumpHost();
        self.pumpControllerTask();
        for (self.children.items) |child| if (child.adapter) |adapter| {
            if (self.stopped.load(.acquire) or !child.member.authorized or child.member.policy_revision != self.policy_revision) _ = adapter.vtable.stop(adapter.context, child.owner);
            adapter.vtable.pump(adapter.context, app);
        };
        for (self.retired.items) |retained| retained.pump(app);
        self.reapRetired();
    }
    pub fn sourceOwner(self: *Bridge, id: u64) ?identity.SessionHandle {
        for (self.children.items) |child| if (@backingInt(child.owner.session_id) == id) return child.owner;
        return null;
    }
    pub fn resultSources(self: *Bridge, allocator: std.mem.Allocator) ![]const @import("../ai/tool_results.zig").Source {
        const out = try allocator.alloc(@import("../ai/tool_results.zig").Source, self.children.items.len);
        for (self.children.items, 0..) |child, i| out[i] = .{ .owner = child.owner, .label = if (child.adapter) |adapter| adapter.vtable.label(adapter.context) else child.member.plugin_id };
        return out[0..self.children.items.len];
    }
    pub fn stopAll(self: *Bridge) void {
        for (self.children.items) |child| _ = self.stopOwner(child.owner);
        for (self.retired.items) |retained| retained.stopAll();
    }
    pub fn writeRisk(self: *Bridge, owner: identity.SessionHandle) bool {
        for (self.retired.items) |retained| if (retained.writeRisk(owner)) return true;
        for (self.children.items) |child| if (child.owner.eql(owner)) if (child.adapter) |adapter| if (adapter.vtable.risk(adapter.context, owner)) return true;
        self.lock();
        defer self.mutex.unlock();
        if (self.pending) |pending| for (pending.invocation.parsed.targets.slice()) |id| if (id == @backingInt(owner.session_id)) return true;
        const running = self.managedTerminalRunning(owner) orelse return false;
        return running.parsed.entry.definition.effect == .resource_write;
    }
    /// Called under the bridge mutex.
    fn managedTerminalRunning(self: *Bridge, owner: identity.SessionHandle) ?tools.DynamicInvocation {
        const binding = self.host_binding orelse return null;
        if (!binding.managed_local_files) return null;
        const running = self.running orelse return null;
        if (terminal_files.managedHostId(running.parsed.entry.definition.id) == null) return null;
        const target = terminalTarget(running) catch return null;
        if (!target.owner.eql(owner) or !std.mem.eql(u8, target.binding.plugin_id, "local")) return null;
        return running;
    }
    pub fn closeImpact(self: *Bridge, owner: identity.SessionHandle) @import("group_close_controller.zig").Impact {
        var result: @import("group_close_controller.zig").Impact = .{};
        for (self.children.items) |child| if (child.owner.eql(owner)) if (child.adapter) |adapter| {
            mergeImpact(&result, adapter.vtable.impact(adapter.context, owner));
        };
        for (self.retired.items) |retained| mergeImpact(&result, retained.closeImpact(owner));
        result.ai = @max(result.ai, @intFromBool(self.writeRisk(owner)));
        return result;
    }
    fn mergeImpact(result: *@import("group_close_controller.zig").Impact, value: @import("group_close_controller.zig").Impact) void {
        result.command +|= value.command;
        result.transfer +|= value.transfer;
        result.ai +|= value.ai;
        result.socks +|= value.socks;
        result.unknown +|= value.unknown;
        result.remote_effect_unknown = result.remote_effect_unknown or value.remote_effect_unknown;
        if (result.detail_len == 0) result.setDetail(value.detailText());
    }
    pub fn stopOwner(self: *Bridge, owner: identity.SessionHandle) Application.CloseReceipt {
        var receipt: Application.CloseReceipt = .released;
        for (self.children.items) |child| if (child.owner.eql(owner)) {
            releaseAutomation(child, true);
            // Closing one member releases that member's authority. The group
            // conversation and unrelated tools keep their original Task.
            if (self.captured_scope) |captured| if (captured.owner == .session and captured.owner.session == @backingInt(owner.session_id)) self.stopped.store(true, .release);
            self.lock();
            child.member.authorized = false;
            const managed_running = self.managedTerminalRunning(owner) != null;
            if (self.host_binding) |binding| {
                if (binding.managed_local_files and std.mem.eql(u8, child.member.plugin_id, "local")) child.managed_file_revoked = true;
            }
            self.mutex.unlock();
            self.cancelOwnHistory(owner);
            if (child.adapter) |adapter| receipt = adapter.vtable.stop(adapter.context, owner);
            if (managed_running and receipt == .released) receipt = .awaiting;
        };
        for (self.retired.items) |retained| {
            const current = retained.stopOwner(owner);
            if (current == .unknown or current == .awaiting and receipt == .released) receipt = current;
        }
        return receipt;
    }
    pub fn stopGroup(self: *Bridge, group_id: u64) Application.CloseReceipt {
        var receipt: Application.CloseReceipt = .released;
        if (self.captured_scope) |captured| if (captured.owner == .group and captured.owner.group == group_id) {
            self.stopped.store(true, .release);
            for (self.children.items) |child| {
                const current = self.stopOwner(child.owner);
                if (current == .unknown or current == .awaiting and receipt == .released) receipt = current;
            }
        };
        for (self.retired.items) |retained| {
            const current = retained.stopGroup(group_id);
            if (current == .unknown or current == .awaiting and receipt == .released) receipt = current;
        }
        return receipt;
    }
    pub fn shutdown(self: *Bridge, app: ?*Application.ApplicationHost) void {
        self.stopped.store(true, .release);
        for (self.children.items) |child| {
            releaseAutomation(child, true);
            self.cancelOwnHistory(child.owner);
            if (child.adapter) |adapter| adapter.vtable.shutdown(adapter.context, if (app) |host| host else null);
        }
        for (self.retired.items) |retained| retained.shutdown(app);
    }
    fn cancelOwnHistory(self: *Bridge, owner: identity.SessionHandle) void {
        self.lock();
        const operation_id: ?u64 = if (self.running) |current| blk: {
            for (current.parsed.entry.targets) |target| if (target.owner.eql(owner)) break :blk current.operation_id;
            break :blk null;
        } else null;
        self.mutex.unlock();
        // A window/Bridge stop cancels only its own in-flight operation. The
        // owner may be alive in another window; never mark it globally closed.
        if (operation_id) |id| self.operationHistory().cancel(owner, id) catch {};
    }
    fn clearPrepared(self: *Bridge) !void {
        for (self.children.items) |child| releaseAutomation(child, false);
        for (self.children.items) |child| if (child.adapter) |adapter| try adapter.vtable.clear(adapter.context);
        if (self.table) |*table| table.deinit();
        self.table = null;
        self.wire = &.{};
        for (self.children.items) |child| {
            if (child.adapter) |adapter| adapter.vtable.destroy(adapter.context, self.allocator);
            child.live_services.deinit(self.allocator);
            self.allocator.destroy(child);
        }
        self.children.clearRetainingCapacity();
        self.captured_scope = null;
        _ = self.capture_arena.reset(.free_all);
        self.roster = null;
        self.host_binding = null;
        self.pending_binding = null;
    }
    pub fn clear(self: *Bridge) !void {
        if (self.quiescent() != true) return error.ToolCleanupPending;
        try self.clearPrepared();
        self.reapRetired();
        if (self.retired.items.len != 0) return error.ToolCleanupPending;
    }
    pub fn deinit(self: *Bridge) void {
        self.clear() catch unreachable;
        self.children.deinit(self.allocator);
        self.command_targets.deinit(self.allocator);
        self.disconnected_members.deinit(self.allocator);
        self.retired.deinit(self.allocator);
        self.owned_history.deinit();
        if (self.output_store) |store| {
            store.deinit();
            self.allocator.destroy(store);
        }
        self.validation_arena.deinit();
        self.capture_arena.deinit();
        self.* = undefined;
    }
    fn releaseAutomation(child: *Child, interrupted: bool) void {
        if (child.automation) |grant| {
            grant.release();
            child.automation = null;
            child.automation_interrupted = interrupted;
        }
    }
    fn authorizeAutomation(self: *Bridge, app: *Application.ApplicationHost, child: *Child, cancel: ?*provider.CancelToken) !void {
        const task_cancel = try self.automationCancel(cancel);
        if (child.automation_interrupted) return error.AutomationInterrupted;
        if (child.automation_steps >= 32) return error.AutomationStepBudgetExceeded;
        const now: u64 = @intCast(timeNow(self));
        if (child.automation_started_ms == 0) child.automation_started_ms = now;
        const expires_at = child.automation_started_ms +| (10 * std.time.ms_per_min);
        if (now >= expires_at) return error.AutomationLeaseExpired;
        if (child.automation == null) child.automation = try @import("plugin_window_host.zig").Host.acquireAutomation(app, child.owner, self.policy_revision, task_cancel, &self.automation_finished, expires_at);
        if (!child.automation.?.proof.valid()) return error.StaleInputLease;
        child.automation_steps += 1;
    }
    fn automationCancel(self: *Bridge, call_cancel: ?*provider.CancelToken) !*const std.atomic.Value(bool) {
        if (self.stopped.load(.acquire) or self.automation_finished.load(.acquire)) return error.CancelledBeforeDispatch;
        if (call_cancel) |token| if (token.isCancelled()) return error.CancelledBeforeDispatch;
        const cancel = self.automation_cancel orelse return error.AutomationRunUnavailable;
        if (cancel.load(.acquire)) return error.CancelledBeforeDispatch;
        return cancel;
    }
};
/// A missing SSH prompt alone is not evidence of foreground occupancy.
fn interactiveBatchOccupied(snapshot: @import("../host/terminal_execution.zig").Snapshot) bool {
    if (!snapshot.interactive_execution) return false;
    if (snapshot.grant != null or !snapshot.local_released) return true;
    if (snapshot.completion_source == .private_protocol and !snapshot.input_ready) return true;
    return snapshot.execution_id != null and snapshot.state == .running and !(if (snapshot.process) |process| process.foreground_finished else false);
}
fn pause() void {
    var duration: std.c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&duration, null);
}

test "interactive batch fallback requires enabled setting and proven occupancy" {
    const a = std.testing.allocator;
    const context: host_tools.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    var snapshot: @import("../host/terminal_execution.zig").Snapshot = .{ .owner = target, .interactive_execution = true, .completion_source = .private_protocol, .input_ready = true };
    try std.testing.expect(!interactiveBatchOccupied(snapshot));
    snapshot.input_ready = false;
    try std.testing.expect(interactiveBatchOccupied(snapshot));
    snapshot.completion_source = .shell_reported;
    try std.testing.expect(!interactiveBatchOccupied(snapshot));
    snapshot.local_released = false;
    try std.testing.expect(interactiveBatchOccupied(snapshot));
    snapshot.interactive_execution = false;
    try std.testing.expect(!interactiveBatchOccupied(snapshot));

    var broker: approvals.Broker = .{};
    try broker.configure(context, 1);
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.route_broker = &broker;
    bridge.execution_mode = .interactive;
    const invocation: host_tools.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "batch-fallback", .tool_id = "run_command", .arguments = .null, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    for ([_]struct { enabled: bool, occupied: bool, permitted: bool }{ .{ .enabled = false, .occupied = true, .permitted = false }, .{ .enabled = true, .occupied = false, .permitted = false }, .{ .enabled = true, .occupied = true, .permitted = true } }) |case| {
        bridge.interactive_batch_fallback = case.enabled;
        var subject: approvals.Subject = .{ .kind = .terminal_command, .target = "session", .detail = "pwd" };
        const changed = try bridge.prepareHostRouteWithFallback(invocation, &subject, target, .batch, case.occupied, a);
        if (case.permitted) {
            try std.testing.expect(changed == null);
            try std.testing.expectEqual(routing.Route.batch, subject.route.?.choice.route);
        } else {
            var result = changed orelse return error.ExpectedPlanChange;
            defer result.deinit(a);
            try std.testing.expectEqual(tools.Status.cancelled_unsent, result.status);
        }
    }
}

test "occupied wait polls controller without blocking and stops on cancellation or deadline" {
    const a = std.testing.allocator;
    const Probe = struct {
        calls: usize = 0,
        busy_before: usize = 2,
        prompt_gap: bool = false,
        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.prompt_gap and self.calls == 2) return error.ShellPromptNotObserved;
            if (self.calls <= self.busy_before) return error.TerminalBusy;
        }
    };
    const Runner = struct {
        bridge: *Bridge,
        probe: *Probe,
        invocation: host_tools.Invocation,
        cancel: ?*provider.CancelToken = null,
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.bridge.waitOccupiedPreflight(self.probe, Probe.run, self.invocation, self.cancel, 1000) catch |err| {
                self.failure = err;
            };
            self.done.store(true, .release);
        }
    };
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const context: host_tools.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const invocation: host_tools.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "wait", .tool_id = "host.run_in_terminal", .arguments = .{ .object = .empty }, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    var probe: Probe = .{ .prompt_gap = true };
    var runner: Runner = .{ .bridge = &bridge, .probe = &probe, .invocation = invocation };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    while (!runner.done.load(.acquire)) {
        bridge.pumpControllerTask();
        pause();
    }
    thread.join();
    try std.testing.expect(runner.failure == null);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try std.testing.expectError(error.TerminalWaitTimedOut, bridge.waitOccupiedPreflight(&probe, Probe.run, invocation, null, 0));
    var cancel: provider.CancelToken = .{};
    cancel.cancel();
    try std.testing.expectError(error.CancelledBeforeDispatch, bridge.waitOccupiedPreflight(&probe, Probe.run, invocation, &cancel, 1000));
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    var active_cancel: provider.CancelToken = .{};
    var busy: Probe = .{ .busy_before = 1000 };
    var cancelled_runner: Runner = .{ .bridge = &bridge, .probe = &busy, .invocation = invocation, .cancel = &active_cancel };
    const cancelled_thread = try std.Thread.spawn(.{}, Runner.run, .{&cancelled_runner});
    while (busy.calls == 0 and !cancelled_runner.done.load(.acquire)) {
        bridge.pumpControllerTask();
        pause();
    }
    active_cancel.cancel();
    cancelled_thread.join();
    try std.testing.expectEqual(error.CancelledBeforeDispatch, cancelled_runner.failure.?);
}

test {
    _ = @import("../ai/step_failure.zig");
}

test "automation proof outlives borrowed call cancellation and ends with the complete run" {
    const a = std.testing.allocator;
    const remote = @import("../plugins/bmc_ikvm/remote_input.zig");
    const automation = @import("../plugins/bmc_ikvm/automation_input.zig");
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(871) };
    const Output = struct {
        bytes: usize = 0,
        finish: ?*Bridge = null,
        fn consume(_: *anyopaque, _: content.Input) !void {}
        fn write(raw: *anyopaque, bytes: []const u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const count = if (self.finish != null) @min(bytes.len, 3) else bytes.len;
            self.bytes += count;
            if (self.finish) |bridge| {
                bridge.endAutomationRun();
                self.finish = null;
            }
            return count;
        }
        fn abort(_: *anyopaque) void {}
    };
    for ([_]enum { queued, sent, partial, stop }{ .queued, .sent, .partial, .stop }) |mode| {
        var bridge = Bridge.init(a);
        defer bridge.deinit();
        var stop: provider.CancelToken = .{};
        bridge.beginAutomationRun(&stop.cancelled);
        var output: Output = .{};
        var context: content.Context = .{ .owner = owner, .window_id = @fromBackingInt(1), .window = undefined, .consumer = .{ .context = &output, .consume = Output.consume } };
        defer context.close();
        context.setFocus(true, false);
        try context.setAuthorization(true, 1);
        // A short-lived token emulates Manager.runWithTiming's stack child.
        // Destroy it before the worker/UI next inspect the retained proof.
        const borrowed = try a.create(provider.CancelToken);
        borrowed.* = .{};
        const durable = try bridge.automationCancel(borrowed);
        try std.testing.expect(durable == &stop.cancelled);
        const grant = try context.acquireAutomation(1, durable, &bridge.automation_finished, std.math.maxInt(u64));
        a.destroy(borrowed);
        context.expireAutomation();
        try std.testing.expect(grant.proof.valid());

        var input = remote.Service.init(owner);
        try input.setConnected(true, 1);
        try input.setControl(true, 1);
        const snapshot = try input.snapshot(input.binding());
        _ = try input.submitAutomation(input.binding(), .{ .owner = owner, .binding_generation = owner.generation, .transport_generation = snapshot.transport_generation, .control_generation = snapshot.control_generation, .input_epoch = snapshot.input_epoch, .proof = grant.proof }, .{ .operation_id = 1, .action = .{ .key = 'a' } });
        const wire: remote.Wire = .{ .context = &output, .generation = 1, .write = Output.write, .abort = Output.abort };
        if (mode == .sent) _ = try input.pump(wire);
        // A provider round alone does not end this lifetime; the complete run
        // does, even after its child cancellation storage has disappeared.
        try std.testing.expect(grant.proof.valid());
        if (mode == .partial) {
            output.finish = &bridge;
            try std.testing.expectError(error.InputWriteInterrupted, input.pump(wire));
        } else if (mode == .stop) stop.cancel() else bridge.endAutomationRun();
        try std.testing.expect(!grant.proof.valid());
        context.expireAutomation();
        _ = try input.pump(wire);
        try std.testing.expectEqual(if (mode == .sent) automation.Status.sent else if (mode == .partial) automation.Status.outcome_unknown else automation.Status.cancelled_unsent, (try input.automationStatus(input.binding(), 1)).status);
        try std.testing.expectEqual(@as(usize, if (mode == .sent) 16 else if (mode == .partial) 3 else 0), output.bytes);
    }
}

test "automation cancellation honors stable Stop and borrowed source before dispatch" {
    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();
    var stop: provider.CancelToken = .{};
    bridge.beginAutomationRun(&stop.cancelled);
    const Source = struct {
        fn cancelled(_: *const anyopaque) bool {
            return true;
        }
    };
    var borrowed: provider.CancelToken = .{ .source = .{ .context = &stop, .poll = Source.cancelled } };
    try std.testing.expectError(error.CancelledBeforeDispatch, bridge.automationCancel(&borrowed));
    stop.cancel();
    try std.testing.expectError(error.CancelledBeforeDispatch, bridge.automationCancel(null));
}

test "host rejected result retains its diagnostic blocks in step events" {
    const a = std.testing.allocator;
    const Fixture = struct {
        fn invoke(_: *anyopaque, _: host_tools.Invocation, _: std.mem.Allocator) !host_tools.Result {
            return error.UnexpectedDispatch;
        }
        fn worker(_: *anyopaque, _: *Bridge, invocation: host_tools.Invocation, allocator: std.mem.Allocator, _: ?*provider.CancelToken) !host_tools.Result {
            const blocks = try allocator.alloc(host_tools.Block, 1);
            errdefer allocator.free(blocks);
            blocks[0] = .{ .structured = try allocator.dupe(u8, "{\"error_code\":\"ShellPromptNotObserved\",\"side_effect_started\":false}") };
            return .{ .status = .rejected, .blocks = blocks, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
        }
    };
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var mailbox = @import("../ai/step_events.zig").Mailbox.init(a);
    defer mailbox.deinit();
    bridge.events = &mailbox;
    const context: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    try bridge.configureHost(.{ .context = context, .handler_context = &bridge, .invoke = Fixture.invoke, .invoke_worker = Fixture.worker, .contributions = &.{} });
    var result = try Bridge.executeHost(&bridge, .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "rejected", .tool_id = "host.run_in_terminal", .arguments = .{ .object = .empty }, .arguments_json = "{\"command\":\"pwd\"}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) }, a, null);
    defer result.deinit(a);
    const events = try mailbox.drain();
    defer a.free(events);
    defer for (events) |event| event.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(@import("../ai/step_events.zig").Phase.rejected, events[1].phase);
    try std.testing.expect(std.mem.indexOf(u8, events[1].detail, "ShellPromptNotObserved") != null);
    try std.testing.expect(std.mem.indexOf(u8, events[1].detail, "side_effect_started") != null);
    try std.testing.expectEqualStrings("{\"command\":\"pwd\"}", events[1].command);
}

test "host metadata remains available for opening and failed sessions without terminal targets" {
    const a = std.testing.allocator;
    const Session = @import("../host/session_host.zig");
    const plugins = @import("../host/plugin_registry.zig");
    const queries = @import("../ai/host_queries.zig");
    const Projection = @import("ai_host_queries.zig");
    const Driver = struct {
        creates: usize = 0,
        fn create(raw: *anyopaque, _: Session.CreateRequest) !void {
            (@as(*@This(), @ptrCast(@alignCast(raw)))).creates += 1;
        }
        fn cancel(_: *anyopaque, _: Session.OperationKey) Session.CloseReceipt {
            return .released;
        }
        fn close(_: *anyopaque, _: identity.SessionHandle, _: Session.OperationKey) !Session.CloseReceipt {
            return .released;
        }
        fn stale(_: *anyopaque, _: identity.SessionHandle, _: Session.OperationKey) void {}
        fn query(_: *anyopaque, _: host_tools.Invocation, _: std.mem.Allocator) !host_tools.Result {
            return error.UnexpectedDispatch;
        }
    };
    var driver: Driver = .{};
    const advertised = plugins.requiredServices(.ssh);
    const adapter: Session.Adapter = .{ .registration = .{ .plugin_id = .ssh, .workspace_kind = .terminal, .services = advertised }, .context = &driver, .vtable = &.{ .create = Driver.create, .cancel = Driver.cancel, .close = Driver.close, .release_stale = Driver.stale } };
    var sessions = try Session.SessionHost.init(a, &.{adapter});
    defer sessions.deinit();
    const accepted = try sessions.create(.{ .temporary_ssh = .{ .structured_endpoint = .{ .host = "metadata-fixture.invalid", .user = "fixture" }, .auth_options = .password_prompt } }, .{ .window_id = @fromBackingInt(1), .workspace_id = @fromBackingInt(1) });
    var domain: Application.Domain = undefined;
    domain.operation_history = operations.Store.init(a);
    defer domain.operation_history.deinit();
    var config: @import("../config/config.zig").Config = .{};
    var workspace: @import("workspace.zig").Workspace = undefined;
    workspace.app_config = &config;
    workspace.tabs = .empty;
    defer workspace.tabs.deinit(a);
    var tab: @import("workspace.zig").SessionTab = .{ .id = 1, .tab_id = @fromBackingInt(1), .content_owner = .{ .session = accepted.handle }, .host_id = 1, .host_index = 0, .host_snapshot = null, .root = undefined };
    try workspace.tabs.append(a, &tab);
    var app: Application.ApplicationHost = undefined;
    app.workspace = &workspace;
    app.domain = &domain;
    app.sessions = &sessions;
    app.mappings = .empty;
    app.lifecycle_supervisor = Application.lifecycle.Supervisor.init(a);
    defer app.lifecycle_supervisor.deinit();
    // Projection also reads retained close receipts for this exact Task.
    // This partial host intentionally has no accepted close operations.
    app.deferred_closes = .empty;
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const authority: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = @backingInt(accepted.handle.session_id) }, .binding_revision = 1, .grant_revision = 1 };
    var invocation: host_tools.Invocation = .{ .context = authority, .authority = .conversation_context, .operation_id = 1, .turn_id = 1, .call_id = "metadata", .tool_id = "host.list_sessions", .arguments = .{ .object = .empty }, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    // This is the production SessionHost state machine with an inert create
    // callback; no SSH transport, terminal reader or credential lookup exists.
    for ([_]bool{ false, true }) |failed| {
        if (failed) {
            try bridge.beginRequest();
            try std.testing.expect(try sessions.failed(accepted.handle, accepted.operation, .{ .domain = .transport, .code = "ConnectionTimedOut", .cleanup = .released, .safe_message = "fixture" }));
            workspace.tabs.items[0].failed = true;
        }
        try bridge.configureHost(.{ .context = authority, .handler_context = &driver, .invoke = Driver.query, .contributions = &queries.contributions });
        try bridge.prepare(&app, accepted.handle);
        const table = bridge.requestTable().?;
        try std.testing.expectEqual(@as(usize, 6), table.entries.len);
        try std.testing.expect(table.lookup("read_terminal") == null);
        try std.testing.expect(table.lookup("run_command") == null);
        try std.testing.expectEqual(@as(usize, 0), bridge.children.items.len);
        for (table.entries) |entry| {
            try std.testing.expect(entry.authority == .conversation_context);
            try std.testing.expectEqual(@as(usize, 0), entry.targets.len);
            try std.testing.expect(std.mem.indexOf(u8, entry.definition.schema, "session_ids") == null);
        }
        var result = try Projection.execute(&app, null, authority.binding, .{ .execution_policy = .{ .execution_mode = .auto, .session_retention = .keep }, .permission_mode = .confirm, .host_contributions = &queries.contributions }, @splat(1), invocation, a);
        defer result.deinit(a);
        try result.validate(authority, 1);
        const body = result.blocks[0].structured;
        try std.testing.expect(std.mem.indexOf(u8, body, if (failed) "\"state\":\"failed\"" else "\"state\":\"creating\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"read_terminal\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"batch_execution\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"trusted_pty_execution\":false") != null);
        var name: [64]u8 = undefined;
        try std.testing.expectError(error.InvalidToolArguments, table.parse(a, try tools.encodeName(&name, "host.get_current_context"), "{\"session_ids\":[1]}"));
    }
    try std.testing.expectError(error.StaleSession, bridge.prepare(&app, try accepted.handle.nextGeneration()));
    // References retain the actual session generation and conversation grant.
    const current_ref = try queries.sessionRef(a, authority, accepted.handle);
    defer a.free(current_ref);
    const snapshot: queries.Snapshot = .{ .context = authority, .initial_binding = authority.binding, .execution_policy = .{ .execution_mode = .auto, .session_retention = .keep }, .permission_mode = .confirm, .observed_at = 1, .source_revision = 1, .cursor_key = @splat(1), .sessions = &.{.{ .handle = try accepted.handle.nextGeneration(), .title = "replacement", .protocol = "ssh", .state = "creating", .ready = false }}, .groups = &.{} };
    try std.testing.expectError(error.StaleReference, queries.resolveSession(snapshot, current_ref));
    invocation.context.task_id = identity.TaskId.generate();
    try std.testing.expectError(error.ScopeChanged, bridge.dispatchHost(invocation, a, null));
    invocation.context = authority;
    invocation.context.grant_revision += 1;
    try std.testing.expectError(error.ScopeChanged, bridge.dispatchHost(invocation, a, null));
    invocation.context = authority;
    invocation.context.binding_revision += 1;
    try std.testing.expectError(error.ScopeChanged, bridge.dispatchHost(invocation, a, null));
    invocation.context = authority;
    invocation.context.conversation_id = identity.ConversationId.generate();
    try std.testing.expectError(error.ScopeChanged, bridge.dispatchHost(invocation, a, null));
    try std.testing.expectEqual(@as(usize, 1), driver.creates);
    // A ready contributed service still publishes its normal terminal target.
    // Replace only the adapter factory with the plugin's native typed handlers;
    // the production readiness and capability-revocation paths remain intact.
    var manifest = sessions.registry.find("ssh").?.*;
    manifest.ai_adapter_factory = null;
    var ready_sessions = try Session.SessionHost.initPlugins(a, &.{manifest}, &.{});
    defer ready_sessions.deinit();
    const ready = try ready_sessions.create(.{ .temporary_ssh = .{ .structured_endpoint = .{ .host = "metadata-fixture.invalid", .user = "fixture" }, .auth_options = .password_prompt } }, .{ .window_id = @fromBackingInt(1), .workspace_id = @fromBackingInt(1) });
    try std.testing.expect(try ready_sessions.ready(ready.handle, ready.operation, advertised));
    try bridge.beginRequest();
    app.sessions = &ready_sessions;
    tab.content_owner = .{ .session = ready.handle };
    tab.failed = false;
    try bridge.configureHost(.{ .context = authority, .handler_context = &driver, .invoke = Driver.query, .contributions = &queries.contributions });
    try bridge.prepare(&app, ready.handle);
    const ready_table = bridge.requestTable().?;
    try std.testing.expectEqual(@as(usize, 1), ready_table.lookup("read_terminal").?.targets.len);
    try std.testing.expectEqual(@as(usize, 1), ready_table.lookup("run_command").?.targets.len);
    invocation.context = authority;
    var ready_result = try Projection.execute(&app, null, authority.binding, .{ .execution_policy = .{ .execution_mode = .auto, .session_retention = .keep }, .permission_mode = .confirm, .host_contributions = &queries.contributions }, @splat(1), invocation, a);
    defer ready_result.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, ready_result.blocks[0].structured, "\"read_terminal\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, ready_result.blocks[0].structured, "\"batch_execution\":true") != null);
    try std.testing.expect(try ready_sessions.failed(ready.handle, ready.operation, .{ .domain = .transport, .code = "Revoked", .cleanup = .released, .safe_message = "fixture" }));
    bridge.pump(&app);
    try std.testing.expect(!bridge.children.items[0].member.authorized);
    var revoked_result = try Projection.execute(&app, null, authority.binding, .{ .execution_policy = .{ .execution_mode = .auto, .session_retention = .keep }, .permission_mode = .confirm, .host_contributions = &queries.contributions }, @splat(1), invocation, a);
    defer revoked_result.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, revoked_result.blocks[0].structured, "\"read_terminal\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, revoked_result.blocks[0].structured, "\"batch_execution\":false") != null);
}

const QueryCleanupProbe = struct {
    pending: bool = true,
    receipt: Application.CloseReceipt = .unknown,
    pumps: usize = 0,
    stops: usize = 0,
    shutdowns: usize = 0,
    destroyed: usize = 0,
    fn cast(raw: *anyopaque) *@This() {
        return @ptrCast(@alignCast(raw));
    }
    fn clear(raw: *anyopaque) !void {
        if (cast(raw).pending) return error.ToolCleanupPending;
    }
    fn destroy(raw: *anyopaque, _: std.mem.Allocator) void {
        cast(raw).destroyed += 1;
    }
    fn pump(raw: *anyopaque, _: *anyopaque) void {
        cast(raw).pumps += 1;
    }
    fn risk(raw: *anyopaque, _: identity.SessionHandle) bool {
        return cast(raw).pending;
    }
    fn impact(raw: *anyopaque, _: identity.SessionHandle) @import("group_close_controller.zig").Impact {
        return .{ .unknown = @intFromBool(cast(raw).pending), .remote_effect_unknown = cast(raw).pending };
    }
    fn stop(raw: *anyopaque, _: identity.SessionHandle) Application.CloseReceipt {
        cast(raw).stops += 1;
        return if (cast(raw).pending) cast(raw).receipt else .released;
    }
    fn shutdown(raw: *anyopaque, _: ?*anyopaque) void {
        cast(raw).shutdowns += 1;
    }
    fn query(_: *anyopaque, _: host_tools.Invocation, _: std.mem.Allocator) !host_tools.Result {
        return error.UnexpectedDispatch;
    }
    fn worker(_: *anyopaque, _: *Bridge, invocation: host_tools.Invocation, _: std.mem.Allocator, _: ?*provider.CancelToken) !host_tools.Result {
        return .{ .status = .succeeded, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
    }
    fn install(self: *@This(), bridge: *Bridge, owner: identity.SessionHandle, hooks: *const legacy.Adapter.VTable) !void {
        const child = try bridge.allocator.create(Child);
        child.* = .{ .owner = owner, .adapter = .{ .context = self, .vtable = hooks }, .member = .{ .owner = owner, .plugin_id = "fixture", .context = self, .bindings = &.{} } };
        try bridge.children.append(bridge.allocator, child);
    }
    fn table(bridge: *Bridge, authority: host_tools.Context, contributions: []const host_tools.Contribution) !void {
        try bridge.configureHost(.{ .context = authority, .handler_context = bridge, .invoke = query, .invoke_worker = worker, .contributions = contributions });
        bridge.captured_scope = .{ .owner = authority.binding, .members = .{} };
        bridge.table = try tools.RequestTable.initWithHost(bridge.allocator, bridge.captured_scope.?, &.{}, &.{}, authority, bridge.host_binding.?.contributions);
        bridge.wire = try tools.providerDefinitions(&bridge.table.?, bridge.table.?.arena.allocator());
    }
    fn vtable() legacy.Adapter.VTable {
        // Only cleanup/metadata hooks can be touched in these tests. Undefined
        // command/content callbacks make accidental invocation fail loudly.
        var value: legacy.Adapter.VTable = undefined;
        value.clear = clear;
        value.destroy = destroy;
        value.pump = pump;
        value.risk = risk;
        value.impact = impact;
        value.stop = stop;
        value.shutdown = shutdown;
        return value;
    }
};

test "SSH reconnect locks interrupted command targets and permits independent operations" {
    const first: identity.SessionHandle = .{ .session_id = @fromBackingInt(1) };
    const second: identity.SessionHandle = .{ .session_id = @fromBackingInt(2) };
    const peer: identity.SessionHandle = .{ .session_id = @fromBackingInt(3) };
    const command = @import("../host/terminal_execution.zig").digest("pwd");
    const independent = @import("../host/terminal_execution.zig").digest("df -h");
    const entries = [_]CommandTarget{
        .{ .operation = 1, .owner = first, .command = command, .disconnected = true },
        .{ .operation = 1, .owner = second, .command = command },
    };
    try std.testing.expectError(error.ReconnectTargetUnavailable, Bridge.validateCommandTarget(&entries, 1, first, command));
    try std.testing.expectError(error.ReconnectTargetChanged, Bridge.validateCommandTarget(&entries, 1, peer, independent));
    try std.testing.expectError(error.ReconnectTargetChanged, Bridge.validateCommandTarget(&entries, 2, peer, command));
    try Bridge.validateCommandTarget(&entries, 1, second, command);
    try Bridge.validateCommandTarget(&entries, 2, peer, independent);
    try Bridge.validateCommandTarget(&entries, 2, try first.nextGeneration(), command);
}

test "host bridge member close revokes only that member while group Task continues" {
    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();
    var probe: QueryCleanupProbe = .{ .pending = false };
    var hooks = QueryCleanupProbe.vtable();
    const first: identity.SessionHandle = .{ .session_id = @fromBackingInt(41), .generation = 3 };
    const second: identity.SessionHandle = .{ .session_id = @fromBackingInt(42), .generation = 1 };
    const authority: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 7 }, .binding_revision = 1, .grant_revision = 1 };
    try QueryCleanupProbe.table(&bridge, authority, &@import("../ai/host_queries.zig").contributions);
    try probe.install(&bridge, first, &hooks);
    try probe.install(&bridge, second, &hooks);
    try std.testing.expectEqual(Application.CloseReceipt.released, bridge.stopOwner(first));
    try std.testing.expect(!bridge.stopped.load(.acquire));
    try std.testing.expect(!bridge.children.items[0].member.authorized);
    try std.testing.expect(bridge.children.items[1].member.authorized);
    try std.testing.expect(bridge.host_binding.?.context.eql(authority));
    _ = bridge.stopGroup(7);
    try std.testing.expect(bridge.stopped.load(.acquire));
}

test "host restricted Tasks retain unknown cleanup ownership and allow only grouping" {
    const a = std.testing.allocator;
    const contributions = @import("../ai/host_queries.zig").contributions ++ @import("../ai/host_execution.zig").contributions ++ @import("../ai/host_lifecycle.zig").contributions ++ @import("../ai/fetch_url.zig").contributions;
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(41), .generation = 3 };
    const original: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 41 }, .binding_revision = 1, .grant_revision = 1 };
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var probe: QueryCleanupProbe = .{};
    defer probe.pending = false;
    var vtable = QueryCleanupProbe.vtable();
    try QueryCleanupProbe.table(&bridge, original, &contributions);
    try probe.install(&bridge, owner, &vtable);
    // The native owner may have already returned an unknown ToolResult. Its
    // identity, table, scope and cleanup callbacks must survive the next Task.
    try bridge.beginRequest();
    try std.testing.expect(bridge.queries_only);
    try std.testing.expectEqual(@as(usize, 1), bridge.retired.items.len);
    const retained = bridge.retired.items[0];
    try std.testing.expectEqual(owner, retained.children.items[0].owner);
    try std.testing.expect(retained.requestTable().?.host_context.?.eql(original));
    try std.testing.expect(bridge.writeRisk(owner));
    try std.testing.expect(bridge.closeImpact(owner).remote_effect_unknown);
    probe.receipt = .awaiting;
    try std.testing.expectEqual(Application.CloseReceipt.awaiting, bridge.stopOwner(owner));
    probe.receipt = .unknown;
    try std.testing.expectEqual(Application.CloseReceipt.unknown, bridge.stopOwner(owner));
    var current = original;
    for (0..3) |_| {
        current.task_id = identity.TaskId.generate();
        try QueryCleanupProbe.table(&bridge, current, &contributions);
        try std.testing.expectEqual(@as(usize, 7), bridge.requestTable().?.entries.len);
        try std.testing.expectEqual(@as(usize, 1), bridge.retired.items.len);
        try std.testing.expect(bridge.retired.items[0] == retained);
        var invocation: host_tools.Invocation = .{ .context = current, .authority = .conversation_context, .operation_id = 1, .turn_id = 1, .call_id = "query", .tool_id = "host.get_current_context", .arguments = .{ .object = .empty }, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
        var result = try bridge.dispatchHost(invocation, a, null);
        defer result.deinit(a);
        try result.validate(current, 1);
        invocation.tool_id = "host.create_group";
        invocation.authority = .lifecycle;
        var group = try bridge.dispatchHost(invocation, a, null);
        defer group.deinit(a);
        try group.validate(current, 1);
        invocation.authority = .conversation_context;
        invocation.tool_id = "host.run_in_terminal";
        try std.testing.expectError(error.ToolNotAvailable, bridge.dispatchHost(invocation, a, null));
        invocation.tool_id = "host.open_session";
        try std.testing.expectError(error.ToolNotAvailable, bridge.dispatchHost(invocation, a, null));
        invocation.tool_id = "host.fetch_url";
        try std.testing.expectError(error.ToolNotAvailable, bridge.dispatchHost(invocation, a, null));
        invocation.context = original;
        try std.testing.expectError(error.ScopeChanged, bridge.dispatchHost(invocation, a, null));
        try bridge.beginRequest();
    }
    // The collection is explicitly bounded even if a caller violates the
    // metadata-only preparation contract.
    try std.testing.expectError(error.ToolCleanupPending, bridge.retainPrepared());
    var sessions = try @import("../host/session_host.zig").SessionHost.init(a, &.{});
    defer sessions.deinit();
    var config: @import("../config/config.zig").Config = .{};
    var workspace: @import("workspace.zig").Workspace = undefined;
    workspace.app_config = &config;
    var app: Application.ApplicationHost = undefined;
    app.workspace = &workspace;
    app.sessions = &sessions;
    app.mappings = .empty;
    bridge.pump(&app);
    try std.testing.expectEqual(@as(usize, 1), probe.pumps);
    try std.testing.expectEqual(@as(usize, 0), probe.destroyed);
    bridge.shutdown(&app);
    try std.testing.expectEqual(@as(usize, 1), probe.shutdowns);
    try std.testing.expectError(error.ToolCleanupPending, bridge.clear());
    probe.pending = false;
    bridge.pump(&app);
    try std.testing.expectEqual(@as(usize, 1), probe.destroyed);
    try std.testing.expectEqual(@as(usize, 0), bridge.retired.items.len);
    try std.testing.expect(!bridge.writeRisk(owner));
    // The installed table stays narrowed until a fresh catalog is published
    // at the next round of this very Task.
    try std.testing.expect(bridge.queries_only);
    try std.testing.expect(!bridge.refreshQueriesOnly());
    var restored = Bridge.init(a);
    defer restored.deinit();
    try QueryCleanupProbe.table(&restored, current, &contributions);
    try bridge.replacePreparedExact(&restored);
    try std.testing.expect(!bridge.queries_only);
    try std.testing.expect(bridge.requestTable().?.host_context.?.eql(current));
    try std.testing.expect(bridge.requestTable().?.entries.len > 6);
}

test "host authority refresh narrows its cloned directory while preserving original cleanup ownership" {
    const a = std.testing.allocator;
    const contributions = @import("../ai/host_queries.zig").contributions ++ @import("../ai/host_execution.zig").contributions;
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(8), .generation = 2 };
    const original: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 8 }, .binding_revision = 1, .grant_revision = 1 };
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var probe: QueryCleanupProbe = .{};
    defer probe.pending = false;
    var vtable = QueryCleanupProbe.vtable();
    try QueryCleanupProbe.table(&bridge, original, &contributions);
    try probe.install(&bridge, owner, &vtable);
    var refreshed = original;
    refreshed.binding = .{ .group = 7 };
    refreshed.binding_revision += 1;
    var next = Bridge.init(a);
    defer next.deinit();
    try QueryCleanupProbe.table(&next, refreshed, &contributions);
    try bridge.replacePrepared(&next);
    var cloned = try tools.cloneTable(bridge.requestTable().?, a);
    defer cloned.deinit();
    try std.testing.expect(bridge.queries_only);
    try std.testing.expect(cloned.host_context.?.eql(refreshed));
    try std.testing.expectEqual(@as(usize, 7), cloned.entries.len);
    var wait_wire: [64]u8 = undefined;
    try std.testing.expect(cloned.lookup(try tools.encodeName(&wait_wire, cleanup_wait_id)) != null);
    try std.testing.expect(bridge.retired.items[0].requestTable().?.host_context.?.eql(original));
    try std.testing.expect(bridge.writeRisk(owner));
    try std.testing.expectEqual(@as(usize, 0), probe.destroyed);
    // A later refresh cannot widen the same metadata Task by passing a fresh
    // candidate with a normal catalog, even while old cleanup is unchanged.
    var later = Bridge.init(a);
    defer later.deinit();
    refreshed.binding_revision += 1;
    try QueryCleanupProbe.table(&later, refreshed, &contributions);
    try bridge.replacePrepared(&later);
    try std.testing.expect(bridge.queries_only);
    try std.testing.expectEqual(@as(usize, 7), bridge.requestTable().?.entries.len);
    try std.testing.expectEqual(@as(usize, 1), bridge.retired.items.len);
}

test "host controller exchange releases its lock and cancels an undispatched query" {
    const a = std.testing.allocator;
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const authority: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 7 }, .binding_revision = 1, .grant_revision = 1 };
    const Fixture = struct {
        bridge: *Bridge,
        calls: usize = 0,
        fn handle(raw: *anyopaque, invocation: host_tools.Invocation, _: std.mem.Allocator) !host_tools.Result {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // The worker also takes this mutex briefly while observing ready.
            // Distinguish ordinary contention from a lock held across callback.
            var attempts: usize = 0;
            while (!self.bridge.mutex.tryLock()) : (attempts += 1) {
                if (attempts == 128) return error.ControllerLockHeld;
                var delay: std.c.timespec = .{ .sec = 0, .nsec = 100_000 };
                _ = std.c.nanosleep(&delay, null);
            }
            self.bridge.mutex.unlock();
            self.calls += 1;
            return .{ .status = .succeeded, .receipt = .{ .conversation_id = invocation.context.conversation_id, .task_id = invocation.context.task_id, .operation_id = invocation.operation_id, .binding_revision = invocation.context.binding_revision } };
        }
    };
    var fixture: Fixture = .{ .bridge = &bridge };
    try bridge.configureHost(.{ .context = authority, .handler_context = &fixture, .invoke = Fixture.handle, .contributions = &@import("../ai/host_queries.zig").contributions });
    const Worker = struct {
        bridge: *Bridge,
        request: host_tools.Invocation,
        cancel: provider.CancelToken = .{},
        result: ?host_tools.Result = null,
        failure: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            self.result = Bridge.executeHost(self.bridge, self.request, a, &self.cancel) catch |err| blk: {
                self.failure = err;
                break :blk null;
            };
            self.done.store(true, .release);
        }
    };
    var worker: Worker = .{ .bridge = &bridge, .request = .{ .context = authority, .authority = .conversation_context, .operation_id = 1, .turn_id = 1, .call_id = "query", .tool_id = "host.get_current_context", .arguments = .{ .object = .empty }, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) } };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var spins: usize = 0;
    while (!worker.done.load(.acquire) and spins < 400) : (spins += 1) {
        bridge.pumpHost();
        pause();
    }
    worker.cancel.cancel();
    thread.join();
    try std.testing.expect(worker.failure == null);
    var result = worker.result orelse return error.MissingHostResult;
    defer result.deinit(a);
    try result.validate(authority, 1);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    worker.result = null;
    worker.failure = null;
    worker.done.store(false, .release);
    const cancelled_thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    cancelled_thread.join();
    try std.testing.expectEqual(error.CancelledBeforeDispatch, worker.failure.?);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expect(bridge.host_exchange == null);
}

test "large dynamic directory availability never overflows legacy target projection" {
    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const targets = try arena.allocator().alloc(tools.TargetBinding, 300);
    const entries = try arena.allocator().alloc(tools.Entry, 1);
    entries[0] = .{ .definition = .{ .id = "read_remote_file", .schema = "{\"type\":\"object\"}" }, .provider_name = "read_remote_file", .targets = targets };
    bridge.table = .{ .arena = arena, .captured_scope = .{ .owner = .{ .group = 7 }, .members = .{} }, .entries = entries };
    try std.testing.expect(bridge.remoteFilesAvailable());
    try std.testing.expectError(error.TargetProjectionRequired, bridge.toolIds(.read_remote_file));
}

test "fixed PTY mode rejects isolated command before any bridge mailbox or target dispatch" {
    const a = std.testing.allocator;
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const entry: tools.Entry = .{ .definition = .{ .id = "run_command", .schema = "{\"type\":\"object\"}" }, .provider_name = "run_command", .targets = &.{} };
    var table: tools.RequestTable = .{ .arena = .init(a), .captured_scope = .{ .owner = .{ .session = 1 }, .members = .{} }, .entries = &.{entry} };
    defer table.deinit();
    const json = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    defer json.deinit();
    const invocation: tools.DynamicInvocation = .{ .table = &table, .parsed = .{ .json = json, .entry = &entry, .targets = .{}, .arguments_hash = @splat(0) }, .turn_id = 1, .call_id = "fixed-mode", .arguments = "{}", .operation_id = 1 };
    bridge.execution_mode = .interactive;
    try std.testing.expectError(error.ModeConflict, Bridge.executeDynamic(&bridge, invocation, a, null));
    try std.testing.expect(bridge.running == null and bridge.pending == null and bridge.controller == null);
    try std.testing.expectEqual(@as(usize, 0), bridge.children.items.len);
    var broker: approvals.Broker = .{};
    bridge.route_broker = &broker;
    var multi_target = invocation;
    multi_target.parsed.targets.ids[0..2].* = .{ 1, 2 };
    multi_target.parsed.targets.len = 2;
    try std.testing.expectError(error.ModeConflict, Bridge.executeDynamic(&bridge, multi_target, a, null));
    try std.testing.expect(bridge.running == null and bridge.pending == null and bridge.controller == null);
    bridge.queries_only = true;
    bridge.execution_mode = .auto;
    try std.testing.expectError(error.ToolNotAvailable, Bridge.executeDynamic(&bridge, invocation, a, null));
}

test "routing run_command to current terminal returns real plan change with zero target calls" {
    const a = std.testing.allocator;
    const Fixture = struct {
        calls: usize = 0,
        fn invoke(raw: *anyopaque, _: tools.Invocation, _: std.mem.Allocator) !tools.ToolResult {
            @as(*@This(), @ptrCast(@alignCast(raw))).calls += 1;
            return error.UnexpectedDispatch;
        }
        fn hostInvoke(_: *anyopaque, _: host_tools.Invocation, _: std.mem.Allocator) !host_tools.Result {
            return error.UnexpectedDispatch;
        }
    };
    var fixture: Fixture = .{};
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 3 };
    const ctx: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    var broker: approvals.Broker = .{};
    try broker.configure(ctx, 1);
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var mailbox = @import("../ai/step_events.zig").Mailbox.init(a);
    defer mailbox.deinit();
    bridge.events = &mailbox;
    bridge.execution_mode = .ask;
    bridge.captured_scope = .{ .owner = ctx.binding, .members = .{ .ids = .{1} ++ @as([15]u64, @splat(0)), .len = 1 } };
    bridge.host_binding = .{ .context = ctx, .handler_context = &fixture, .invoke = Fixture.hostInvoke, .contributions = &.{} };
    try bridge.configureRouting(&broker, ctx, "请检查", target);
    const binding: tools.ToolBinding = .{ .plugin_id = "route-fixture", .definition_id = "run_command", .handler = Fixture.invoke, .execution = .worker };
    const child = try a.create(Child);
    child.* = .{ .owner = target, .member = .{ .owner = target, .plugin_id = "route-fixture", .context = &fixture, .bindings = &.{binding} } };
    try bridge.children.append(a, child);
    const entry: tools.Entry = .{ .definition = .{ .id = "run_command", .schema = "{\"type\":\"object\"}", .effect = .remote_input, .approval_policy = .always_confirm }, .provider_name = "run_command", .targets = &.{.{ .owner = target, .binding = binding, .context = &fixture, .capability_revision = 1, .policy_revision = 1, .services = &.{} }} };
    var table: tools.RequestTable = .{ .arena = .init(a), .captured_scope = bridge.captured_scope.?, .host_context = ctx, .entries = &.{entry} };
    defer table.deinit();
    const json = "{\"command\":\"pwd\",\"session_ids\":[1]}";
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const invocation: tools.DynamicInvocation = .{ .table = &table, .parsed = .{ .json = parsed, .entry = &entry, .targets = bridge.captured_scope.?.members, .arguments_hash = routing.digest(json) }, .turn_id = 1, .call_id = "route-one", .arguments = json, .operation_id = 1 };
    const Worker = struct {
        bridge: *Bridge,
        invocation: tools.DynamicInvocation,
        result: ?[]tools.ToolResult = null,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.result = Bridge.executeDynamic(self.bridge, self.invocation, std.testing.allocator, null) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var worker: Worker = .{ .bridge = &bridge, .invocation = invocation };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var pending: ?approvals.Snapshot = null;
    for (0..1000) |_| {
        pending = broker.snapshot();
        if (pending != null) break;
        @import("../ai/retry.zig").wait(1, null) catch unreachable;
    }
    if (pending) |snapshot| {
        try broker.chooseRoute(snapshot.sequence, snapshot.arguments_hash, .current_terminal);
        try broker.decide(snapshot.sequence, snapshot.arguments_hash, true);
    } else broker.stop();
    thread.join();
    try std.testing.expect(pending != null);
    if (worker.failure) |err| return err;
    const results = worker.result.?;
    defer a.free(results);
    defer for (results) |*result| result.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(tools.Status.cancelled_unsent, results[0].status);
    try std.testing.expect(std.mem.indexOf(u8, results[0].blocks[0].structured, "requires_plan_change") != null);
    try std.testing.expect(broker.execution_route.resolve(ctx, target, "pwd", .batch).approved);
    const events = try mailbox.drain();
    defer a.free(events);
    var pending_event = false;
    var approved_event = false;
    var cancelled_event = false;
    for (events) |event| {
        defer event.deinit(a);
        try std.testing.expectEqualStrings("route-one", event.call_id);
        if (event.phase == .approval) pending_event = true;
        if (event.phase == .approved) {
            try std.testing.expect(pending_event);
            approved_event = true;
        }
        if (event.phase == .cancelled) {
            cancelled_event = true;
            const failure = try @import("../ai/step_failure.zig").describe(a, .{ .call_id = @constCast(event.call_id), .name = @constCast(event.name), .command = @constCast(event.command), .detail = @constCast(event.detail), .phase = event.phase, .started_ms = event.at_ms });
            defer failure.deinit(a);
            try std.testing.expect(std.mem.indexOf(u8, failure.summary, "requires_plan_change") != null);
            try std.testing.expect(std.mem.indexOf(u8, failure.detail, "运行方式不匹配") != null);
        }
    }
    try std.testing.expect(pending_event and approved_event and cancelled_event);
}

test "routing intent and approval grants cannot expand retired metadata only bridge" {
    const a = std.testing.allocator;
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.queries_only = true;
    const ctx: host_tools.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    var broker: approvals.Broker = .{};
    try broker.configure(ctx, 1);
    const handle: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    try broker.execution_route.select(ctx, .{ .route = .current_terminal, .source = .{ .session = handle } }, "pwd", true);
    try bridge.configureRouting(&broker, ctx, "这次在当前终端执行 `pwd`", handle);
    try std.testing.expect(bridge.route_broker == &broker);
    const invocation: host_tools.Invocation = .{ .context = ctx, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "retired-route", .tool_id = "host.run_in_terminal", .arguments = .{ .object = .empty }, .arguments_json = "{}", .arguments_hash = routing.digest("{}"), .canonical_arguments_hash = routing.digest("{}") };
    var subject: approvals.Subject = .{ .kind = .terminal_command, .target = "session 1", .detail = "pwd" };
    try std.testing.expectError(error.ToolNotAvailable, bridge.prepareHostRoute(invocation, &subject, handle, .current_terminal, a));
    try std.testing.expectError(error.ToolNotAvailable, bridge.requestHostRoute(invocation, subject, a, null));
}

test "fixed execution mode mismatch gives actionable route without dispatch or discovery" {
    const a = std.testing.allocator;
    const context: host_tools.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    var broker: approvals.Broker = .{};
    try broker.configure(context, 1);
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.route_broker = &broker;
    const invocation: host_tools.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "fixed-mode", .tool_id = "run_command", .arguments = .null, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    inline for (.{ .interactive, .isolated_exec }) |mode| {
        bridge.execution_mode = mode;
        var subject: approvals.Subject = .{ .kind = .terminal_command, .target = "session", .detail = "pwd", .impact = "exact command" };
        var result = (try bridge.prepareHostRoute(invocation, &subject, target, if (mode == .isolated_exec) .current_terminal else .batch, a)).?;
        defer result.deinit(a);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, result.blocks[0].structured, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("requires_plan_change", parsed.value.object.get("error_code").?.string);
        try std.testing.expect(!parsed.value.object.get("side_effect_started").?.bool);
        try std.testing.expectEqualStrings(if (mode == .isolated_exec) "run_command" else "host__run_uin_uterminal", parsed.value.object.get("next_tool").?.string);
        try std.testing.expect(bridge.running == null and bridge.pending == null and bridge.host_exchange == null);
    }
    bridge.execution_mode = .interactive;
    var terminal_call = invocation;
    terminal_call.tool_id = "host.run_in_terminal";
    for ([_]routing.Route{ .current_terminal, .new_terminal }) |route| {
        var subject: approvals.Subject = .{ .kind = .terminal_command, .target = "session", .detail = "pwd" };
        try std.testing.expect((try bridge.prepareHostRoute(terminal_call, &subject, target, route, a)) == null);
        try std.testing.expectEqual(route, subject.route.?.choice.route);
        try std.testing.expect(!subject.route.?.selectable);
    }
}

test "live permission pending dynamic calls resume once for both confirmation policies" {
    const a = std.testing.allocator;
    const Fixture = struct {
        calls: usize = 0,
        fn invoke(raw: *anyopaque, request: tools.Invocation, _: std.mem.Allocator) !tools.ToolResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .status = .succeeded, .receipt = .{ .owner = request.owner, .operation_id = request.operation_id } };
        }
    };
    const Worker = struct {
        bridge: *Bridge,
        invocation: tools.DynamicInvocation,
        result: ?[]tools.ToolResult = null,
        failure: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            self.result = Bridge.executeDynamic(self.bridge, self.invocation, a, null) catch |err| blk: {
                self.failure = err;
                break :blk null;
            };
            self.done.store(true, .release);
        }
    };
    for ([_]tools.ApprovalPolicy{ .confirm, .always_confirm }) |approval_policy| {
        var fixture: Fixture = .{};
        var bridge = Bridge.init(a);
        defer bridge.deinit();
        const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1) };
        const captured: scope.Scope = .{ .owner = .{ .session = 1 }, .members = .{ .ids = .{1} ++ @as([15]u64, @splat(0)), .len = 1 } };
        bridge.captured_scope = captured;
        const binding: tools.ToolBinding = .{ .plugin_id = "live-permission-fixture", .definition_id = "fixture.write", .handler = Fixture.invoke, .execution = .worker };
        const child = try a.create(Child);
        child.* = .{ .owner = target, .member = .{ .owner = target, .plugin_id = binding.plugin_id, .context = &fixture, .bindings = &.{binding} } };
        try bridge.children.append(a, child);
        const entry: tools.Entry = .{ .definition = .{ .id = "fixture.write", .schema = "{\"type\":\"object\"}", .effect = .resource_write, .approval_policy = approval_policy }, .provider_name = "fixture.write", .targets = &.{.{ .owner = target, .binding = binding, .context = &fixture, .capability_revision = 1, .policy_revision = 1, .services = &.{} }} };
        var table: tools.RequestTable = .{ .arena = .init(a), .captured_scope = captured, .entries = &.{entry} };
        defer table.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
        defer parsed.deinit();
        const invocation: tools.DynamicInvocation = .{ .table = &table, .parsed = .{ .json = parsed, .entry = &entry, .targets = captured.members, .arguments_hash = routing.digest("{}") }, .turn_id = 1, .call_id = "live-pending", .arguments = "{}", .operation_id = 1 };
        var worker: Worker = .{ .bridge = &bridge, .invocation = invocation };
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        defer thread.join();
        // Always release the worker even when a test expectation fails.
        defer bridge.stopped.store(true, .release);
        var pending: ?Approval = null;
        for (0..1000) |_| {
            pending = bridge.pendingApproval();
            if (pending != null or worker.done.load(.acquire)) break;
            pause();
        }
        try std.testing.expect(pending != null);
        bridge.setPermissionMode(.auto);
        for (0..1000) |_| {
            if (worker.done.load(.acquire)) break;
            pause();
        }
        try std.testing.expect(worker.done.load(.acquire));
        if (worker.failure) |err| return err;
        const results = worker.result.?;
        defer a.free(results);
        defer for (results) |*result| result.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), fixture.calls);
        try std.testing.expectEqual(tools.Status.succeeded, results[0].status);
        try std.testing.expect(bridge.pendingApproval() == null);
    }
}

test "API2 image offload reader uses live approval and the worker conversation lookup" {
    const a = std.testing.allocator;
    const refs = @import("../ai/image_attachments.zig");
    const offload = @import("../ai/image_offload.zig");
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const Fixture = struct {
        messages: []const provider.Message,
        lookups: usize = 0,
        approve: bool = false,
        fn find(raw: *anyopaque, owner: identity.SessionHandle, reference: []const u8) !refs.ContentRef {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.lookups += 1;
            return offload.find(self.messages, reference, owner);
        }
        fn approval(raw: *anyopaque, _: tools.DynamicInvocation, _: *tools.ApprovalTicket, _: ?*provider.CancelToken) !bool {
            const bridge: *Bridge = @ptrCast(@alignCast(raw));
            const self: *@This() = @ptrCast(@alignCast(bridge.image_lookup.?.context));
            return self.approve;
        }
        fn unexpected(_: *anyopaque, _: tools.Invocation, _: std.mem.Allocator) !tools.ToolResult {
            return error.ImageReaderMustUseConversationLookup;
        }
    };
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(171), .generation = 3 };
    var image = try refs.ContentRef.create(a, "fixture", png, 1, .{});
    defer image.release();
    const reference = try offload.reference(a, image);
    defer a.free(reference);
    var fixture: Fixture = .{ .messages = &.{.{ .content = "old screen", .offloaded_images = &.{.{ .reference = image, .owner = owner }} }} };
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const captured: scope.Scope = .{ .owner = .{ .session = 171 }, .members = .{ .ids = .{171} ++ @as([15]u64, @splat(0)), .len = 1 } };
    bridge.captured_scope = captured;
    bridge.image_lookup = .{ .context = &fixture, .find = Fixture.find };
    const child = try a.create(Child);
    const bindings = [_]tools.ToolBinding{.{ .plugin_id = "bmc_ikvm", .definition_id = offload.tool_id, .handler = Fixture.unexpected, .execution = .worker }};
    child.* = .{ .owner = owner, .member = .{ .owner = owner, .plugin_id = "bmc_ikvm", .context = &fixture, .bindings = &bindings } };
    try bridge.children.append(a, child);
    // Isolate the image reader here; typed BMC service admission is covered by
    // the production gateway tests, while all live API-2 authority gates run.
    var definition = @import("../plugins/bmc_ikvm/tools.zig").definitions[7];
    definition.required_services = &.{};
    var table = try tools.RequestTable.init(a, captured, &.{definition}, &.{child.member});
    defer table.deinit();
    const wire = try tools.providerDefinitions(&table, table.arena.allocator());
    const schema_value = try std.json.parseFromSlice(std.json.Value, a, wire[0].dynamic.?.schema, .{});
    defer schema_value.deinit();
    try std.testing.expectEqual(@as(i64, 171), schema_value.value.object.get("properties").?.object.get("session_ids").?.object.get("items").?.object.get("enum").?.array.items[0].integer);
    const args = try std.fmt.allocPrint(a, "{{\"session_ids\":[171],\"image_ref\":\"{s}\"}}", .{reference});
    defer a.free(args);
    var parsed = try table.parse(a, wire[0].name(), args);
    defer parsed.deinit();
    var invocation: tools.DynamicInvocation = .{ .table = &table, .parsed = parsed, .turn_id = 1, .call_id = "reread", .arguments = args, .operation_id = 1 };
    const runtime: tools.Runtime = .{ .context = &bridge, .live_scope = Bridge.liveScope, .live_members = Bridge.liveMembers, .current_policy = Bridge.currentPolicy, .now_ms = Bridge.timeNow, .approval = Fixture.approval, .operations = bridge.operationHistory(), .invoke = Bridge.invoke };
    try std.testing.expectError(error.ToolApprovalRejected, runtime.execute(invocation, a, null));
    try std.testing.expectEqual(@as(usize, 0), fixture.lookups);
    fixture.approve = true;
    invocation.operation_id = 2;
    const results = try runtime.execute(invocation, a, null);
    defer {
        for (results) |*result| result.deinit(a);
        a.free(results);
    }
    try std.testing.expectEqual(@as(usize, 1), fixture.lookups);
    try std.testing.expectEqual(tools.Status.succeeded, results[0].status);
    try std.testing.expectEqualSlices(u8, png, results[0].blocks[1].image_ref.content().?.bytes);
    try std.testing.expectEqual(@as(usize, 0), fixture.messages[0].images.len);
    try std.testing.expectError(error.ToolOperationAlreadyRecorded, runtime.execute(invocation, a, null));
    bridge.policy.allow_read = false;
    invocation.operation_id = 3;
    try std.testing.expectError(error.ToolExecutionDenied, runtime.execute(invocation, a, null));
    try std.testing.expectEqual(@as(usize, 1), fixture.lookups);
}

test "session capabilities BMC native catalog keeps image input tools without terminal controls" {
    const a = std.testing.allocator;
    const Session = @import("../host/session_host.zig");
    const plugins = @import("../host/plugin_registry.zig");
    const bmc = @import("../plugins/bmc_ikvm/tools.zig");
    const ai_control = @import("../plugins/bmc_ikvm/ai_control.zig");
    const Driver = struct {
        fn validate(_: []const u8) !void {}
        fn create(_: *anyopaque, _: Session.CreateRequest) !void {}
        fn cancel(_: *anyopaque, _: Session.OperationKey) Session.CloseReceipt {
            return .released;
        }
        fn close(_: *anyopaque, _: identity.SessionHandle, _: Session.OperationKey) !Session.CloseReceipt {
            return .released;
        }
        fn stale(_: *anyopaque, _: identity.SessionHandle, _: Session.OperationKey) void {}
        fn tool(_: *anyopaque, _: tools.Invocation, _: std.mem.Allocator) !tools.ToolResult {
            return error.UnexpectedDispatch;
        }
        fn query(_: *anyopaque, _: host_tools.Invocation, _: std.mem.Allocator) !host_tools.Result {
            return error.UnexpectedDispatch;
        }
    };
    var driver: u8 = 0;
    const bindings = bmc.bindings(Driver.tool);
    // Real BMC definitions and AI service; the factory boundary is controlled
    // so catalog preparation never starts a network worker or sends input.
    const manifest: plugins.PluginManifest = .{
        .id = "bmc_ikvm",
        .display_name = "BMC",
        .workspace_kind = "kvm",
        .content_renderer = "kvm",
        .integration = .{ .ai = true },
        .quick_create = .{ .validate_payload = Driver.validate },
        .session_factory = .{ .context = &driver, .vtable = &.{ .create = Driver.create, .cancel = Driver.cancel, .close = Driver.close, .release_stale = Driver.stale } },
        .services = &@import("../plugins/bmc_ikvm/plugin.zig").declared_services,
        .required_services = &.{ai_control.definition},
        .tool_definitions = &bmc.definitions,
        .tools = bindings[3..],
        .ai_context = .{ .identity = "BMC" },
    };
    var sessions = try Session.SessionHost.initPlugins(a, &.{manifest}, &.{.{ .kind = "kvm", .shared_renderer = true }});
    defer sessions.deinit();
    const accepted = try sessions.create(.{ .plugin = .{ .protocol_id = "bmc_ikvm", .name = "BMC", .payload = "{}" } }, .{ .window_id = @fromBackingInt(1), .workspace_id = @fromBackingInt(1) });
    var budget = @import("../host/frame_budget.zig").Budget.init(1024 * 1024);
    defer budget.deinit() catch unreachable;
    var frame = @import("../plugins/bmc_ikvm/framebuffer.zig").Service.init(a, accepted.handle, &budget);
    defer frame.deinit() catch unreachable;
    var input = @import("../plugins/bmc_ikvm/remote_input.zig").Service.init(accepted.handle);
    defer input.close();
    var control = ai_control.Service.init(accepted.handle, &frame, &input);
    defer control.close();
    try std.testing.expect(try sessions.readyPlugin(accepted.handle, accepted.operation, &.{control.binding()}));
    var domain: Application.Domain = undefined;
    domain.operation_history = operations.Store.init(a);
    defer domain.operation_history.deinit();
    var workspace: @import("workspace.zig").Workspace = undefined;
    workspace.tabs = .empty;
    defer workspace.tabs.deinit(a);
    var tab: @import("workspace.zig").SessionTab = .{ .id = 1, .tab_id = @fromBackingInt(1), .content_owner = .{ .session = accepted.handle }, .host_id = 1, .host_index = 0, .host_snapshot = null, .root = undefined };
    try workspace.tabs.append(a, &tab);
    var app: Application.ApplicationHost = undefined;
    app.workspace = &workspace;
    app.domain = &domain;
    app.sessions = &sessions;
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const contributions = @import("../ai/host_queries.zig").contributions ++ @import("../ai/host_terminal_queries.zig").contributions ++ @import("../ai/host_execution.zig").contributions ++ .{@import("../ai/batch_output.zig").contribution};
    try bridge.configureHost(.{ .context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = @backingInt(accepted.handle.session_id) }, .binding_revision = 1, .grant_revision = 1 }, .handler_context = &driver, .invoke = Driver.query, .contributions = &contributions });
    try bridge.prepare(&app, accepted.handle);
    const prompt = @import("../ai/session_prompt.zig");
    for (bindings[3..]) |binding| try std.testing.expect(prompt.has(bridge.wire, binding.definition_id));
    for (@import("../ai/host_terminal_queries.zig").contributions ++ @import("../ai/host_execution.zig").contributions ++ .{@import("../ai/batch_output.zig").contribution}) |contribution| try std.testing.expect(!prompt.has(bridge.wire, contribution.definition.id));
    const system = try prompt.build(a, .auto, bridge.wire);
    defer a.free(system);
    try std.testing.expect(std.mem.indexOf(u8, system, "KVM pixels") != null);
    try std.testing.expect(std.mem.indexOf(u8, system, "host.run_in_terminal") == null);
}

test "AI transfer worker controller dispatch and durable replay use the real approval bridge" {
    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();
    try @import("../ai_transfer_tests.zig").exerciseWorker(&bridge, Bridge.pumpControllerTask);
}
