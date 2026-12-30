//! Controller-thread host execution supervisor. Backend resolves and authorizes
//! exact live targets; workers retain every PTY/SSH/native input operation.
const std = @import("std");
const identity = @import("../host/identity.zig");
const terminal = @import("../host/terminal_service.zig");
const execution = terminal.execution;
const host = @import("host_tools.zig");
const journal_mod = @import("lifecycle_journal.zig");
const ref_field = "\"execution_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128}";
const key_field = "\"request_key\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128,\"description\":\"Optional. Use 1 to 128 ASCII letters, digits, or these characters: - _ . : . Omit to derive a per-call key automatically; reuse the same key only to inspect or retry an identical request.\"}";
const wait_fields = "\"wait_ms\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":30000}";
const until_field = "\"until\":{\"type\":\"string\",\"enum\":[\"revision\",\"decision\",\"terminal\"]}";
const output_fields = "\"output_cursor\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128,\"description\":\"Use the exact next_cursor string from the previous result.\"},\"max_bytes\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":65536}";
const default_decision_wait_ms = 5 * std.time.ms_per_min;
pub const contributions = [_]host.Contribution{
    tool("run_in_terminal", "Execute the exact approved command in the same authorized, ready terminal and shell. Local private integration and SSH shell events provide different evidence: inspect snapshot.completion_source. shell_reported events are cooperative shell reports, not tamper-proof private receipts. Saves the same-PTY START/END observation interval; output_scope=session_interval and output_attribution describe its limits, never complete exclusive command output. Requires a durable recording barrier and a ready input boundary. Fixed modes and write approvals still apply. Optional wait_ms (suggest 2000 for short commands) waits for a decision in this same call. Returns the real result or original execution_ref; use host.wait_execution with until=decision for ongoing work. wait_interrupted describes only an interrupted observation wait: preserve the original execution and never assume the command was unsent. Provide shell_id and shell_revision together or omit both. For nested shells, both are required; map control.shell_context.id and revision from host.read_terminal (include_control=true) or host.get_session to shell_id and shell_revision, only for the same intended terminal and shell. On ShellContextRequired no command was sent: follow the read-only next_tool hint, then use the observed pair and a fresh request_key only after verifying the intended shell. Do not retry unchanged or switch to a parent shell. Use ordinary ssh/su/bash/zsh/container interactive commands. A shell_switch notice is a candidate, not proof of entry. When the terminal is occupied, occupied_policy selects the behavior: wait (default) waits up to 30 seconds for the same terminal and shell, revalidates its authority, and then requests command approval; new_session returns the next read-only discovery or lifecycle approval step without creating a session; reject fails immediately with the known occupancy information. A timed-out or interrupted wait has not sent the command. On ShellPromptNotObserved the host recovers the shell automatically within this same call; only when automatic recovery fails, inspect host.read_terminal/host.get_session and use host.attach_shell manually, then submit only the unsent business command. For unknown outcomes read the screen/output and verify results; never invent an exit code or replay effects. effect_state is separate from process completion: not_started means no command bytes were submitted; executed means the approved command reached a known normal end (its ordinary business-effect limits still apply); partial_possible means a submitted command was stopped or ended by interrupt/signal and only part of its changes may exist; unknown means even submission/outcome is unconfirmed. On partial_possible, verify the observed target state read-only before retrying or starting dependent writes; never retry the interrupted command automatically. After ShellContextExitedWithoutCompletion, use host.get_session to confirm the parent Shell is prompt_ready and input_ready. Use its current shell_id and shell_revision for a new command on that parent. The child result stays unknown. Do not repeat failed execution until readiness or shell context changes. IntegrationUnavailable writes no command. Never replay an unknown outcome with a new request_key.", "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"session_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128},\"command\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":65534},\"shell_id\":{\"type\":\"string\",\"minLength\":32,\"maxLength\":32},\"shell_revision\":{\"type\":\"integer\",\"minimum\":0},\"occupied_policy\":{\"type\":\"string\",\"enum\":[\"wait\",\"new_session\",\"reject\"]}," ++ key_field ++ "," ++ wait_fields ++ "},\"required\":[\"session_ref\",\"command\"]}"),
    tool("get_execution", "Read a previously admitted execution by its original execution_ref. This read uses no new shell command or recording slot. Use next_cursor to read new bytes. output_retained means only previously captured output is available and later progress is unconfirmed. After reconnect use the same reference for old evidence, and an authorized read-only file tool for an existing job log. A new shell prompt or printed marker never proves the old command completed.", "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ ref_field ++ "," ++ output_fields ++ "},\"required\":[\"execution_ref\"]}"),
    tool("wait_execution", "For an ongoing command, call once with its execution_ref and until=decision, omitting wait_ms. The host waits within the task budget, or up to five minutes when no task deadline is set, for a foreground result, explicit input request, failure, unknown outcome or takeover. Ordinary output stays buffered. Explicit wait_ms requests a shorter bounded observation. Use after_revision with until=revision to wait for a newer revision. If the wait times out or is interrupted, use the returned state and preserve the original execution_ref; do not replay the command or start a shell sleep to check it.", "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ ref_field ++ "," ++ output_fields ++ "," ++ until_field ++ ",\"after_revision\":{\"type\":\"integer\",\"minimum\":0},\"wait_ms\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":30000}},\"required\":[\"execution_ref\"]}"),
    tool("send_execution_input", "Send input to the current execution using its live input capability, current fence and fresh per-input approval. Supply exactly one of text, key=enter, or host_secret_request=true. Omit the other two fields. controlled_line is a helper-attested consumer; terminal_stream only authorizes ordinary PTY bytes and does not prove which foreground program consumes them or that it is waiting. A written receipt means native write completed, not foreground consumption. Text is a single line of UTF-8, at most 4096 bytes, with no control characters. host_secret_request is supported only by the explicit Local native zerowork_secret_consume sink, which consumes and erases a secret without delivering it to arbitrary programs. Unknown password/OTP consumers require user takeover; never send secrets as text. Use user takeover for unknown input targets, raw/TUI interaction or secrets; never infer input authority from prompt text.", "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ ref_field ++ "," ++ key_field ++ ",\"text\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":4096},\"key\":{\"type\":\"string\",\"enum\":[\"enter\"]},\"host_secret_request\":{\"type\":\"boolean\",\"enum\":[true],\"description\":\"Set to true only to request the supported native secret collector. Omit when sending text or Enter.\"}},\"required\":[\"execution_ref\"]}"),
    tool("stop_execution", "Revoke future AI input for this exact execution and request only its supported foreground interrupt. A successful stop response is only a request, not proof that the process exited, that the command was interrupted, or that its side effects are settled. Use host.wait_execution with until=decision, or wait_ms here, for the real completion or unknown outcome. Do not describe the command as stopped or cancelled from terminal output or a returned prompt. When the real finish arrives, effect_state separate from process completion reports not_started, executed, partial_possible, or unknown; partial_possible requires read-only verification of the target before retrying or dependent writes. Release is distinct from process exit; unknown effects stay unknown. This never aborts a shared SSH transport or closes a borrowed terminal.", "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ ref_field ++ "," ++ key_field ++ "," ++ wait_fields ++ "},\"required\":[\"execution_ref\"]}"),
    tool("attach_shell", @import("shell_attachment.zig").description, @import("shell_attachment.zig").schema),
};
fn tool(comptime name: []const u8, description: []const u8, schema: []const u8) host.Contribution {
    const observing = std.mem.eql(u8, name, "get_execution") or std.mem.eql(u8, name, "wait_execution");
    return .{ .authority = .execution_control, .definition = .{ .id = "host." ++ name, .description = description, .schema = schema, .effect = if (observing) .read_state else .remote_input, .approval_policy = if (observing) .read_only else .always_confirm } };
}
pub fn supports(name: []const u8) bool {
    for (contributions) |item| if (std.mem.eql(u8, item.definition.id, name)) return true;
    return false;
}
pub fn needsShellObservation(failure: anyerror) bool {
    return failure == error.ShellPromptNotObserved or failure == error.IntegrationUnavailable or failure == error.ShellContextChanged or failure == error.ShellContextRequired;
}

pub fn needsInputObservation(failure: anyerror) bool {
    return failure == error.InputConflict or failure == error.TerminalInputConflictChanged;
}

pub const OccupiedPolicy = enum { wait, new_session, reject };
pub fn occupiedPolicy(arguments: std.json.Value) !OccupiedPolicy {
    if (arguments != .object) return error.InvalidArguments;
    const value = arguments.object.get("occupied_policy") orelse return .wait;
    if (value != .string) return error.InvalidArguments;
    return std.meta.stringToEnum(OccupiedPolicy, value.string) orelse error.InvalidArguments;
}

/// No command or session has been created when the occupied target is
/// rejected. A new session always goes through the regular lifecycle tools.
pub fn occupiedResult(allocator: std.mem.Allocator, invocation: host.Invocation, policy: OccupiedPolicy, waited_ms: u64) !host.Result {
    const reference = try string(invocation.arguments, "session_ref");
    const needs_new_session = policy == .new_session;
    const create_group_first = needs_new_session and invocation.context.child_origin == null and invocation.context.binding == .session;
    var name: [64]u8 = undefined;
    const next_tool = if (needs_new_session)
        try @import("plugin_tools.zig").encodeName(&name, if (create_group_first) "host.create_group" else "host.get_current_context")
    else
        try @import("plugin_tools.zig").encodeName(&name, "host.read_terminal");
    const lifecycle_tools = if (needs_new_session)
        try @import("plugin_tools.zig").toolHints(allocator, if (create_group_first) &.{ "host.create_group", "host.open_session" } else if (invocation.context.child_origin != null) &.{ "host.create_group", "host.open_session" } else &.{"host.open_session"})
    else
        null;
    defer if (lifecycle_tools) |value| allocator.free(value);
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .error_code = if (policy == .wait) "TerminalWaitTimedOut" else "TerminalBusy",
        .state = "cancelled_unsent",
        .message = if (create_group_first) "原终端被占用，命令未发送，也没有创建新会话。可先调用 next_tool，经现有审批流程建立工作组；成功后刷新上下文，再按可用来源调用 lifecycle_tools 并等待新会话就绪。工具可用性和权限由宿主验证。" else if (needs_new_session) "原终端被占用，命令未发送，也没有创建新会话。先调用 next_tool 只读确认当前工作组、可用来源和工具，再按结果使用 lifecycle_tools 经现有审批流程创建并等待新会话就绪；没有可用来源时不要猜测或自行创建。" else if (policy == .wait) "等待终端就绪超时，命令未发送。请先查看原终端，再决定下一步。" else "终端正被其他操作占用，命令未发送。请先查看原终端，再决定下一步。",
        .occupier_summary = "终端正被其他操作占用，具体命令未知。",
        .waited_ms = waited_ms,
        .side_effect_started = false,
        .local_released = true,
        .remote_effect_unknown = false,
        .next_tool = next_tool,
        .lifecycle_tools = lifecycle_tools,
        .next_arguments = .{
            .initial_session_ref = if (create_group_first) reference else null,
            .session_ref = if (!needs_new_session) reference else null,
            .include_control = if (!needs_new_session) @as(?bool, true) else null,
        },
    }, .{ .emit_null_optional_fields = false });
    errdefer allocator.free(body);
    var result = try ownedResult(allocator, invocation.context, invocation.operation_id, body, false, false);
    result.status = .rejected;
    return result;
}

test "occupied new session returns the current lifecycle step without creating anything" {
    const a = std.testing.allocator;
    const args = try std.json.parseFromSlice(std.json.Value, a, "{\"session_ref\":\"original\",\"command\":\"pwd\",\"request_key\":\"run\"}", .{});
    defer args.deinit();
    var invocation: host.Invocation = .{ .context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 }, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "occupied", .tool_id = "host.run_in_terminal", .arguments = args.value, .arguments_json = "{}", .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    for ([_]bool{ false, true }) |group| {
        if (group) invocation.context.binding = .{ .group = 7 };
        var result = try occupiedResult(a, invocation, .new_session, 0);
        defer result.deinit(a);
        const body = try std.json.parseFromSlice(std.json.Value, a, result.blocks[0].structured, .{});
        defer body.deinit();
        try std.testing.expect(!body.value.object.get("side_effect_started").?.bool);
        try std.testing.expectEqualStrings("cancelled_unsent", body.value.object.get("state").?.string);
        try std.testing.expectEqualStrings(if (group) "host__get_ucurrent_ucontext" else "host__create_ugroup", body.value.object.get("next_tool").?.string);
        const next = body.value.object.get("next_arguments").?.object;
        if (group) {
            try std.testing.expect(next.get("source_ref") == null);
            try std.testing.expectEqualStrings("host__open_usession", body.value.object.get("lifecycle_tools").?.string);
        } else try std.testing.expectEqualStrings("original", next.get("initial_session_ref").?.string);
    }
    invocation.context.binding = .{ .session = 1 };
    invocation.context.child_origin = .{ .agent = .generate(), .parent = .{ .agent = .generate(), .conversation = .generate(), .binding = 1, .environment = 1 }, .worker_generation = 1, .scope_revision = 1 };
    var child = try occupiedResult(a, invocation, .new_session, 0);
    defer child.deinit(a);
    const child_body = try std.json.parseFromSlice(std.json.Value, a, child.blocks[0].structured, .{});
    defer child_body.deinit();
    try std.testing.expectEqualStrings("host__get_ucurrent_ucontext", child_body.value.object.get("next_tool").?.string);
    try std.testing.expect(child_body.value.object.get("next_arguments").?.object.count() == 0);
    var rejected = try occupiedResult(a, invocation, .reject, 0);
    defer rejected.deinit(a);
    const reject_body = try std.json.parseFromSlice(std.json.Value, a, rejected.blocks[0].structured, .{});
    defer reject_body.deinit();
    try std.testing.expectEqualStrings("TerminalBusy", reject_body.value.object.get("error_code").?.string);
    try std.testing.expectEqualStrings("host__read_uterminal", reject_body.value.object.get("next_tool").?.string);
    try std.testing.expect(!reject_body.value.object.get("side_effect_started").?.bool);
    var timed_out = try occupiedResult(a, invocation, .wait, 30000);
    defer timed_out.deinit(a);
    const body = try std.json.parseFromSlice(std.json.Value, a, timed_out.blocks[0].structured, .{});
    defer body.deinit();
    try std.testing.expectEqualStrings("TerminalWaitTimedOut", body.value.object.get("error_code").?.string);
    try std.testing.expectEqual(@as(i64, 30000), body.value.object.get("waited_ms").?.integer);
}

/// Use only when this invocation is known to have sent no command bytes.
pub fn rejectedRun(allocator: std.mem.Allocator, invocation: host.Invocation, failure: anyerror) !host.Result {
    const session_ref = if (needsShellObservation(failure) or needsInputObservation(failure)) string(invocation.arguments, "session_ref") catch null else null;
    var tool_name: [64]u8 = undefined;
    const next_tool = if (session_ref != null) try @import("plugin_tools.zig").encodeName(&tool_name, "host.read_terminal") else null;
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .error_code = @errorName(failure),
        .message = if (session_ref != null and failure == error.ShellContextRequired) "命令未发送。先只读同一 session_ref 的终端画面和控制状态（include_control=true），确认当前仍是原命令要进入的内层 Shell 且已就绪。再将 control.shell_context.id 和 revision 分别作为 shell_id 和 shell_revision，使用新的 request_key 提交；若层级或目标已改变，重新确认，不要改发到父层或原样重试。" else if (session_ref != null and !needsInputObservation(failure)) "命令未发送。先读取同一终端的最新画面和控制状态，按当前执行方式恢复 Shell 就绪后再提交。" else @import("step_failure.zig").explanation(@errorName(failure)),
        .state = "cancelled_unsent",
        .side_effect_started = false,
        .local_released = true,
        .remote_effect_unknown = false,
        .next_tool = next_tool,
        .next_arguments = if (session_ref) |reference| .{ .session_ref = reference, .include_control = true } else null,
    }, .{ .emit_null_optional_fields = false });
    errdefer allocator.free(body);
    var result = try ownedResult(allocator, invocation.context, invocation.operation_id, body, false, false);
    result.status = .rejected;
    return result;
}
/// These callbacks keep disk IO behind a shared process journal owner. The
/// direct Journal adapter remains useful for isolated controller tests.
pub const JournalAccess = struct {
    context: *anyopaque,
    begin_fn: *const fn (*anyopaque, journal_mod.Request) anyerror!journal_mod.Handle,
    snapshot_fn: *const fn (*anyopaque, std.mem.Allocator, journal_mod.Handle) anyerror!journal_mod.Record,
    update_fn: *const fn (*anyopaque, journal_mod.Handle, u64, journal_mod.Update) anyerror!void,
    pub fn from(comptime T: type, value: *T) JournalAccess {
        const Adapter = struct {
            fn begin(raw: *anyopaque, request: journal_mod.Request) !journal_mod.Handle {
                return (@as(*T, @ptrCast(@alignCast(raw)))).begin(request);
            }
            fn snapshot(raw: *anyopaque, a: std.mem.Allocator, handle: journal_mod.Handle) !journal_mod.Record {
                return (@as(*T, @ptrCast(@alignCast(raw)))).snapshot(a, handle);
            }
            fn update(raw: *anyopaque, handle: journal_mod.Handle, revision: u64, change: journal_mod.Update) !void {
                return (@as(*T, @ptrCast(@alignCast(raw)))).update(handle, revision, change);
            }
        };
        return .{ .context = value, .begin_fn = Adapter.begin, .snapshot_fn = Adapter.snapshot, .update_fn = Adapter.update };
    }
    pub fn begin(self: JournalAccess, request: journal_mod.Request) !journal_mod.Handle {
        return self.begin_fn(self.context, request);
    }
    pub fn snapshot(self: JournalAccess, a: std.mem.Allocator, handle: journal_mod.Handle) !journal_mod.Record {
        return self.snapshot_fn(self.context, a, handle);
    }
    pub fn update(self: JournalAccess, handle: journal_mod.Handle, revision: u64, change: journal_mod.Update) !void {
        return self.update_fn(self.context, handle, revision, change);
    }
};
pub const TerminalAction = union(enum) { snapshot, snapshot_for: identity.ExecutionId, input: execution.InputRequest, request: execution.Request, renew: execution.Grant, revoke: struct { grant: execution.Grant, takeover: bool }, output: struct { id: identity.ExecutionId, allocator: std.mem.Allocator, cursor: u64, max_bytes: usize } };
pub const TerminalResult = union(enum) { done, input: execution.InputReceipt, snapshot: execution.Snapshot, output: execution.Output };
pub fn performTerminal(service: terminal.Service, action: TerminalAction) !TerminalResult {
    return switch (action) {
        .snapshot => .{ .snapshot = try service.executionSnapshot() },
        .snapshot_for => |id| .{ .snapshot = try service.executionSnapshotFor(id) },
        .input => |request| .{ .input = try service.executionInput(request) },
        .request => |request| blk: {
            try service.executionRequest(request);
            break :blk .done;
        },
        .renew => |grant| blk: {
            try service.executionRenew(grant);
            break :blk .done;
        },
        .revoke => |value| blk: {
            try service.executionRevoke(value.grant, value.takeover);
            break :blk .done;
        },
        .output => |value| .{ .output = try service.executionOutput(value.id, value.allocator, value.cursor, value.max_bytes) },
    };
}
pub const Target = struct {
    /// Backends with receipt read authorization reserve this identity at
    /// approval, before native mailbox admission (which may return WorkerBusy).
    execution_id: ?identity.ExecutionId = null,
    verification_service: ?@import("../host/session_host.zig").ServiceHandle = null,
    create_key: ?@import("../host/operation.zig").OperationKey = null,
    handle: identity.SessionHandle,
    service: terminal.Service,
    ownership_revision: u64,
};
pub const Backend = struct {
    retained_shell_snapshots: bool = false,
    context: *anyopaque,
    /// Must revalidate binding/scope/generation, effective execution mode,
    /// exact normalized hash, forbid rules and any necessary approval.
    authorize: *const fn (*anyopaque, host.Invocation, []const u8, []const u8, [32]u8) anyerror!Target,
    /// Revalidate the original task/grant, binding/membership/generation and
    /// permission/mode/capability revisions at every dispatch/renewal. Returning
    /// a terminal by ID alone is insufficient authority.
    resolve: *const fn (*anyopaque, host.Context, identity.SessionHandle) anyerror!terminal.Service,
    authorize_read: ?*const fn (*anyopaque, host.Context, host.Context, identity.SessionHandle, identity.ExecutionId) anyerror!void = null,
    request_secret: ?*const fn (*anyopaque, host.Invocation, identity.SessionHandle, identity.ExecutionId, execution.InputRequest) anyerror!execution.InputReceipt = null,
    authorize_input: ?*const fn (*anyopaque, host.Invocation, identity.SessionHandle, identity.ExecutionId, execution.InputRequest) anyerror!void = null,
    should_cancel: ?*const fn (*anyopaque) bool = null,
    terminal_call: ?*const fn (*anyopaque, terminal.Service, TerminalAction) anyerror!TerminalResult = null,
    handed_to_user: ?*const fn (*anyopaque, identity.SessionHandle) anyerror!void = null,
};
const Entry = struct {
    context: host.Context,
    verification: ?@import("readonly_verification.zig").Anchor = null,
    invocation_id: u64 = 0,
    id: identity.ExecutionId,
    target: identity.SessionHandle,
    journal: journal_mod.Handle,
    journal_revision: u64,
    journal_stage: journal_mod.Stage,
    snapshot: execution.Snapshot,
    next_renew_at: i64,
    retained_output: ?execution.Output = null,
    observation_detached: bool = false,
    submitted_command: ?[]const u8 = null,
    dispatch_pending: ?execution.Request = null,
    stop_intent: enum { none, stop, takeover } = .none,
    stop_requested: bool = false,
};
/// Wait owns only copied metadata, never an invocation's JSON arena or strings.
pub const WaitUntil = enum { revision, decision, terminal };
pub const Wait = struct { until: WaitUntil = .revision, context: host.Context, operation_id: u64, index: usize, after_revision: u64, deadline: i64, output_cursor: u64, max_bytes: usize, implicit_decision: bool = false };
pub fn implicitDecisionWait(invocation: host.Invocation) bool {
    if (!std.mem.eql(u8, invocation.tool_id, "host.wait_execution") or invocation.arguments != .object or invocation.arguments.object.contains("wait_ms")) return false;
    const until = invocation.arguments.object.get("until") orelse return false;
    return until == .string and std.mem.eql(u8, until.string, "decision");
}
pub const Response = union(enum) { result: host.Result, wait: Wait };
const InputOperation = struct {
    operation: journal_mod.Handle,
    entry_index: usize,
    journal_revision: u64,
    input_sequence: u64,
    receipt: ?execution.InputReceipt = null,
    failure: ?anyerror = null,
};
pub const Controller = struct {
    allocator: std.mem.Allocator,
    journal: JournalAccess,
    backend: Backend,
    entries: std.ArrayList(Entry) = .empty,
    inputs: std.ArrayList(InputOperation) = .empty,
    next_input_sequence: u64 = 1,
    finished_tasks: std.ArrayList(host.Context) = .empty,
    pub fn init(allocator: std.mem.Allocator, journal: *journal_mod.Journal, backend: Backend) Controller {
        return initWithJournal(allocator, JournalAccess.from(journal_mod.Journal, journal), backend);
    }
    pub fn initWithJournal(allocator: std.mem.Allocator, journal: JournalAccess, backend: Backend) Controller {
        return .{ .allocator = allocator, .journal = journal, .backend = backend };
    }
    fn terminalCall(self: *Controller, service: terminal.Service, action: TerminalAction) !TerminalResult {
        if (self.backend.terminal_call) |call| return call(self.backend.context, service, action);
        return performTerminal(service, action);
    }
    fn terminalSnapshot(self: *Controller, service: terminal.Service) !execution.Snapshot {
        const receipt = try self.terminalCall(service, .snapshot);
        return if (receipt == .snapshot) receipt.snapshot else error.InvalidControllerReceipt;
    }
    fn terminalOutput(self: *Controller, service: terminal.Service, id: identity.ExecutionId, cursor_value: u64, max_bytes: usize) !execution.Output {
        const receipt = try self.terminalCall(service, .{ .output = .{ .id = id, .allocator = self.allocator, .cursor = cursor_value, .max_bytes = max_bytes } });
        return if (receipt == .output) receipt.output else error.InvalidControllerReceipt;
    }
    fn terminalRevoke(self: *Controller, service: terminal.Service, grant: execution.Grant, takeover_value: bool) !void {
        _ = try self.terminalCall(service, .{ .revoke = .{ .grant = grant, .takeover = takeover_value } });
    }
    pub fn deinit(self: *Controller) void {
        for (self.entries.items) |*entry| {
            if (entry.submitted_command) |command| self.allocator.free(command);
            if (entry.retained_output) |*output| output.deinit(self.allocator);
            if (entry.dispatch_pending) |request| self.allocator.free(request.command) else {
                if (self.backend.resolve(self.backend.context, entry.context, entry.target)) |service| {
                    if (self.terminalSnapshot(service)) |current| {
                        if (current.grant) |grant| if (grant.execution_id.eql(entry.id)) self.terminalRevoke(service, grant, false) catch {};
                    } else |_| {}
                } else |_| {}
            }
        }
        self.entries.deinit(self.allocator);
        self.finished_tasks.deinit(self.allocator);
        self.inputs.deinit(self.allocator);
    }
    pub fn execute(self: *Controller, invocation: host.Invocation, now: i64) !Response {
        try invocation.context.validate();
        if (invocation.authority != .execution_control or !supports(invocation.tool_id) or invocation.arguments != .object) return error.InvalidArguments;
        if (std.mem.eql(u8, invocation.tool_id, "host.run_in_terminal")) {
            const wait_ms = try integer(invocation.arguments, "wait_ms", 0, 0, 30000);
            var initial_result = try self.run(invocation, now);
            errdefer initial_result.deinit(self.allocator);
            if (wait_ms == 0) return .{ .result = initial_result };
            const index = lookup: {
                const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, initial_result.blocks[0].structured, .{});
                defer parsed.deinit();
                const reference = parsed.value.object.get("execution_ref") orelse return .{ .result = initial_result };
                break :lookup try self.findRead(invocation.context, reference.string);
            };
            if (waitReady(self.entries.items[index].snapshot, .decision, 0)) return .{ .result = initial_result };
            initial_result.deinit(self.allocator);
            return .{ .wait = .{ .until = .decision, .context = invocation.context, .operation_id = invocation.operation_id, .index = index, .after_revision = self.entries.items[index].snapshot.revision, .deadline = now + @as(i64, @intCast(wait_ms)), .output_cursor = 0, .max_bytes = 8192 } };
        }
        const reference = try string(invocation.arguments, "execution_ref");
        const observing = std.mem.eql(u8, invocation.tool_id, "host.get_execution") or std.mem.eql(u8, invocation.tool_id, "host.wait_execution");
        const index = if (observing) try self.findRead(invocation.context, reference) else try self.find(invocation.context, reference);
        const implicit_decision = implicitDecisionWait(invocation);
        const is_stop = std.mem.eql(u8, invocation.tool_id, "host.stop_execution");
        if (!is_stop and !terminalState(self.entries.items[index].snapshot.state)) self.refresh(index, now) catch |err| {
            const expired = implicit_decision and (invocation.decision_wait_deadline_ms orelse std.math.maxInt(i64)) <= now;
            if (err != error.WorkerBusy or !expired) return err;
        };
        if (is_stop) {
            _ = try string(invocation.arguments, "request_key");
            const wait_ms = try integer(invocation.arguments, "wait_ms", 0, 0, 30000);
            const operation = try self.beginJournal(invocation);
            if (!operation.reused) {
                const record = try self.journal.snapshot(self.allocator, operation);
                defer {
                    var owned = record;
                    owned.deinit(self.allocator);
                }
                // Persist before the interrupt can reach the worker.
                try self.journal.update(operation, record.revision, .{ .stage = .dispatch_started, .execution = self.entries.items[index].id });
                self.requestStop(index, false, now);
                try self.journal.update(operation, record.revision + 1, .{ .stage = .succeeded, .execution = self.entries.items[index].id });
                try self.refresh(index, now);
            }
            if (wait_ms > 0) {
                const current = self.entries.items[index].snapshot;
                if (!waitReady(current, .decision, 0)) return .{ .wait = .{ .until = .decision, .context = invocation.context, .operation_id = invocation.operation_id, .index = index, .after_revision = current.revision, .deadline = now + @as(i64, @intCast(wait_ms)), .output_cursor = 0, .max_bytes = 8192 } };
            }
        } else if (std.mem.eql(u8, invocation.tool_id, "host.send_execution_input")) {
            _ = try string(invocation.arguments, "request_key");
            const text = invocation.arguments.object.get("text");
            const key = invocation.arguments.object.get("key");
            const secret = invocation.arguments.object.get("host_secret_request");
            if (@as(u8, @intFromBool(text != null)) + @as(u8, @intFromBool(key != null)) + @as(u8, @intFromBool(secret != null)) != 1) return error.InvalidArguments;
            if (text) |value| {
                if (value != .string) return error.InvalidArguments;
                try execution.validateInput(value.string);
            }
            if (key) |value| if (value != .string or !std.mem.eql(u8, value.string, "enter")) return error.InvalidArguments;
            if (secret) |value| {
                if (value != .bool or !value.bool) return error.InvalidArguments;
            }
            return .{ .result = try self.sendInput(invocation, index, if (secret != null) .{ .kind = .host_secret } else if (text) |value| .{ .kind = .text, .text = value.string } else .{ .kind = .enter }, now) };
        }
        const output_cursor = try cursor(invocation.arguments, "output_cursor");
        const max_bytes: usize = @intCast(try integer(invocation.arguments, "max_bytes", 8192, 1, 65536));
        if (std.mem.eql(u8, invocation.tool_id, "host.wait_execution")) {
            const after = try integer(invocation.arguments, "after_revision", self.entries.items[index].snapshot.revision, 0, std.math.maxInt(u64));
            const wait_ms = try integer(invocation.arguments, "wait_ms", 1000, 0, 30000);
            const until_value = invocation.arguments.object.get("until");
            const until: WaitUntil = if (until_value) |value| if (value == .string) std.meta.stringToEnum(WaitUntil, value.string) orelse return error.InvalidArguments else return error.InvalidArguments else .revision;
            if (!waitReady(self.entries.items[index].snapshot, until, after)) {
                const deadline = if (implicit_decision)
                    invocation.decision_wait_deadline_ms orelse now + default_decision_wait_ms
                else
                    now + @as(i64, @intCast(wait_ms));
                if (deadline > now) return .{ .wait = .{ .until = until, .context = invocation.context, .operation_id = invocation.operation_id, .index = index, .after_revision = after, .deadline = deadline, .output_cursor = output_cursor, .max_bytes = max_bytes, .implicit_decision = implicit_decision } };
                if (implicit_decision) return .{ .result = try self.result(invocation.context, invocation.operation_id, index, output_cursor, max_bytes, true, null) };
            }
        }
        return .{ .result = try self.result(invocation.context, invocation.operation_id, index, output_cursor, max_bytes, false, null) };
    }
    pub fn pollWait(self: *Controller, wait: Wait, now: i64) !?host.Result {
        if (wait.index >= self.entries.items.len) return error.ExecutionNotFound;
        try self.authorizeRead(wait.context, wait.index);
        if (!terminalState(self.entries.items[wait.index].snapshot.state)) self.refresh(wait.index, now) catch |err| {
            if (!wait.implicit_decision or err != error.WorkerBusy or now < wait.deadline) return err;
        };
        const changed = waitReady(self.entries.items[wait.index].snapshot, wait.until, wait.after_revision);
        if (!changed and now < wait.deadline) return null;
        return try self.result(wait.context, wait.operation_id, wait.index, wait.output_cursor, wait.max_bytes, !changed, null);
    }
    /// A run already admitted before its optional wait was interrupted keeps
    /// its real reference/last receipt. Do not relabel it as an unsent request.
    pub fn interruptedWait(self: *Controller, wait: Wait, reason: []const u8) !host.Result {
        if (wait.index >= self.entries.items.len) return error.ExecutionNotFound;
        return self.result(wait.context, wait.operation_id, wait.index, wait.output_cursor, wait.max_bytes, std.mem.eql(u8, reason, "Timeout"), reason);
    }
    pub fn interruptedReadWait(self: *Controller, wait: Wait, reason: []const u8) !host.Result {
        if (wait.index >= self.entries.items.len) return error.ExecutionNotFound;
        try self.authorizeRead(wait.context, wait.index);
        return self.interruptedWait(wait, reason);
    }
    pub fn interruptedRunWait(self: *Controller, wait: Wait, reason: []const u8) !host.Result {
        if (wait.index >= self.entries.items.len) return error.ExecutionNotFound;
        const entry = &self.entries.items[wait.index];
        if (entry.dispatch_pending != null) {
            // A mailbox that has not accepted the command must not dispatch an
            // older plan after the model has received the new input.
            entry.stop_intent = .stop;
            try self.cancelPending(wait.index, "CancelledBeforeDispatch");
        }
        return self.interruptedWait(wait, reason);
    }
    /// Close admission immediately. The driver retries durable cancellation
    /// and observes already submitted commands under their original identity.
    pub fn finishTask(self: *Controller, context: host.Context) !void {
        for (self.finished_tasks.items) |prior| if (sameAuthority(prior, context)) return;
        try self.finished_tasks.append(self.allocator, context);
    }
    pub fn taskFinishing(self: *const Controller, context: host.Context) bool {
        for (self.finished_tasks.items) |prior| if (sameAuthority(prior, context)) return true;
        return false;
    }
    fn requestStop(self: *Controller, index: usize, takeover_value: bool, now: i64) void {
        const entry = &self.entries.items[index];
        if (!takeover_value) entry.stop_requested = true;
        if (takeover_value or entry.stop_intent == .none) entry.stop_intent = if (takeover_value) .takeover else .stop;
        self.refresh(index, now) catch {};
    }
    pub fn stopTarget(self: *Controller, context: host.Context, target: identity.SessionHandle) void {
        const now: i64 = @intCast(@divTrunc(@import("../platform/realtime.zig").monotonicNs(), std.time.ns_per_ms));
        for (self.entries.items, 0..) |entry, index| if (sameAuthority(entry.context, context) and entry.target.eql(target)) self.requestStop(index, false, now);
    }
    pub fn stopTask(self: *Controller, context: host.Context) void {
        self.finishTask(context) catch {};
        const now: i64 = @intCast(@divTrunc(@import("../platform/realtime.zig").monotonicNs(), std.time.ns_per_ms));
        for (self.entries.items, 0..) |entry, index| if (sameAuthority(entry.context, context)) self.requestStop(index, false, now);
    }
    pub fn tick(self: *Controller, now: i64) void {
        for (0..self.entries.items.len) |index| self.refresh(index, now) catch {};
    }
    pub fn takeover(self: *Controller, context: host.Context, reference: []const u8, now: i64) !execution.Snapshot {
        const index = try self.find(context, reference);
        const entry = &self.entries.items[index];
        // An old card cannot hand off a later execution in the same terminal.
        // Only this execution's current lease grants an input-transfer action.
        if (entry.dispatch_pending != null) return error.ExecutionNotControllable;
        const service = try self.backend.resolve(self.backend.context, entry.context, entry.target);
        const current = try self.terminalSnapshot(service);
        const observed = current.execution_id orelse return error.ExecutionNotControllable;
        if (!observed.eql(entry.id)) return error.StaleGeneration;
        if (current.input_handed_off and current.grant == null) return current;
        const grant = current.grant orelse return error.ExecutionNotControllable;
        if (!grant.execution_id.eql(entry.id) or !grant.task_id.eql(context.task_id) or !current.owner.eql(entry.target)) return error.StaleGeneration;
        // Ownership changes at acceptance, before waiting for native drain.
        if (self.backend.handed_to_user) |handoff| try handoff(self.backend.context, entry.target);
        self.requestStop(index, true, now);
        return entry.snapshot;
    }
    pub fn stopExecution(self: *Controller, context: host.Context, reference: []const u8, now: i64) !execution.Snapshot {
        const index = try self.find(context, reference);
        const entry = &self.entries.items[index];
        if (entry.dispatch_pending != null) {
            self.requestStop(index, false, now);
            return entry.snapshot;
        }
        const service = try self.backend.resolve(self.backend.context, entry.context, entry.target);
        const current = try self.terminalSnapshot(service);
        const observed = current.execution_id orelse return error.ExecutionNotControllable;
        if (!observed.eql(entry.id)) return error.StaleGeneration;
        const grant = current.grant orelse return error.ExecutionNotControllable;
        if (current.input_handed_off or !grant.execution_id.eql(entry.id) or !grant.task_id.eql(context.task_id) or !current.owner.eql(entry.target)) return error.ExecutionNotControllable;
        self.requestStop(index, false, now);
        return entry.snapshot;
    }
    pub fn takeoverTask(self: *Controller, context: host.Context, now: i64) !void {
        // Compatibility entry point for a single live target only. A human
        // taking one terminal never finishes the model or other terminals.
        var target: ?identity.ExecutionId = null;
        for (self.entries.items) |entry| {
            if (!sameAuthority(entry.context, context)) continue;
            if (entry.snapshot.grant == null or entry.snapshot.input_handed_off) continue;
            if (target != null) return error.TargetSelectionRequired;
            target = entry.id;
        }
        var reference: [35]u8 = undefined;
        const id = target orelse return error.ExecutionNotControllable;
        _ = try self.takeover(context, try std.fmt.bufPrint(&reference, "x1:{s}", .{std.fmt.bytesToHex(id.bytes, .lower)}), now);
    }
    fn run(self: *Controller, invocation: host.Invocation, now: i64) !host.Result {
        if (self.backend.should_cancel) |check| if (check(self.backend.context)) return error.CancelledBeforeDispatch;
        const ref = try string(invocation.arguments, "session_ref");
        const command = try execution.normalizeCommand(self.allocator, try string(invocation.arguments, "command"));
        defer self.allocator.free(command);
        const hash = execution.digest(command);
        var normalized_invocation = invocation;
        var args_copy: std.json.ObjectMap = .empty;
        defer args_copy.deinit(self.allocator);
        var iterator = invocation.arguments.object.iterator();
        while (iterator.next()) |item| try args_copy.put(self.allocator, item.key_ptr.*, if (std.mem.eql(u8, item.key_ptr.*, "command")) .{ .string = command } else item.value_ptr.*);
        normalized_invocation.canonical_arguments_hash = try @import("canonical_arguments.zig").digest(self.allocator, .{ .object = args_copy });
        const operation = try self.beginJournal(normalized_invocation);
        var record = try self.journal.snapshot(self.allocator, operation);
        defer record.deinit(self.allocator);
        if (operation.reused) {
            for (self.entries.items, 0..) |entry, index| if (entry.journal.operation_ref.eql(operation.operation_ref)) return self.result(invocation.context, invocation.operation_id, index, 0, 8192, false, null);
            // An in-process preflight may yield WorkerBusy before a dispatch
            // permit exists. Crash recovery converts that stage to cancelled.
            // A dispatch/terminal receipt is never reattached or replayed.
            if (record.stage != .prepared) return self.recoveredResult(invocation, record);
        }
        if (self.taskFinishing(invocation.context)) {
            try self.journal.update(operation, record.revision, .{ .stage = .cancelled_unsent });
            return error.TaskFinishing;
        }
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const target = self.backend.authorize(self.backend.context, invocation, ref, command, hash) catch |err| {
            if (err == error.WorkerBusy) return err;
            if (err == error.ApprovalRequired or err == error.ToolApprovalChanged) return error.ReconfirmTerminalCommand;
            try self.journal.update(operation, record.revision, .{ .stage = if (err == error.CancelledBeforeDispatch) .cancelled_unsent else .rejected });
            if (err == error.CancelledBeforeDispatch) return err;
            return rejectedRun(self.allocator, invocation, err);
        };
        self.tick(now);
        const snapshot = try self.terminalSnapshot(target.service);
        if (invocation.resuming_parent_shell) {
            checkResumedParent(invocation, target.handle, snapshot) catch |err| {
                try self.journal.update(operation, record.revision, .{ .stage = .rejected });
                return rejectedRun(self.allocator, invocation, err);
            };
        }
        if (!snapshot.interactive_execution) {
            try self.journal.update(operation, record.revision, .{ .stage = .rejected });
            return rejectedRun(self.allocator, invocation, error.IntegrationUnavailable);
        }
        if (self.backend.should_cancel) |check| if (check(self.backend.context)) {
            try self.journal.update(operation, record.revision, .{ .stage = .cancelled_unsent });
            return error.CancelledBeforeDispatch;
        };
        const id = target.execution_id orelse identity.ExecutionId.generate();
        const index_command = try self.allocator.dupe(u8, command);
        const frozen_command = self.allocator.dupe(u8, command) catch |err| {
            self.allocator.free(index_command);
            return err;
        };
        const verification: ?@import("readonly_verification.zig").Anchor = if (target.verification_service) |service| .{ .owner = target.handle, .service = service, .create_key = target.create_key, .execution_id = id, .context = invocation.context, .turn_id = invocation.turn_id, .call_hash = @import("readonly_verification.zig").digest(invocation.call_id), .arguments_hash = invocation.arguments_hash } else null;
        self.journal.update(operation, record.revision, .{ .stage = .dispatch_started, .execution = id, .verification = verification }) catch |err| {
            self.allocator.free(frozen_command);
            self.allocator.free(index_command);
            return err;
        };
        self.entries.appendAssumeCapacity(.{ .verification = verification, .context = invocation.context, .invocation_id = invocation.operation_id, .id = id, .target = target.handle, .journal = operation, .journal_revision = record.revision + 1, .journal_stage = .dispatch_started, .snapshot = .{ .owner = target.handle, .state = .preparing, .completion_source = snapshot.completion_source, .interactive_execution = true, .input_ready = true, .local_released = true, .output_scope = .session_interval }, .next_renew_at = now + execution.renew_ms, .submitted_command = index_command, .dispatch_pending = .{ .execution_id = id, .task_id = invocation.context.task_id, .expected_input_epoch = snapshot.input_epoch, .expected_shell_id = snapshot.shell.id, .expected_shell_revision = snapshot.shell.revision, .ownership_revision = target.ownership_revision, .command = frozen_command, .command_hash = hash } });
        // Retry only a mailbox's explicit WorkerBusy/zero-admission response.
        // Any accepted, partial or unknown dispatch permanently clears pending.
        self.dispatchPending(self.entries.items.len - 1) catch {};
        return self.result(invocation.context, invocation.operation_id, self.entries.items.len - 1, 0, 8192, false, null);
    }
    fn inputResult(self: *Controller, invocation: host.Invocation, input: InputOperation) !host.Result {
        if (input.failure) |failure| return failure;
        const entry = self.entries.items[input.entry_index];
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .execution_ref = try string(invocation.arguments, "execution_ref"), .input_receipt = input.receipt, .host_secret_status = if (input.receipt != null and input.receipt.?.kind == .host_secret) @as(?[]const u8, switch (input.receipt.?.stage) {
            .awaiting_host_secret => "awaiting_host_secret",
            .queued => "queued",
            .written => "outcome_unknown",
            .consumed => "secret_submitted",
            .cancelled_unsent => "cancelled",
            .outcome_unknown => "outcome_unknown",
        }) else null, .source_revision = entry.snapshot.revision, .replayed = false }, .{});
        errdefer self.allocator.free(body);
        return ownedResult(self.allocator, invocation.context, invocation.operation_id, body, input.receipt != null and input.receipt.?.stage != .cancelled_unsent and input.receipt.?.stage != .awaiting_host_secret, input.receipt != null and input.receipt.?.stage == .outcome_unknown);
    }
    fn sendInput(self: *Controller, invocation: host.Invocation, index: usize, payload: struct { kind: execution.InputKind, text: []const u8 = "" }, now: i64) !host.Result {
        const operation = try self.beginJournal(invocation);
        var record = try self.journal.snapshot(self.allocator, operation);
        defer record.deinit(self.allocator);
        var retry_input: ?usize = null;
        if (operation.reused) {
            for (self.inputs.items, 0..) |prior, input_index| if (prior.operation.operation_ref.eql(operation.operation_ref)) {
                // WorkerBusy is explicitly zero admission. Retry the same
                // sequence only, with all authority and wait checks repeated.
                if (prior.receipt == null and prior.failure != null and prior.failure.? == error.WorkerBusy) {
                    retry_input = input_index;
                    break;
                }
                return self.inputResult(invocation, prior);
            };
            if (retry_input == null and record.stage != .prepared) return self.recoveredResult(invocation, record);
        }
        const entry = self.entries.items[index];
        if (self.taskFinishing(invocation.context) or entry.stop_intent != .none) return error.CancelledBeforeDispatch;
        if (entry.snapshot.state != .running or entry.snapshot.input_handed_off or entry.snapshot.remote_effect_unknown) return error.InputNotExpected;
        const wait = entry.snapshot.input_wait orelse return if (payload.kind == .host_secret) error.HostSecretUnavailable else error.UnsupportedInteraction;
        if (payload.kind == .host_secret and wait.kind != .host_secret) return error.HostSecretUnavailable;
        if (payload.kind != .host_secret and wait.kind == .host_secret) return error.SecretMustUseHost;
        const grant = entry.snapshot.grant orelse return error.StaleFence;
        if (!grant.execution_id.eql(entry.id) or !grant.task_id.eql(invocation.context.task_id) or !entry.snapshot.owner.eql(entry.target)) return error.StaleFence;
        if (payload.kind == .text and payload.text.len > wait.max_bytes) return error.InputLimit;
        const authorize = self.backend.authorize_input orelse return error.PermissionDenied;
        if (retry_input == null) {
            try self.inputs.ensureUnusedCapacity(self.allocator, 1);
        }
        const sequence = if (retry_input) |input_index| self.inputs.items[input_index].input_sequence else try identity.advance(self.next_input_sequence);
        const request: execution.InputRequest = .{ .grant = grant, .wait_sequence = wait.sequence, .input_sequence = sequence, .kind = payload.kind, .text = payload.text };
        authorize(self.backend.context, invocation, entry.target, entry.id, request) catch |err| {
            if (err == error.ApprovalRequired) return error.ReconfirmExecutionInput;
            return err;
        };
        const service = try self.backend.resolve(self.backend.context, entry.context, entry.target);
        const current = try self.terminalSnapshot(service);
        if (!current.owner.eql(entry.target) or current.execution_id == null or !current.execution_id.?.eql(entry.id) or current.grant == null or !std.meta.eql(current.grant.?, grant) or current.input_wait == null or !std.meta.eql(current.input_wait.?, wait)) return error.InputConflict;
        if (self.backend.should_cancel) |check| if (check(self.backend.context)) return error.CancelledBeforeDispatch;
        // Persist the no-replay fence before any input byte can be queued.
        try self.journal.update(operation, record.revision, .{ .stage = .dispatch_started, .execution = entry.id });
        self.next_input_sequence = sequence;
        if (retry_input) |input_index| self.inputs.items[input_index].journal_revision = record.revision + 1 else self.inputs.appendAssumeCapacity(.{ .operation = operation, .entry_index = index, .journal_revision = record.revision + 1, .input_sequence = sequence });
        const input_index = retry_input orelse self.inputs.items.len - 1;
        const response = (if (payload.kind == .host_secret) blk: {
            const callback = self.backend.request_secret orelse break :blk error.HostSecretUnavailable;
            const receipt = callback(self.backend.context, invocation, entry.target, entry.id, request) catch |err| break :blk err;
            break :blk @as(TerminalResult, .{ .input = receipt });
        } else self.terminalCall(service, .{ .input = request })) catch |err| {
            self.inputs.items[input_index].failure = err;
            if (err == error.WorkerBusy) return err;
            const unsent = err == error.CancelledBeforeDispatch;
            try self.journal.update(operation, record.revision + 1, .{ .stage = if (unsent) .failed else .outcome_unknown, .execution = entry.id, .remote_effect_unknown = !unsent });
            return err;
        };
        if (response != .input or response.input.input_sequence != sequence or response.input.wait_sequence != wait.sequence or response.input.kind != payload.kind or (response.input.kind == .host_secret and response.input.stage == .written)) {
            self.inputs.items[input_index].failure = error.InvalidControllerReceipt;
            try self.journal.update(operation, record.revision + 1, .{ .stage = .outcome_unknown, .execution = entry.id, .remote_effect_unknown = true });
            return error.InvalidControllerReceipt;
        }
        self.inputs.items[input_index].failure = null;
        self.inputs.items[input_index].receipt = response.input;
        var input_snapshot = current;
        input_snapshot.input_receipt = response.input;
        try self.journal.update(operation, record.revision + 1, .{ .stage = inputStage(response.input), .execution = entry.id, .execution_receipt = execution.PublicReceipt.fromSnapshot(input_snapshot) });
        self.inputs.items[input_index].journal_revision += 1;
        _ = now;
        return self.inputResult(invocation, self.inputs.items[input_index]);
    }
    fn beginJournal(self: *Controller, invocation: host.Invocation) !journal_mod.Handle {
        return self.journal.begin(.{ .context = invocation.context, .tool_id = invocation.tool_id, .request_key = try string(invocation.arguments, "request_key"), .canonical_hash = invocation.canonical_arguments_hash, .turn_id = invocation.turn_id, .call_id = invocation.call_id });
    }
    fn cancelPending(self: *Controller, index: usize, reason: []const u8) !void {
        const entry = &self.entries.items[index];
        const request = entry.dispatch_pending orelse return;
        try self.journal.update(entry.journal, entry.journal_revision, .{ .stage = .failed, .execution = entry.id });
        entry.journal_revision += 1;
        entry.journal_stage = .failed;
        self.allocator.free(request.command);
        entry.dispatch_pending = null;
        entry.stop_intent = .none;
        entry.snapshot.state = .cancelled_unsent;
        entry.snapshot.failure = reason;
        entry.snapshot.recording_settled = true;
        entry.snapshot.local_released = true;
        entry.snapshot.input_ready = true;
        entry.snapshot.revision +|= 1;
    }
    fn dispatchPending(self: *Controller, index: usize) !void {
        const entry = &self.entries.items[index];
        const request = entry.dispatch_pending orelse return;
        if (self.backend.should_cancel) |check| if (check(self.backend.context)) {
            try self.cancelPending(index, "CancelledBeforeDispatch");
            return;
        };
        const service = self.backend.resolve(self.backend.context, entry.context, entry.target) catch |err| {
            if (err == error.WorkerBusy) return;
            try self.cancelPending(index, @errorName(err));
            return;
        };
        _ = self.terminalCall(service, .{ .request = request }) catch |err| {
            if (err == error.WorkerBusy) return;
            try self.cancelPending(index, @errorName(err));
            return;
        };
        self.allocator.free(request.command);
        entry.dispatch_pending = null;
    }
    fn refresh(self: *Controller, index: usize, now: i64) !void {
        const entry = &self.entries.items[index];
        if (entry.dispatch_pending != null) {
            if (self.taskFinishing(entry.context)) {
                try self.cancelPending(index, "TaskFinishing");
                return;
            }
            if (entry.stop_intent != .none) {
                try self.cancelPending(index, "CancelledBeforeDispatch");
                return;
            }
            try self.dispatchPending(index);
            if (entry.dispatch_pending != null) return;
        }
        // A later execution in the same shell must not overwrite an old card.
        if (terminalState(entry.snapshot.state) and entry.snapshot.recording_settled and entry.snapshot.local_released and entry.snapshot.grant == null) {
            entry.stop_intent = .none;
            return;
        }
        const service = self.backend.resolve(self.backend.context, entry.context, entry.target) catch |err| {
            if (err == error.WorkerBusy) return err;
            const reconnected = err == error.ExecutionSourceReconnected;
            try self.detachObservation(entry, if (reconnected) "SessionReconnected" else "TargetUnavailable", reconnected);
            return;
        };
        const observed_receipt = self.terminalCall(service, if (self.backend.retained_shell_snapshots) .{ .snapshot_for = entry.id } else .snapshot) catch |err| {
            if (err != error.ExecutionNotFound and err != error.StaleGeneration and err != error.StaleBinding and err != error.SessionClosed) return err;
            try self.detachObservation(entry, if (err == error.SessionClosed) "SessionClosed" else "TargetUnavailable", false);
            return;
        };
        if (observed_receipt != .snapshot) return error.InvalidControllerReceipt;
        var current = observed_receipt.snapshot;
        if (!current.owner.eql(entry.target) or (current.execution_id == null and entry.snapshot.submit_sent)) {
            const reconnected = current.owner.session_id == entry.target.session_id and current.owner.generation > entry.target.generation;
            try self.detachObservation(entry, if (reconnected) "SessionReconnected" else "TargetUnavailable", reconnected);
            return;
        }
        if (current.execution_id == null) return;
        if (!current.execution_id.?.eql(entry.id)) {
            // A missed finish cannot be supplied by a later command. The
            // worker's next begin proves the old local grant/record settled,
            // but supplies no completion or output range for this old card.
            try self.detachObservation(entry, "ExecutionSuperseded", true);
            return;
        }
        if (current.grant) |grant| if (!grant.execution_id.eql(entry.id)) return error.StaleGeneration;
        if (entry.stop_intent != .none) {
            if (current.grant) |grant| {
                try self.terminalRevoke(service, grant, entry.stop_intent == .takeover);
                current = try self.terminalSnapshot(service);
            }
            if (current.grant == null and current.local_released and current.input_ready) entry.stop_intent = .none;
        }
        const previous = entry.snapshot;
        // Keep a bounded tail before the transport or a later command removes
        // this execution's capture. This does not touch the recording writer.
        if (current.output_received != (if (entry.retained_output) |output| output.next_cursor else 0) or
            (entry.retained_output == null and terminalState(current.state)))
        {
            if (self.terminalOutput(service, entry.id, current.output_received -| 65536, 65536)) |output| {
                if (entry.retained_output) |*previous_output| previous_output.deinit(self.allocator);
                entry.retained_output = output;
            } else |_| {}
        }
        if (current.grant) |grant| if (entry.stop_intent == .none and !self.taskFinishing(entry.context) and now >= entry.next_renew_at) {
            _ = try self.terminalCall(service, .{ .renew = grant });
            entry.next_renew_at = now + execution.renew_ms;
        };
        const next: journal_mod.Stage = switch (current.state) {
            // Input handoff leaves the same foreground and its observation
            // alive. It is neither an unknown effect nor a final outcome.
            .running, .handed_off, .awaiting_submit, .process_finished, .output_draining, .recording_sealing => .running,
            // The journal stage describes the real foreground outcome. A
            // saved interval remains distinct from an exact sealed receipt.
            .sealed, .interval_recorded => if (current.process != null and current.process.?.exit_code != null and current.process.?.exit_code.? == 0) .succeeded else .failed,
            .cancelled_unsent => .failed,
            .outcome_unknown, .recording_degraded => .outcome_unknown,
            else => entry.journal_stage,
        };
        if (next != entry.journal_stage or !sameReceipt(execution.PublicReceipt.fromSnapshot(previous), execution.PublicReceipt.fromSnapshot(current))) {
            try self.journal.update(entry.journal, entry.journal_revision, .{ .stage = next, .execution = entry.id, .execution_receipt = execution.PublicReceipt.fromSnapshot(current), .local_released = current.local_released, .remote_effect_unknown = current.remote_effect_unknown });
            entry.journal_revision += 1;
            entry.journal_stage = next;
        }
        // Driver evidence may release the retained Service only after these
        // exact process/record/input facts are durable. Keep the prior snapshot
        // on publication failure so the next refresh retries the transaction.
        if (current.input_receipt) |receipt| for (self.inputs.items) |*input| {
            if (input.entry_index == index and input.receipt != null and input.receipt.?.input_sequence == receipt.input_sequence and input.receipt.?.wait_sequence == receipt.wait_sequence and !std.meta.eql(input.receipt.?, receipt)) {
                try self.journal.update(input.operation, input.journal_revision, .{ .stage = inputStage(receipt), .execution = entry.id, .execution_receipt = execution.PublicReceipt.fromSnapshot(current), .remote_effect_unknown = receipt.stage == .outcome_unknown });
                input.journal_revision += 1;
                input.receipt = receipt;
            }
        };
        entry.snapshot = current;
        entry.observation_detached = false;
    }
    fn detachObservation(self: *Controller, entry: *Entry, reason: []const u8, released: bool) !void {
        if (entry.observation_detached and entry.snapshot.failure != null and std.mem.eql(u8, entry.snapshot.failure.?, reason) and (!released or entry.snapshot.local_released)) return;
        var snapshot = entry.snapshot;
        snapshot.state = .outcome_unknown;
        snapshot.remote_effect_unknown = true;
        snapshot.failure = reason;
        snapshot.revision +|= 1;
        if (released) {
            snapshot.grant = null;
            snapshot.input_ready = true;
            snapshot.local_released = true;
            snapshot.recording_settled = true;
            snapshot.recording_failed = true;
        }
        try self.journal.update(entry.journal, entry.journal_revision, .{ .stage = .outcome_unknown, .execution = entry.id, .execution_receipt = execution.PublicReceipt.fromSnapshot(snapshot), .local_released = snapshot.local_released, .remote_effect_unknown = true });
        entry.journal_revision += 1;
        entry.journal_stage = .outcome_unknown;
        entry.snapshot = snapshot;
        entry.observation_detached = true;
        if (released) entry.stop_intent = .none;
    }
    fn find(self: *Controller, context: host.Context, reference: []const u8) !usize {
        if (!std.mem.startsWith(u8, reference, "x1:")) return error.ExecutionNotFound;
        const id = identity.ExecutionId.parse(reference[3..]) catch return error.ExecutionNotFound;
        for (self.entries.items, 0..) |entry, index| if (entry.id.eql(id) and sameAuthority(entry.context, context)) return index;
        return error.ExecutionNotFound;
    }
    fn authorizeRead(self: *Controller, context: host.Context, index: usize) !void {
        const entry = self.entries.items[index];
        if (self.backend.authorize_read) |authorize_read| return authorize_read(self.backend.context, context, entry.context, entry.target, entry.id);
        if (!sameAuthority(entry.context, context)) return error.ExecutionNotFound;
    }
    fn findRead(self: *Controller, context: host.Context, reference: []const u8) !usize {
        if (!std.mem.startsWith(u8, reference, "x1:")) return if (self.backend.authorize_read != null) error.TargetNotAuthorized else error.ExecutionNotFound;
        const id = identity.ExecutionId.parse(reference[3..]) catch return if (self.backend.authorize_read != null) error.TargetNotAuthorized else error.ExecutionNotFound;
        for (self.entries.items, 0..) |entry, index| if (entry.id.eql(id)) {
            try self.authorizeRead(context, index);
            return index;
        };
        return if (self.backend.authorize_read != null) error.TargetNotAuthorized else error.ExecutionNotFound;
    }
    fn result(self: *Controller, context: host.Context, operation_id: u64, index: usize, output_cursor: u64, max_bytes: usize, timed_out: bool, interruption: ?[]const u8) !host.Result {
        const entry = self.entries.items[index];
        const ref = try std.fmt.allocPrint(self.allocator, "x1:{s}", .{std.fmt.bytesToHex(entry.id.bytes, .lower)});
        defer self.allocator.free(ref);
        var output: ?execution.Output = null;
        defer if (output) |*value| value.deinit(self.allocator);
        var output_error: ?[]const u8 = null;
        const output_retained = entry.observation_detached or (entry.snapshot.failure != null and std.mem.eql(u8, entry.snapshot.failure.?, "SessionClosed") and entry.snapshot.remote_effect_unknown);
        if (!entry.observation_detached and (!terminalState(entry.snapshot.state) or entry.retained_output == null)) {
            if (self.backend.resolve(self.backend.context, entry.context, entry.target)) |service| {
                output = self.terminalOutput(service, entry.id, output_cursor, max_bytes) catch |err| unavailable: {
                    output_error = @errorName(err);
                    break :unavailable null;
                };
            } else |err| output_error = @errorName(err);
        }
        if (output == null) if (entry.retained_output) |cached| {
            if (output_cursor > cached.next_cursor) {
                if (!output_retained) return error.InvalidCursor;
                output = .{ .bytes = try self.allocator.alloc(u8, 0), .start_cursor = output_cursor, .next_cursor = output_cursor, .gap = true, .truncated = false };
            } else {
                const start = @max(output_cursor, cached.start_cursor);
                const offset: usize = @intCast(start - cached.start_cursor);
                const count = @min(max_bytes, cached.bytes.len - offset);
                output = .{ .bytes = try self.allocator.dupe(u8, cached.bytes[offset..][0..count]), .start_cursor = start, .next_cursor = start + count, .gap = output_cursor < cached.start_cursor, .truncated = offset + count < cached.bytes.len or cached.truncated };
            }
        };
        const queries = @import("host_terminal_queries.zig");
        const command_ref = if (entry.snapshot.submit_sent) try queries.executionCommandRef(self.allocator, context.conversation_id, entry.target, entry.id) else null;
        defer if (command_ref) |reference| self.allocator.free(reference);
        const recording_query_ref = if (entry.snapshot.recording_id) |id| if (entry.snapshot.recording_generation > 0) try queries.recordingRef(self.allocator, context, id, entry.snapshot.recording_generation) else null else null;
        defer if (recording_query_ref) |reference| self.allocator.free(reference);
        var keep: usize = if (output) |value| value.bytes.len else 0;
        while (true) {
            // Preserve raw byte cursors; repair invalid UTF-8 only in the view.
            if (output) |value| if (std.unicode.utf8ValidateSlice(value.bytes)) {
                while (keep > 0 and !std.unicode.utf8ValidateSlice(value.bytes[0..keep])) keep -= 1;
            };
            const safe = if (output) |value| try sanitized(self.allocator, value.bytes[0..keep]) else try self.allocator.dupe(u8, "");
            defer self.allocator.free(safe);
            const next_cursor = try std.fmt.allocPrint(self.allocator, "{d}", .{if (output) |value| value.start_cursor + keep else output_cursor});
            defer self.allocator.free(next_cursor);
            const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .execution_ref = ref, .execution_task_id = entry.context.task_id, .command_ref = command_ref, .recording_query_ref = recording_query_ref, .path = "interactive", .observed_at = @import("../platform/realtime.zig").milliseconds(undefined), .state = entry.snapshot.state, .source_revision = entry.snapshot.revision, .snapshot = entry.snapshot, .stop_requested = entry.stop_requested or entry.stop_intent == .stop or entry.snapshot.stop_requested, .effect_state = execution.effectStateOf(entry.snapshot, entry.stop_requested or entry.stop_intent == .stop or entry.snapshot.stop_requested), .output_available = output != null, .output_error = output_error, .output_retained = output_retained, .recording_ref = if (entry.snapshot.recording_id) |*value| @as([]const u8, value) else null, .output = safe, .output_cursor = if (output) |value| value.start_cursor else output_cursor, .next_cursor = next_cursor, .gap = if (output) |value| value.gap else false, .truncated = if (output) |value| value.truncated or keep < value.bytes.len else false, .requested_max_bytes = max_bytes, .returned_bytes = keep, .response_limited = if (output) |value| keep < value.bytes.len else false, .timed_out = timed_out, .wait_interrupted = interruption }, .{});
            if (body.len <= 65536) {
                var response = try ownedResult(self.allocator, context, operation_id, body, entry.snapshot.submit_sent or entry.snapshot.submit_native_bytes != 0, entry.snapshot.remote_effect_unknown or entry.snapshot.state == .outcome_unknown);
                response.verification = entry.verification;
                if (response.receipt.remote_effect_unknown and entry.snapshot.local_released and entry.snapshot.grant == null) {
                    response.uncertain_terminal = entry.target;
                    const snapshot = entry.snapshot;
                    if (snapshot.submit_sent and snapshot.state == .outcome_unknown and snapshot.completion_source == .shell_reported and
                        std.mem.eql(u8, snapshot.failure orelse "", "ShellContextExitedWithoutCompletion"))
                    {
                        if (snapshot.shell.parent_id) |parent| response.parent_shell = .{
                            .id = parent,
                            .child_revision = snapshot.shell.revision,
                            .command_hash = snapshot.command_hash,
                        };
                    }
                }
                return response;
            }
            self.allocator.free(body);
            if (keep == 0) return error.ResultLimit;
            keep /= 2;
        }
    }

    fn recoveredResult(self: *Controller, invocation: host.Invocation, record: journal_mod.Record) !host.Result {
        const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .operation_ref = record.operation_ref, .execution_id = record.execution, .state = record.stage, .execution_receipt = record.execution_receipt, .local_released = record.local_released, .remote_effect_unknown = record.remote_effect_unknown, .effect_state = @as(execution.EffectState, if (record.execution_receipt) |receipt| execution.effectStateFromReceipt(receipt) else if (record.remote_effect_unknown or record.stage == .outcome_unknown) .unknown else if (record.dispatch_started) .executed else .not_started), .replayed = false, .recovery_hint = "Inspect the persisted recording; reconnect/replay requires new explicit user intent." }, .{});
        errdefer self.allocator.free(body);
        var response = try ownedResult(self.allocator, invocation.context, invocation.operation_id, body, record.dispatch_started, record.remote_effect_unknown or record.stage == .outcome_unknown);
        response.verification = record.verification;
        return response;
    }
};
fn inputStage(receipt: execution.InputReceipt) journal_mod.Stage {
    return switch (receipt.stage) {
        .awaiting_host_secret, .queued => .running,
        .written, .consumed => .succeeded,
        .cancelled_unsent => .failed,
        .outcome_unknown => .outcome_unknown,
    };
}
fn sameReceipt(a: ?execution.PublicReceipt, b: ?execution.PublicReceipt) bool {
    var left = a orelse return b == null;
    var right = b orelse return false;
    if (left.output_attribution_reason) |reason| {
        if (right.output_attribution_reason == null or !std.mem.eql(u8, reason, right.output_attribution_reason.?)) return false;
    } else if (right.output_attribution_reason != null) return false;
    left.output_attribution_reason = null;
    right.output_attribution_reason = null;
    return std.meta.eql(left, right);
}
pub fn waitReady(snapshot: execution.Snapshot, until: WaitUntil, after_revision: u64) bool {
    if (until == .revision) return snapshot.revision > after_revision;
    if (terminalState(snapshot.state) or snapshot.remote_effect_unknown or snapshot.input_handed_off) return true;
    if (until == .terminal) return false;
    if (snapshot.process) |process| if (process.foreground_finished) return true;
    if (snapshot.input_wait) |input| if (input.kind != .terminal_stream) return true;
    return false;
}

fn terminalState(state: execution.State) bool {
    return switch (state) {
        .sealed, .interval_recorded, .cancelled_unsent, .outcome_unknown, .recording_degraded => true,
        else => false,
    };
}
fn sameAuthority(a: host.Context, b: host.Context) bool {
    return a.conversation_id.eql(b.conversation_id) and a.task_id.eql(b.task_id);
}
fn string(args: std.json.Value, name: []const u8) ![]const u8 {
    const value = args.object.get(name) orelse return error.InvalidArguments;
    if (value != .string) return error.InvalidArguments;
    return value.string;
}
fn integer(args: std.json.Value, name: []const u8, default: u64, min: u64, max: u64) !u64 {
    const value = args.object.get(name) orelse return default;
    if (value != .integer or value.integer < 0) return error.InvalidArguments;
    const result: u64 = @intCast(value.integer);
    if (result < min or result > max) return error.InvalidArguments;
    return result;
}
fn cursor(args: std.json.Value, name: []const u8) !u64 {
    const value = args.object.get(name) orelse return 0;
    if (value != .string) return error.InvalidArguments;
    return std.fmt.parseInt(u64, value.string, 10) catch error.InvalidCursor;
}
fn checkResumedParent(invocation: host.Invocation, target: identity.SessionHandle, snapshot: execution.Snapshot) !void {
    const id = snapshot.shell.id orelse return error.ShellContextChanged;
    const revision = invocation.arguments.object.get("shell_revision") orelse return error.ShellContextChanged;
    if (!snapshot.owner.eql(target) or !std.mem.eql(u8, &id, try string(invocation.arguments, "shell_id")) or
        revision != .integer or revision.integer != snapshot.shell.revision) return error.ShellContextChanged;
    if (snapshot.shell.prompt_ready != true) return error.ShellPromptNotObserved;
    try execution.requireReadyInput(snapshot);
}

fn ownedResult(a: std.mem.Allocator, context: host.Context, operation_id: u64, body: []const u8, started: bool, unknown: bool) !host.Result {
    const blocks = try a.alloc(host.Block, 1);
    blocks[0] = .{ .structured = body };
    return .{ .status = if (unknown) .outcome_unknown else .succeeded, .blocks = blocks, .receipt = .{ .conversation_id = context.conversation_id, .task_id = context.task_id, .operation_id = operation_id, .binding_revision = context.binding_revision, .side_effect_started = started, .remote_effect_unknown = unknown } };
}

test "execution authorization rejection retains known unsent facts" {
    const Mock = struct {
        fn authorize(raw: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return @as(*anyerror, @ptrCast(@alignCast(raw))).*;
        }
        fn resolve(_: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            return error.UnexpectedDispatch;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal = try journal_mod.Journal.open(a, std.testing.io, tmp.dir, "denied.json");
    defer journal.deinit();
    var failure: anyerror = error.TargetNotAuthorized;
    var controller = Controller.init(a, &journal, .{ .context = &failure, .authorize = Mock.authorize, .resolve = Mock.resolve });
    defer controller.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const json = "{\"session_ref\":\"approved-target\",\"command\":\"pwd\",\"request_key\":\"denied\",\"wait_ms\":2000}";
    const args = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer args.deinit();
    const invocation: host.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "denied-call", .tool_id = "host.run_in_terminal", .arguments = args.value, .arguments_json = json, .arguments_hash = execution.digest(json), .canonical_arguments_hash = try @import("canonical_arguments.zig").digest(a, args.value) };
    const response = try controller.execute(invocation, 1);
    try std.testing.expect(response == .result);
    var result = response.result;
    defer result.deinit(a);
    try result.validate(context, 1);
    try std.testing.expectEqual(.rejected, result.status);
    try std.testing.expect(!result.receipt.side_effect_started and result.receipt.local_released and !result.receipt.remote_effect_unknown);
    try std.testing.expectEqual(@as(usize, 0), controller.entries.items.len);
    const body = try std.json.parseFromSlice(std.json.Value, a, result.blocks[0].structured, .{});
    defer body.deinit();
    try std.testing.expectEqualStrings("TargetNotAuthorized", body.value.object.get("error_code").?.string);
    try std.testing.expectEqualStrings("cancelled_unsent", body.value.object.get("state").?.string);
    try std.testing.expect(body.value.object.get("next_tool") == null);

    var recovery = invocation;
    recovery.operation_id = 2;
    recovery.call_id = "unsent-shell-command";
    recovery.arguments_json = "{\"session_ref\":\"approved-target\",\"command\":\"pwd\",\"request_key\":\"unsent-shell\",\"wait_ms\":2000}";
    const recovery_args = try std.json.parseFromSlice(std.json.Value, a, recovery.arguments_json, .{});
    defer recovery_args.deinit();
    recovery.arguments = recovery_args.value;
    recovery.arguments_hash = execution.digest(recovery.arguments_json);
    failure = error.IntegrationUnavailable;
    var unavailable = (try controller.execute(recovery, 2)).result;
    defer unavailable.deinit(a);
    try unavailable.validate(context, 2);
    try std.testing.expectEqual(.rejected, unavailable.status);
    try std.testing.expect(!unavailable.receipt.side_effect_started and !unavailable.receipt.remote_effect_unknown);
    try std.testing.expectEqual(@as(usize, 0), controller.entries.items.len);
    const hint = try std.json.parseFromSlice(std.json.Value, a, unavailable.blocks[0].structured, .{});
    defer hint.deinit();
    const next = hint.value.object.get("next_arguments").?.object;
    try std.testing.expectEqualStrings("host__read_uterminal", hint.value.object.get("next_tool").?.string);
    try std.testing.expectEqualStrings("approved-target", next.get("session_ref").?.string);
    try std.testing.expect(next.get("include_control").?.bool);

    recovery.operation_id = 3;
    recovery.call_id = "nested-shell-command";
    recovery.arguments_json = "{\"session_ref\":\"approved-target\",\"command\":\"pwd\",\"request_key\":\"nested-shell\"}";
    const nested_args = try std.json.parseFromSlice(std.json.Value, a, recovery.arguments_json, .{});
    defer nested_args.deinit();
    recovery.arguments = nested_args.value;
    recovery.arguments_hash = execution.digest(recovery.arguments_json);
    recovery.canonical_arguments_hash = try @import("canonical_arguments.zig").digest(a, nested_args.value);
    failure = error.ShellContextRequired;
    try std.testing.expect(needsShellObservation(failure));
    var missing_context = (try controller.execute(recovery, 3)).result;
    defer missing_context.deinit(a);
    try missing_context.validate(context, 3);
    try std.testing.expectEqual(.rejected, missing_context.status);
    try std.testing.expect(!missing_context.receipt.side_effect_started and missing_context.receipt.local_released and !missing_context.receipt.remote_effect_unknown);
    try std.testing.expectEqual(@as(usize, 0), controller.entries.items.len);

    const rejected_json = missing_context.blocks[0].structured;
    const nested_hint = try std.json.parseFromSlice(std.json.Value, a, rejected_json, .{});
    defer nested_hint.deinit();
    const fields = nested_hint.value.object;
    try std.testing.expectEqualStrings("ShellContextRequired", fields.get("error_code").?.string);
    try std.testing.expectEqualStrings("cancelled_unsent", fields.get("state").?.string);
    try std.testing.expectEqualStrings("host__read_uterminal", fields.get("next_tool").?.string);
    const next_arguments = fields.get("next_arguments").?.object;
    try std.testing.expectEqual(@as(usize, 2), next_arguments.count());
    try std.testing.expectEqualStrings("approved-target", next_arguments.get("session_ref").?.string);
    try std.testing.expect(next_arguments.get("include_control").?.bool);
    const message = fields.get("message").?.string;
    for ([_][]const u8{ "命令未发送", "control.shell_context.id", "shell_revision", "不要改发到父层或原样重试" }) |sample| {
        try std.testing.expect(std.mem.indexOf(u8, message, sample) != null);
    }

    const projection = @import("execution_result_projection.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqualStrings(rejected_json, try projection.modelContent(arena.allocator(), recovery.tool_id, rejected_json));
    const card = (try projection.parse(arena.allocator(), recovery.tool_id, recovery.arguments_json, .rejected, missing_context.receipt, rejected_json)).?;
    try std.testing.expectEqual(.rejected, card.phase());
    try std.testing.expectEqualStrings("未执行 · 已拒绝", card.statusLabel());
    try std.testing.expectEqualStrings("命令未派发，没有执行输出。", card.outputLabel().?);
    try std.testing.expect(card.actionTarget() == null and card.terminal_output.len == 0);
}

test "input conflict refusals expose only same-session observation and known unsent state" {
    const a = std.testing.allocator;
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const json = "{\"session_ref\":\"same-session\",\"command\":\"business-command\",\"request_key\":\"old-key\"}";
    const arguments = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer arguments.deinit();
    const invocation: host.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "conflict", .tool_id = "host.run_in_terminal", .arguments = arguments.value, .arguments_json = json, .arguments_hash = execution.digest(json), .canonical_arguments_hash = try @import("canonical_arguments.zig").digest(a, arguments.value) };
    for ([_]anyerror{ error.InputConflict, error.TerminalInputConflictChanged }) |failure| {
        try std.testing.expect(needsInputObservation(failure));
        var result = try rejectedRun(a, invocation, failure);
        defer result.deinit(a);
        try result.validate(context, 1);
        try std.testing.expectEqual(.rejected, result.status);
        try std.testing.expect(!result.receipt.side_effect_started and !result.receipt.remote_effect_unknown);
        const data = try std.json.parseFromSlice(std.json.Value, a, result.blocks[0].structured, .{});
        defer data.deinit();
        const fields = data.value.object;
        try std.testing.expectEqualStrings("cancelled_unsent", fields.get("state").?.string);
        try std.testing.expectEqualStrings("host__read_uterminal", fields.get("next_tool").?.string);
        const next = fields.get("next_arguments").?.object;
        try std.testing.expectEqual(@as(usize, 2), next.count());
        try std.testing.expectEqualStrings("same-session", next.get("session_ref").?.string);
        try std.testing.expect(next.get("include_control").?.bool);
    }
}

test "execution unknown receipt retains its uncertainty and never becomes a successful RPC" {
    const a = std.testing.allocator;
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    var result = try ownedResult(a, context, 7, try a.dupe(u8, "{\"state\":\"outcome_unknown\"}"), true, true);
    defer result.deinit(a);
    try result.validate(context, 7);
    try std.testing.expectEqual(.outcome_unknown, result.status);
    try std.testing.expect(result.receipt.side_effect_started and result.receipt.remote_effect_unknown and result.receipt.local_released);
}
fn sanitized(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var index: usize = 0;
    while (index < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch 0;
        if (length != 0 and length <= bytes.len - index and std.unicode.utf8ValidateSlice(bytes[index..][0..length])) {
            try out.appendSlice(a, bytes[index..][0..length]);
            index += length;
        } else {
            try out.appendSlice(a, "�");
            index += 1;
        }
    }
    return out.toOwnedSlice(a);
}

test "execution target stop keeps other members running and preserves revocation across a busy mailbox" {
    const Mock = struct {
        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.NotAuthorized;
        }
        fn resolve(_: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            return error.WorkerBusy;
        }
    };
    const a = std.testing.allocator;
    var marker: u8 = 0;
    var controller = Controller.initWithJournal(a, undefined, .{ .context = &marker, .authorize = Mock.authorize, .resolve = Mock.resolve });
    defer controller.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .group = 9 }, .binding_revision = 1, .grant_revision = 1 };
    const first: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const second: identity.SessionHandle = .{ .session_id = @fromBackingInt(2), .generation = 1 };
    for ([_]identity.SessionHandle{ first, second }) |target| {
        const id = identity.ExecutionId.generate();
        try controller.entries.append(a, .{ .context = context, .id = id, .target = target, .journal = .{ .index = 0, .operation_ref = .generate() }, .journal_revision = 1, .journal_stage = .running, .snapshot = .{ .owner = target, .execution_id = id, .state = .running }, .next_renew_at = 0 });
    }
    controller.stopTarget(context, first);
    try std.testing.expect(controller.entries.items[0].stop_intent == .stop);
    try std.testing.expect(controller.entries.items[0].stop_requested);
    try std.testing.expect(controller.entries.items[1].stop_intent == .none);
    try std.testing.expect(!controller.entries.items[1].stop_requested);
    controller.tick(10);
    try std.testing.expect(controller.entries.items[0].stop_intent == .stop);
    try std.testing.expect(controller.entries.items[1].stop_intent == .none);
    try std.testing.expect(!controller.taskFinishing(context));
}

test "execution stop wait remains pending until the real finish receipt" {
    const Mock = struct {
        snapshot: execution.Snapshot,
        revokes: usize = 0,
        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.NotAuthorized;
        }
        fn resolve(raw: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            return .{ .context = raw, .binding = undefined, .vtable = undefined };
        }
        fn call(raw: *anyopaque, _: terminal.Service, action: TerminalAction) !TerminalResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return switch (action) {
                .snapshot => .{ .snapshot = self.snapshot },
                .revoke => blk: {
                    self.revokes += 1;
                    self.snapshot.grant = null;
                    self.snapshot.local_released = true;
                    self.snapshot.input_ready = true;
                    self.snapshot.revision += 1;
                    break :blk .done;
                },
                .output => |request| .{ .output = .{ .bytes = try request.allocator.alloc(u8, 0), .start_cursor = 0, .next_cursor = 0, .gap = false, .truncated = false } },
                else => error.UnexpectedTerminalAction,
            };
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal = try journal_mod.Journal.open(a, std.testing.io, tmp.dir, "stop-wait.json");
    defer journal.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const id = identity.ExecutionId.generate();
    const grant: execution.Grant = .{ .execution_id = id, .task_id = context.task_id, .fence = 2, .input_epoch = 1, .ownership_revision = 1 };
    const original = try journal.begin(.{ .context = context, .tool_id = "host.run_in_terminal", .request_key = "run", .canonical_hash = @splat(1), .turn_id = 1, .call_id = "run" });
    try journal.update(original, 1, .{ .stage = .dispatch_started, .execution = id });
    var mock: Mock = .{ .snapshot = .{
        .owner = target,
        .completion_source = .private_protocol,
        .execution_id = id,
        .execution_fence = 2,
        .execution_input_epoch = 1,
        .state = .running,
        .grant = grant,
        .command_accepted = true,
        .submit_sent = true,
        .accepted_sequence = 1,
        .submit_sequence = 2,
        .submit_ack_sequence = 3,
        .submit_native_bytes = 5,
        .native_wake_written = true,
        .local_released = false,
        .input_ready = false,
        .revision = 1,
        .start = .{ .raw_offset = 0, .sequence = 1, .event_sequence = 1 },
        .recording_id = "0123456789abcdef0123456789abcdef".*,
        .recording_generation = 1,
        .manifest_revision = 1,
        .output_scope = .session_interval,
        .output_attribution_reason = "OutputProcessIdentityUnknown",
    } };
    var controller = Controller.init(a, &journal, .{ .context = &mock, .authorize = Mock.authorize, .resolve = Mock.resolve, .terminal_call = Mock.call });
    defer controller.deinit();
    try controller.entries.append(a, .{ .context = context, .id = id, .target = target, .journal = original, .journal_revision = 2, .journal_stage = .running, .snapshot = mock.snapshot, .next_renew_at = std.math.maxInt(i64) });
    const reference = try std.fmt.allocPrint(a, "x1:{s}", .{std.fmt.bytesToHex(id.bytes, .lower)});
    defer a.free(reference);
    const json = try std.fmt.allocPrint(a, "{{\"execution_ref\":\"{s}\",\"request_key\":\"stop-1\",\"wait_ms\":2000}}", .{reference});
    defer a.free(json);
    var args = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer args.deinit();
    const invocation: host.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 9, .turn_id = 1, .call_id = "stop", .tool_id = "host.stop_execution", .arguments = args.value, .arguments_json = json, .arguments_hash = execution.digest(json), .canonical_arguments_hash = try @import("canonical_arguments.zig").digest(a, args.value) };
    const response = try controller.execute(invocation, 10);
    try std.testing.expect(response == .wait);
    try std.testing.expectEqual(@as(usize, 1), mock.revokes);
    try std.testing.expect(response.wait.until == .decision and response.wait.deadline == 2010);
    // Revocation alone did not end the command; the wait stays pending.
    try std.testing.expect((try controller.pollWait(response.wait, 11)) == null);
    mock.snapshot.state = .interval_recorded;
    mock.snapshot.process = .{ .foreground_finished = true, .exit_code = 130 };
    mock.snapshot.recording_settled = true;
    mock.snapshot.interval_saved = true;
    mock.snapshot.end = .{ .raw_offset = 20, .sequence = 2, .event_sequence = 2 };
    mock.snapshot.manifest_revision = 2;
    mock.snapshot.revision += 1;
    var finished = (try controller.pollWait(response.wait, 12)).?;
    defer finished.deinit(a);
    try finished.validate(context, 9);
    try std.testing.expectEqual(.succeeded, finished.status);
    try std.testing.expect(!finished.receipt.remote_effect_unknown);
    const body = try std.json.parseFromSlice(std.json.Value, a, finished.blocks[0].structured, .{});
    defer body.deinit();
    try std.testing.expect(body.value.object.get("stop_requested").?.bool);
    try std.testing.expectEqualStrings("partial_possible", body.value.object.get("effect_state").?.string);
    try std.testing.expectEqualStrings("interval_recorded", body.value.object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 130), body.value.object.get("snapshot").?.object.get("process").?.object.get("exit_code").?.integer);
}

test "execution interval publication retains durable receipt before next input prompt" {
    const Mock = struct {
        current: execution.Snapshot,
        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.NotAuthorized;
        }
        fn resolve(raw: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            return .{ .context = raw, .binding = undefined, .vtable = undefined };
        }
        fn call(raw: *anyopaque, _: terminal.Service, action: TerminalAction) !TerminalResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return switch (action) {
                .snapshot => .{ .snapshot = self.current },
                .output => |value| .{ .output = .{ .bytes = try value.allocator.alloc(u8, 0), .start_cursor = 0, .next_cursor = 0, .gap = false, .truncated = false } },
                else => error.UnexpectedTerminalAction,
            };
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal = try journal_mod.Journal.open(a, std.testing.io, tmp.dir, "publication.json");
    defer journal.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const id = identity.ExecutionId.generate();
    const operation = try journal.begin(.{ .context = context, .tool_id = "host.run_in_terminal", .request_key = "interval-publication", .canonical_hash = @splat(1), .turn_id = 1, .call_id = "publication-call" });
    try journal.update(operation, 1, .{ .stage = .dispatch_started, .execution = id, .local_released = false });
    const previous: execution.Snapshot = .{ .owner = target, .execution_id = id, .state = .running, .execution_fence = 1, .execution_input_epoch = 1, .input_ready = false, .local_released = false, .command_accepted = true, .submit_sent = true, .accepted_sequence = 1, .submit_sequence = 2, .submit_ack_sequence = 3, .submit_native_bytes = 5, .native_wake_written = true, .recording_id = "0123456789abcdef0123456789abcdef".*, .recording_generation = 1, .start = .{ .raw_offset = 0, .sequence = 1, .event_sequence = 1 }, .manifest_revision = 1, .output_scope = .session_interval, .output_attribution_reason = "OutputProcessIdentityUnknown" };
    try journal.update(operation, 2, .{ .stage = .running, .execution_receipt = execution.PublicReceipt.fromSnapshot(previous), .local_released = false });
    var mock: Mock = .{ .current = previous };
    mock.current.state = .interval_recorded;
    mock.current.end = .{ .raw_offset = 20, .sequence = 2, .event_sequence = 2 };
    mock.current.process = .{ .exit_code = 0, .foreground_finished = true };
    // The interval is durable before the following shell prompt arrives.
    mock.current.input_ready = false;
    mock.current.local_released = true;
    mock.current.recording_settled = true;
    mock.current.interval_saved = true;
    mock.current.manifest_revision = 2;
    mock.current.revision += 1;
    var controller = Controller.init(a, &journal, .{ .context = &mock, .authorize = Mock.authorize, .resolve = Mock.resolve, .terminal_call = Mock.call });
    defer controller.deinit();
    try controller.entries.append(a, .{ .context = context, .id = id, .target = target, .journal = operation, .journal_revision = 3, .journal_stage = .running, .snapshot = previous, .next_renew_at = 0 });
    const durable = try tmp.dir.readFileAlloc(std.testing.io, "publication.json", a, .unlimited);
    defer a.free(durable);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "publication.json", .data = "external change" });
    try std.testing.expectError(error.JournalConflict, controller.refresh(0, 10));
    try std.testing.expect(controller.entries.items[0].snapshot.state == .running and !controller.entries.items[0].snapshot.recording_settled);
    try std.testing.expectEqual(@as(u64, 3), controller.entries.items[0].journal_revision);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "publication.json", .data = durable });
    try controller.refresh(0, 11);
    try std.testing.expect(controller.entries.items[0].snapshot.state == .interval_recorded and controller.entries.items[0].snapshot.interval_saved);
    var saved = try journal.snapshot(a, operation);
    defer saved.deinit(a);
    try std.testing.expect(saved.stage == .succeeded and saved.execution_receipt.?.interval_saved and !saved.execution_receipt.?.sealed);
    try std.testing.expect(!controller.entries.items[0].snapshot.input_ready);
    mock.current.input_ready = true;
    mock.current.revision += 1;
    try controller.refresh(0, 12);
    // The archived receipt retains its original empty-prompt observation.
    // Task settlement uses the actual lease release, not input_ready, which
    // also becomes false whenever the human is editing their next command.
    try std.testing.expect(!controller.entries.items[0].snapshot.input_ready);
    // A later execution must not replace this original saved completion.
    mock.current.execution_id = identity.ExecutionId.generate();
    try controller.refresh(0, 13);
    try std.testing.expect(controller.entries.items[0].snapshot.execution_id.?.eql(id));
    try std.testing.expect(controller.entries.items[0].snapshot.state == .interval_recorded);
}

test "execution input request key preserves controlled consumption through revocation and recovery without replay" {
    try testInputReceiptRecovery(false, false);
}

test "execution input request key preserves terminal written receipt through revocation and recovery without replay" {
    try testInputReceiptRecovery(true, false);
}

test "execution deadline cancelled input admission records a known unsent failure without replay" {
    try testInputReceiptRecovery(false, true);
}

fn testInputReceiptRecovery(stream: bool, cancel_before_input: bool) !void {
    const Mock = struct {
        snapshot: execution.Snapshot,
        input_calls: usize = 0,
        secret_prompts: usize = 0,
        busy_once: bool = true,
        allowed: bool = true,
        cancel_before_input: bool = false,
        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.NotAuthorized;
        }
        fn resolve(raw: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            return .{ .context = raw, .binding = undefined, .vtable = undefined };
        }
        fn inputAuthorize(raw: *anyopaque, _: host.Invocation, _: identity.SessionHandle, _: identity.ExecutionId, _: execution.InputRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.allowed) return error.PermissionDenied;
        }
        fn secretRequest(raw: *anyopaque, _: host.Invocation, _: identity.SessionHandle, _: identity.ExecutionId, request: execution.InputRequest) !execution.InputReceipt {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.secret_prompts += 1;
            const receipt: execution.InputReceipt = .{ .input_sequence = request.input_sequence, .wait_sequence = request.wait_sequence, .kind = .host_secret, .stage = .awaiting_host_secret };
            self.snapshot.input_receipt = receipt;
            self.snapshot.revision += 1;
            return receipt;
        }
        fn call(raw: *anyopaque, _: terminal.Service, action: TerminalAction) !TerminalResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return switch (action) {
                .snapshot => .{ .snapshot = self.snapshot },
                .input => |request| blk: {
                    if (self.cancel_before_input) return error.CancelledBeforeDispatch;
                    if (self.busy_once) {
                        self.busy_once = false;
                        return error.WorkerBusy;
                    }
                    self.input_calls += 1;
                    const receipt: execution.InputReceipt = .{ .input_sequence = request.input_sequence, .wait_sequence = request.wait_sequence, .kind = request.kind, .stage = .queued };
                    self.snapshot.input_receipt = receipt;
                    self.snapshot.revision += 1;
                    break :blk .{ .input = receipt };
                },
                .output => |request| .{ .output = .{ .bytes = try request.allocator.alloc(u8, 0), .start_cursor = 0, .next_cursor = 0, .gap = false, .truncated = false } },
                .revoke => blk: {
                    self.snapshot.grant = null;
                    break :blk .done;
                },
                else => .done,
            };
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal = try journal_mod.Journal.open(a, std.testing.io, tmp.dir, "inputs.json");
    defer journal.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const id = identity.ExecutionId.generate();
    const grant: execution.Grant = .{ .execution_id = id, .task_id = context.task_id, .fence = 2, .input_epoch = 1, .ownership_revision = 1 };
    const original = try journal.begin(.{ .context = context, .tool_id = "host.run_in_terminal", .request_key = "run", .canonical_hash = @splat(1), .turn_id = 1, .call_id = "run" });
    try journal.update(original, 1, .{ .stage = .dispatch_started, .execution = id });
    var mock: Mock = .{ .snapshot = .{ .owner = target, .execution_id = id, .execution_fence = 2, .execution_input_epoch = 1, .state = .running, .completion_source = if (stream) .shell_reported else .private_protocol, .grant = grant, .input_wait = .{ .sequence = if (stream) execution.stream_wait_sequence else 7, .kind = if (stream) .terminal_stream else .controlled_line }, .submit_sent = true } };
    var controller = Controller.init(a, &journal, .{ .context = &mock, .authorize = Mock.authorize, .resolve = Mock.resolve, .terminal_call = Mock.call, .authorize_input = Mock.inputAuthorize, .request_secret = Mock.secretRequest });
    mock.cancel_before_input = cancel_before_input;
    defer controller.deinit();
    try controller.entries.append(a, .{ .context = context, .id = id, .target = target, .journal = original, .journal_revision = 2, .journal_stage = .dispatch_started, .snapshot = mock.snapshot, .next_renew_at = std.math.maxInt(i64) });
    const reference = try std.fmt.allocPrint(a, "x1:{s}", .{std.fmt.bytesToHex(id.bytes, .lower)});
    defer a.free(reference);
    const json = try std.fmt.allocPrint(a, "{{\"execution_ref\":\"{s}\",\"request_key\":\"line-1\",\"text\":\"ordinary line\"}}", .{reference});
    defer a.free(json);
    var args = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer args.deinit();
    const invocation: host.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 9, .turn_id = 1, .call_id = "input", .tool_id = "host.send_execution_input", .arguments = args.value, .arguments_json = json, .arguments_hash = execution.digest(json), .canonical_arguments_hash = try @import("canonical_arguments.zig").digest(a, args.value) };
    if (cancel_before_input) {
        try std.testing.expectError(error.CancelledBeforeDispatch, controller.execute(invocation, 9));
        const operation = try controller.beginJournal(invocation);
        var record = try journal.snapshot(a, operation);
        defer record.deinit(a);
        try std.testing.expectEqual(journal_mod.Stage.failed, record.stage);
        try std.testing.expect(!record.remote_effect_unknown);
        try std.testing.expectError(error.CancelledBeforeDispatch, controller.execute(invocation, 10));
        try std.testing.expectEqual(@as(usize, 0), mock.input_calls);
        return;
    }
    try std.testing.expectError(error.WorkerBusy, controller.execute(invocation, 9));
    var response = try controller.execute(invocation, 10);
    defer response.result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), mock.input_calls);
    mock.snapshot.input_receipt.?.stage = if (stream) .written else .consumed;
    mock.snapshot.input_receipt.?.accepted_bytes = 13;
    mock.snapshot.revision += 1;
    var repeated = try controller.execute(invocation, 11);
    defer repeated.result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), mock.input_calls);
    try std.testing.expect(std.mem.indexOf(u8, repeated.result.blocks[0].structured, if (stream) "written" else "consumed") != null);
    mock.snapshot.input_wait = .{ .sequence = 8, .kind = .host_secret };
    mock.snapshot.revision += 1;
    const secret_json = try std.fmt.allocPrint(a, "{{\"execution_ref\":\"{s}\",\"request_key\":\"host-secret-1\",\"host_secret_request\":true}}", .{reference});
    defer a.free(secret_json);
    var secret_args = try std.json.parseFromSlice(std.json.Value, a, secret_json, .{});
    defer secret_args.deinit();
    var secret_invocation = invocation;
    secret_invocation.operation_id = 10;
    secret_invocation.arguments = secret_args.value;
    secret_invocation.arguments_json = secret_json;
    secret_invocation.arguments_hash = execution.digest(secret_json);
    secret_invocation.canonical_arguments_hash = try @import("canonical_arguments.zig").digest(a, secret_args.value);
    var prompt = try controller.execute(secret_invocation, 11);
    defer prompt.result.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, prompt.result.blocks[0].structured, "awaiting_host_secret") != null);
    try std.testing.expect(!prompt.result.receipt.side_effect_started);
    var same_prompt = try controller.execute(secret_invocation, 11);
    defer same_prompt.result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), mock.secret_prompts);
    mock.snapshot.input_receipt.?.stage = .consumed;
    mock.snapshot.input_wait = null;
    mock.snapshot.revision += 1;
    var secret_submitted = try controller.execute(secret_invocation, 12);
    defer secret_submitted.result.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, secret_submitted.result.blocks[0].structured, "secret_submitted") != null);
    try std.testing.expectEqual(@as(usize, 1), mock.secret_prompts);
    mock.allowed = false;
    mock.snapshot.grant = null;
    mock.snapshot.input_wait = null;
    mock.snapshot.input_handed_off = true;
    mock.snapshot.revision += 1;
    var after_revoke = try controller.execute(invocation, 12);
    defer after_revoke.result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), mock.input_calls);
    try std.testing.expect(std.mem.indexOf(u8, after_revoke.result.blocks[0].structured, if (stream) "written" else "consumed") != null);
    const stored = try tmp.dir.readFileAlloc(std.testing.io, "inputs.json", a, .unlimited);
    defer a.free(stored);
    try std.testing.expect(std.mem.indexOf(u8, stored, "ordinary line") == null);
    var recovered = Controller.init(a, &journal, .{ .context = &mock, .authorize = Mock.authorize, .resolve = Mock.resolve, .terminal_call = Mock.call });
    defer recovered.deinit();
    const operation = try recovered.beginJournal(invocation);
    var record = try journal.snapshot(a, operation);
    defer record.deinit(a);
    try std.testing.expect(operation.reused and record.execution_receipt.?.input_receipt.?.stage == @as(@FieldType(execution.InputReceipt, "stage"), if (stream) .written else .consumed));
    try std.testing.expectEqual(if (stream) execution.CompletionSource.shell_reported else .private_protocol, record.execution_receipt.?.completion_source);
    var recovery_result = try recovered.recoveredResult(invocation, record);
    defer recovery_result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), mock.input_calls);
}

test "current-tab read-only execution history crosses related Tasks without granting stop or input" {
    const a = std.testing.allocator;
    const Mock = struct {
        allowed: bool = true,
        resolves: usize = 0,
        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.UnexpectedEffect;
        }
        fn resolve(raw: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.resolves += 1;
            return error.UnexpectedLiveRead;
        }
        fn read(raw: *anyopaque, current: host.Context, original: host.Context, _: identity.SessionHandle, _: identity.ExecutionId) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.allowed or !@import("host_queries.zig").sameHistoricalBinding(original, current)) return error.TargetNotAuthorized;
        }
    };
    var mock: Mock = .{};
    var controller = Controller.initWithJournal(a, undefined, .{ .context = &mock, .authorize = Mock.authorize, .resolve = Mock.resolve, .authorize_read = Mock.read });
    defer controller.deinit();
    const original: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .group = 7 }, .binding_revision = 1, .grant_revision = 1 };
    var later = original;
    later.task_id = .generate();
    later.grant_revision += 1;
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(44), .generation = 2 };
    const id = identity.ExecutionId.generate();
    const bytes = "prior task output";
    try controller.entries.append(a, .{ .context = original, .id = id, .target = target, .journal = .{ .index = 0, .operation_ref = .generate() }, .journal_revision = 1, .journal_stage = .succeeded, .snapshot = .{ .owner = target, .execution_id = id, .state = .interval_recorded, .revision = 3, .local_released = true }, .next_renew_at = 0, .retained_output = .{ .bytes = try a.dupe(u8, bytes), .start_cursor = 0, .next_cursor = bytes.len, .gap = false, .truncated = false } });
    const reference = try std.fmt.allocPrint(a, "x1:{s}", .{std.fmt.bytesToHex(id.bytes, .lower)});
    defer a.free(reference);
    const wire = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = reference, .wait_ms = 100, .after_revision = 3 }, .{});
    defer a.free(wire);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
    defer parsed.deinit();
    var invocation: host.Invocation = .{ .context = later, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "historical-execution", .tool_id = "host.get_execution", .arguments = parsed.value, .arguments_json = wire, .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    var result = (try controller.execute(invocation, 1)).result;
    defer result.deinit(a);
    try result.validate(later, 1);
    try std.testing.expect(std.mem.indexOf(u8, result.blocks[0].structured, bytes) != null);
    try std.testing.expectEqual(@as(usize, 0), mock.resolves);
    invocation.tool_id = "host.stop_execution";
    try std.testing.expectError(error.ExecutionNotFound, controller.execute(invocation, 1));
    invocation.tool_id = "host.send_execution_input";
    try std.testing.expectError(error.ExecutionNotFound, controller.execute(invocation, 1));
    invocation.tool_id = "host.wait_execution";
    const wait = (try controller.execute(invocation, 1)).wait;
    mock.allowed = false;
    try std.testing.expectError(error.TargetNotAuthorized, controller.pollWait(wait, 101));
    try std.testing.expectError(error.TargetNotAuthorized, controller.interruptedReadWait(wait, "new_input"));
    invocation.tool_id = "host.get_execution";
    try std.testing.expectError(error.TargetNotAuthorized, controller.execute(invocation, 1));
    mock.allowed = true;
    invocation.context.binding = .{ .group = 8 };
    try std.testing.expectError(error.TargetNotAuthorized, controller.execute(invocation, 1));
}

test "efficiency execution output honors requested bytes and bounds escaped response without cursor loss" {
    const a = std.testing.allocator;
    const Mock = struct {
        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.UnexpectedEffect;
        }
        fn resolve(_: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            return error.UnexpectedLiveRead;
        }
    };
    var token: u8 = 0;
    var controller = Controller.initWithJournal(a, undefined, .{ .context = &token, .authorize = Mock.authorize, .resolve = Mock.resolve });
    defer controller.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const id = identity.ExecutionId.generate();
    const bytes = try a.alloc(u8, 48 * 1024);
    @memset(bytes, 'a');
    try controller.entries.append(a, .{ .context = context, .id = id, .target = target, .journal = undefined, .journal_revision = 1, .journal_stage = .succeeded, .snapshot = .{ .owner = target, .execution_id = id, .state = .interval_recorded, .revision = 3 }, .next_renew_at = 0, .retained_output = .{ .bytes = bytes, .start_cursor = 0, .next_cursor = bytes.len, .gap = false, .truncated = false } });
    var result = try controller.result(context, 1, 0, 0, 65536, false, null);
    defer result.deinit(a);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, result.blocks[0].structured, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 48 * 1024), parsed.value.object.get("output").?.string.len);
    @memset(bytes, 1); // Each byte expands to a six-byte JSON escape.
    var escaped = try controller.result(context, 2, 0, 0, 65536, false, null);
    defer escaped.deinit(a);
    try std.testing.expect(escaped.blocks[0].structured.len <= 65536);
    const page = try std.json.parseFromSlice(std.json.Value, a, escaped.blocks[0].structured, .{});
    defer page.deinit();
    const consumed = try std.fmt.parseInt(usize, page.value.object.get("next_cursor").?.string, 10);
    try std.testing.expect(consumed > 0 and consumed < bytes.len);
    try std.testing.expectEqual(consumed, page.value.object.get("output").?.string.len);
    try std.testing.expect(page.value.object.get("truncated").?.bool);
    var next = try controller.result(context, 3, 0, consumed, 65536, false, null);
    defer next.deinit(a);
    const continued = try std.json.parseFromSlice(std.json.Value, a, next.blocks[0].structured, .{});
    defer continued.deinit();
    try std.testing.expectEqual(@as(i64, @intCast(consumed)), continued.value.object.get("output_cursor").?.integer);
}

test "efficiency semantic wait ignores ordinary revisions and stream capabilities" {
    var snapshot: execution.Snapshot = .{ .owner = .{ .session_id = @fromBackingInt(1), .generation = 1 }, .state = .running, .revision = 99, .input_wait = .{ .sequence = execution.stream_wait_sequence, .kind = .terminal_stream } };
    try std.testing.expect(waitReady(snapshot, .revision, 1));
    try std.testing.expect(!waitReady(snapshot, .decision, 1));
    try std.testing.expect(!waitReady(snapshot, .terminal, 1));
    snapshot.input_wait = .{ .sequence = 1, .kind = .controlled_line };
    try std.testing.expect(waitReady(snapshot, .decision, 1));
    snapshot.input_wait = null;
    snapshot.process = .{ .foreground_finished = true, .exit_code = 0 };
    try std.testing.expect(waitReady(snapshot, .decision, 1));
    try std.testing.expect(!waitReady(snapshot, .terminal, 1));
    snapshot.state = .interval_recorded;
    try std.testing.expect(waitReady(snapshot, .terminal, 1));
    snapshot.state = .running;
    snapshot.process = null;
    snapshot.remote_effect_unknown = true;
    try std.testing.expect(waitReady(snapshot, .decision, 1));
}

test "execution progress is readable during recording capacity exhaustion and after reconnect" {
    const TestBackend = struct {
        snapshot: execution.Snapshot,
        output: []const u8,
        connected: bool = true,
        reads: usize = 0,

        fn authorize(_: *anyopaque, _: host.Invocation, _: []const u8, _: []const u8, _: [32]u8) !Target {
            return error.RecordingExecutionCapacity;
        }
        fn resolve(raw: *anyopaque, _: host.Context, _: identity.SessionHandle) !terminal.Service {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.connected) return error.StaleReference;
            return .{ .context = raw, .binding = undefined, .vtable = undefined };
        }
        fn call(raw: *anyopaque, _: terminal.Service, action: TerminalAction) !TerminalResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return switch (action) {
                .snapshot => .{ .snapshot = self.snapshot },
                .output => |read| result: {
                    if (!read.id.eql(self.snapshot.execution_id.?)) return error.ExecutionNotFound;
                    self.reads += 1;
                    const start: usize = @intCast(@min(read.cursor, self.output.len));
                    const end = @min(start + read.max_bytes, self.output.len);
                    break :result .{ .output = .{ .bytes = try read.allocator.dupe(u8, self.output[start..end]), .start_cursor = start, .next_cursor = end, .gap = false, .truncated = end < self.output.len } };
                },
                else => error.UnexpectedTerminalMutation,
            };
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal = try journal_mod.Journal.open(a, std.testing.io, tmp.dir, "progress.json");
    defer journal.deinit();
    const context: host.Context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const id: identity.ExecutionId = .generate();
    const operation = try journal.begin(.{ .context = context, .tool_id = "host.run_in_terminal", .request_key = "original-job", .canonical_hash = @splat(1), .turn_id = 1, .call_id = "original-job" });
    try journal.update(operation, 1, .{ .stage = .dispatch_started, .execution = id, .local_released = false });
    const running: execution.Snapshot = .{ .owner = target, .execution_id = id, .state = .running, .recording_id = "0123456789abcdef0123456789abcdef".*, .recording_generation = 1, .manifest_revision = 1, .execution_fence = 1, .execution_input_epoch = 1, .command_accepted = true, .submit_sent = true, .accepted_sequence = 1, .submit_sequence = 2, .submit_ack_sequence = 3, .submit_native_bytes = 5, .input_ready = false, .local_released = false };
    try journal.update(operation, 2, .{ .stage = .running, .execution_receipt = execution.PublicReceipt.fromSnapshot(running), .local_released = false });
    var backend: TestBackend = .{ .snapshot = running, .output = "progress 25%\n" };
    var controller = Controller.init(a, &journal, .{ .context = &backend, .authorize = TestBackend.authorize, .resolve = TestBackend.resolve, .terminal_call = TestBackend.call });
    defer controller.deinit();
    try controller.entries.append(a, .{ .context = context, .id = id, .target = target, .journal = operation, .journal_revision = 3, .journal_stage = .running, .snapshot = running, .next_renew_at = 0 });

    const reference = try std.fmt.allocPrint(a, "x1:{s}", .{std.fmt.bytesToHex(id.bytes, .lower)});
    defer a.free(reference);
    const run_args = "{\"command\":\"probe progress\",\"session_ref\":\"test\",\"request_key\":\"new-probe\"}";
    const run_json = try std.json.parseFromSlice(std.json.Value, a, run_args, .{});
    defer run_json.deinit();
    var invocation: host.Invocation = .{ .context = context, .authority = .execution_control, .operation_id = 1, .turn_id = 1, .call_id = "new-probe", .tool_id = "host.run_in_terminal", .arguments = run_json.value, .arguments_json = run_args, .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) };
    var rejected = (try controller.execute(invocation, 1)).result;
    defer rejected.deinit(a);
    try std.testing.expectEqual(.rejected, rejected.status);
    try std.testing.expect(!rejected.receipt.side_effect_started);
    try std.testing.expect(std.mem.indexOf(u8, rejected.blocks[0].structured, "RecordingExecutionCapacity") != null);

    const read_args = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = reference, .wait_ms = 100, .after_revision = running.revision }, .{});
    defer a.free(read_args);
    const read_json = try std.json.parseFromSlice(std.json.Value, a, read_args, .{});
    defer read_json.deinit();
    invocation.tool_id = "host.wait_execution";
    invocation.arguments = read_json.value;
    invocation.arguments_json = read_args;
    const wait = (try controller.execute(invocation, 2)).wait;
    backend.snapshot.revision += 1;
    backend.snapshot.output_received = backend.output.len;
    var progress = (try controller.pollWait(wait, 3)).?;
    defer progress.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, progress.blocks[0].structured, "progress 25%") != null);

    backend.output = "progress 25%\nprogress 50%\n";
    backend.snapshot.revision += 1;
    backend.snapshot.output_received = backend.output.len;
    controller.tick(4);
    const reads_before_disconnect = backend.reads;
    backend.connected = false;
    controller.tick(5);
    backend.connected = true;
    backend.snapshot.owner = try target.nextGeneration();
    backend.snapshot.execution_id = .generate();
    backend.output = "successor output";
    controller.tick(6);

    invocation.tool_id = "host.get_execution";
    var retained = (try controller.execute(invocation, 7)).result;
    defer retained.deinit(a);
    const result = try std.json.parseFromSlice(std.json.Value, a, retained.blocks[0].structured, .{});
    defer result.deinit();
    try std.testing.expectEqualStrings(reference, result.value.object.get("execution_ref").?.string);
    try std.testing.expectEqualStrings("outcome_unknown", result.value.object.get("state").?.string);
    try std.testing.expectEqualStrings("SessionReconnected", controller.entries.items[0].snapshot.failure.?);
    try std.testing.expect(controller.entries.items[0].snapshot.local_released);
    try std.testing.expectEqualStrings("progress 25%\nprogress 50%\n", result.value.object.get("output").?.string);
    try std.testing.expect(result.value.object.get("output_retained").?.bool);
    try std.testing.expectEqual(reads_before_disconnect, backend.reads);
}
