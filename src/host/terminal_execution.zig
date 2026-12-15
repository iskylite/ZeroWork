//! Versioned terminal execution facts with explicit evidence provenance.
//! A lease controls local input only;
//! neither TTL nor a terminal prompt proves foreground completion.
const std = @import("std");
const identity = @import("identity.zig");
pub const version = 1;
pub const ttl_ms = 15_000;
pub const renew_ms = 5_000;
pub const max_command = 65_534;
pub const State = enum { unavailable, idle, preparing, awaiting_start_boundary, awaiting_accept, awaiting_submit, running, process_finished, output_draining, recording_sealing, sealed, interval_recorded, cancelled_unsent, handed_off, outcome_unknown, recording_degraded };
/// `exact` retains the earlier strict contract for compatibility. New product
/// requests record a same-PTY interval and never imply exclusive writer identity.
pub const OutputScope = enum { exact, session_interval };
pub const OutputAttribution = enum { unverified, no_concurrent_owner_observed, concurrent_observed };
/// Separates whether the process ended from whether its business effect is
/// settled. `not_started` proves no command bytes were submitted. `executed`
/// means the approved command reached a normal known end; its ordinary business
/// effect limits still apply. `partial_possible` means a submitted command was
/// explicitly stopped or ended by an interrupt/signal, so only part of its
/// changes may exist. `unknown` means even submission/outcome is unconfirmed.
pub const EffectState = enum { not_started, executed, partial_possible, unknown };
/// Shell integration is cooperative reporting, not a private control channel.
/// Unknown preserves compatibility with receipts recorded before provenance.
pub const CompletionSource = enum { unknown, private_protocol, shell_reported };
/// Reserved stream authorization token; never emitted by a controlled reader.
pub const stream_wait_sequence: u64 = std.math.maxInt(i64);
pub const Grant = struct {
    execution_id: identity.ExecutionId,
    task_id: identity.TaskId,
    fence: u64,
    input_epoch: u64,
    ownership_revision: u64,
};
/// Controlled waits come from a shell helper. `terminal_stream` grants bounded
/// writes to the current PTY; it does not attest a waiting or consuming process.
pub const InputKind = enum { text, enter, host_secret };
pub const InputWait = struct {
    sequence: u64,
    kind: enum { controlled_line, host_secret, terminal_stream } = .controlled_line,
    max_bytes: u16 = 4096,
};
pub const InputRequest = struct {
    grant: Grant,
    wait_sequence: u64,
    input_sequence: u64,
    kind: InputKind,
    text: []const u8 = "",
};
/// Host-only boundary: bytes are obtained from a temporary secure reference,
/// never from a model tool argument or an ordinary terminal input queue.
pub const SecretAction = union(enum) {
    begin: InputRequest,
    submit: struct { request: InputRequest, bytes: []const u8 },
    cancel: InputRequest,
};
pub const InputReceipt = struct {
    input_sequence: u64,
    wait_sequence: u64,
    kind: InputKind,
    stage: enum { awaiting_host_secret, queued, written, consumed, cancelled_unsent, outcome_unknown },
    accepted_bytes: usize = 0,
};
/// Cooperative shell identity within one PTY, not authenticated host identity.
pub const ShellContext = struct {
    id: ?[32]u8 = null,
    parent_id: ?[32]u8 = null,
    revision: u64 = 0,
    depth: u8 = 0,
    kind: enum { unknown, bash, zsh } = .unknown,
    reported_host: [96]u8 = @splat(0),
    reported_host_len: u8 = 0,
    reported_user: [64]u8 = @splat(0),
    reported_user_len: u8 = 0,
    suspended: bool = false,
    prompt_ready: ?bool = null,
};
/// Fresh model-observed terminal evidence, checked atomically with attachment.
/// This is an admission fence, not proof that screen text is a Shell prompt.
pub const ShellAttachment = struct {
    task_id: identity.TaskId,
    shell_id: ?[32]u8,
    shell_revision: u64,
    input_epoch: u64,
    output_sequence: u64,
};
pub const Request = struct {
    execution_id: identity.ExecutionId,
    task_id: identity.TaskId,
    expected_input_epoch: u64,
    expected_shell_id: ?[32]u8 = null,
    expected_shell_revision: u64 = 0,
    ownership_revision: u64,
    /// Already normalized bytes displayed by approval and bound to its hash.
    command: []const u8,
    command_hash: [32]u8,
    output_scope: OutputScope = .session_interval,
};
pub const Output = struct {
    bytes: []u8,
    start_cursor: u64,
    next_cursor: u64,
    gap: bool,
    truncated: bool,
    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};
pub const ProcessReceipt = struct { exit_code: ?u8 = null, signal: ?u8 = null, foreground_finished: bool = false, background_jobs: bool = false, background_jobs_unknown: bool = false };
pub const Boundary = struct { raw_offset: u64, sequence: u64, event_sequence: u64 = 0 };
/// Readiness for *starting a new command* on a transport with an
/// independent line editor. It does not change human input ownership,
/// running-command input, or the previous command's completion receipt.
pub const CommandEdit = enum { ready, awaiting_prompt, input_conflict, unavailable };
pub const Snapshot = struct {
    /// Local PTY observation for human input routing only. Grants no execution or file access.
    foreground_ssh: bool = false,
    shell_switch: @import("../vt/shell_switch.zig").Notice = .{},
    shell: ShellContext = .{},
    owner: identity.SessionHandle,
    completion_source: CompletionSource = .unknown,
    execution_id: ?identity.ExecutionId = null,
    command_hash: [32]u8 = @splat(0),
    execution_fence: u64 = 0,
    execution_input_epoch: u64 = 0,
    accepted_sequence: u64 = 0,
    submit_sequence: u64 = 0,
    submit_ack_sequence: u64 = 0,
    submit_native_bytes: u64 = 0,
    native_wake_written: bool = false,
    submit_queued: bool = false,
    state: State = .unavailable,
    revision: u64 = 1,
    started_at: i64 = 0,
    elapsed_ms: u64 = 0,
    output_received: u64 = 0,
    interactive_execution: bool = false,
    input_wait: ?InputWait = null,
    input_receipt: ?InputReceipt = null,
    input_epoch: u64 = 0,
    lease_expires_at: i64 = 0,
    grant: ?Grant = null,
    /// Input ownership was returned to the user. Foreground/output observation
    /// continues under the original execution identity until its real end.
    input_handed_off: bool = false,
    input_ready: bool = true,
    local_released: bool = true,
    command_edit: ?CommandEdit = null,
    remote_effect_unknown: bool = false,
    command_accepted: bool = false,
    submit_sent: bool = false,
    process: ?ProcessReceipt = null,
    start: ?Boundary = null,
    end: ?Boundary = null,
    recording_id: ?[32]u8 = null,
    recording_generation: u64 = 0,
    manifest_revision: u64 = 0,
    recording_settled: bool = false,
    recording_failed: bool = false,
    stop_requested: bool = false,
    output_scope: OutputScope = .exact,
    output_attribution: OutputAttribution = .unverified,
    output_attribution_reason: ?[]const u8 = null,
    /// Saving the observed interval does not establish complete command output.
    interval_saved: bool = false,
    failure: ?[]const u8 = null,
};
pub fn effectStateOf(snapshot: Snapshot, stop_requested: bool) EffectState {
    if (!snapshot.submit_sent) return .not_started;
    if (snapshot.remote_effect_unknown or snapshot.state == .outcome_unknown or snapshot.state == .recording_degraded) return .unknown;
    if (stop_requested or snapshot.stop_requested) return .partial_possible;
    if (snapshot.process) |process| if (process.signal != null or (process.exit_code != null and process.exit_code.? == 130)) return .partial_possible;
    return .executed;
}

/// Execution state changes that can affect a wait. Output bytes and lease
/// heartbeats have their own revision and do not wake decision observers.
pub const DecisionEvent = struct {
    id: ?identity.ExecutionId = null,
    state: State = .unavailable,
    input: ?InputWait = null,
    finished: bool = false,
    handed_off: bool = false,
    unknown: bool = false,

    pub fn publish(self: *DecisionEvent, snapshot: Snapshot) void {
        const next: DecisionEvent = .{
            .id = snapshot.execution_id,
            .state = snapshot.state,
            .input = snapshot.input_wait,
            .finished = if (snapshot.process) |process| process.foreground_finished else false,
            .handed_off = snapshot.input_handed_off,
            .unknown = snapshot.remote_effect_unknown,
        };
        if (std.meta.eql(self.*, next)) return;
        self.* = next;
        if (next.id != null) @import("../platform/execution_wakeup.zig").notify();
    }
};

test "execution decision event wakes the driver for foreground completion without waking for output alone" {
    var wake = try @import("../platform/wakeup.zig").Wakeup.init();
    defer wake.deinit();
    var listener: @import("../platform/execution_wakeup.zig").Listener = .{ .wake = &wake };
    listener.register();
    defer listener.unregister();
    var event: DecisionEvent = .{};
    var snapshot: Snapshot = .{ .owner = .{ .session_id = @fromBackingInt(1) }, .execution_id = .{ .bytes = @splat(1) }, .state = .running };
    event.publish(snapshot);
    wake.drain();
    var fds = [_]std.c.pollfd{.{ .fd = wake.read_fd, .events = std.c.POLL.IN, .revents = 0 }};
    snapshot.output_received = 100;
    snapshot.revision += 1;
    event.publish(snapshot);
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&fds, 1, 0));
    snapshot.process = .{ .exit_code = 7, .foreground_finished = true };
    event.publish(snapshot);
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 0));
}

/// Lack of a shell prompt event is not evidence of a competing input owner.
/// In particular an unintegrated nested SSH shell cannot emit the outer
/// shell's next A/B event, even when it is visibly idle.
pub fn requireReadyInput(snapshot: Snapshot) !void {
    if (snapshot.grant != null or !snapshot.local_released) return error.TerminalBusy;
    if (snapshot.command_edit) |state| switch (state) {
        .ready => {},
        .awaiting_prompt => return error.TerminalBusy,
        .input_conflict => return error.InputConflict,
        .unavailable => return error.IntegrationUnavailable,
    };
    if (!snapshot.input_ready or snapshot.shell.prompt_ready == false) {
        if (snapshot.completion_source == .shell_reported) return error.ShellPromptNotObserved;
        return error.TerminalBusy;
    }
}

/// A terminal's file service belongs to the authenticated connection, not to
/// whichever Shell currently owns its PTY. Shell attachment and OSC cwd reports
/// cannot retarget that service. Check again after a native picker has waited.
pub fn requireConnectedFileTarget(owner: identity.SessionHandle, snapshot: Snapshot) !void {
    if (!snapshot.owner.eql(owner)) return error.TransferTargetChanged;
    if (snapshot.shell.depth != 0 or snapshot.shell.suspended or snapshot.shell_switch.pending)
        return error.NestedShellFileTransferUnsupported;
}

test "terminal connected file target rejects nested and pending shells without trusting reported names" {
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(42), .generation = 3 };
    var snapshot: Snapshot = .{ .owner = owner };
    // Unintegrated first-hop shells remain supported; prompt readiness is not
    // host identity and an absolute download need not inject a shell command.
    try requireConnectedFileTarget(owner, snapshot);
    snapshot.shell.prompt_ready = false;
    try requireConnectedFileTarget(owner, snapshot);
    snapshot.shell.depth = 1;
    try std.testing.expectError(error.NestedShellFileTransferUnsupported, requireConnectedFileTarget(owner, snapshot));
    // A nested Bash on the same host still has a different environment/cwd.
    @memcpy(snapshot.shell.reported_host[0..4], "same");
    snapshot.shell.reported_host_len = 4;
    try std.testing.expectError(error.NestedShellFileTransferUnsupported, requireConnectedFileTarget(owner, snapshot));
    snapshot.shell.depth = 0;
    snapshot.shell_switch.submitted("ssh other-node");
    try std.testing.expectError(error.NestedShellFileTransferUnsupported, requireConnectedFileTarget(owner, snapshot));
    snapshot.shell_switch.pending = false;
    snapshot.shell.suspended = true;
    try std.testing.expectError(error.NestedShellFileTransferUnsupported, requireConnectedFileTarget(owner, snapshot));
    snapshot.shell.suspended = false;
    // Returning to the attached parent restores the original file target.
    try requireConnectedFileTarget(owner, snapshot);
    snapshot.owner.generation += 1;
    try std.testing.expectError(error.TransferTargetChanged, requireConnectedFileTarget(owner, snapshot));
}

test "terminal readiness distinguishes missing nested shell prompt from held input" {
    var snapshot: Snapshot = .{ .owner = .{ .session_id = @fromBackingInt(1) }, .completion_source = .shell_reported, .input_ready = false };
    try std.testing.expectError(error.ShellPromptNotObserved, requireReadyInput(snapshot));
    snapshot.local_released = false;
    try std.testing.expectError(error.TerminalBusy, requireReadyInput(snapshot));
    snapshot.local_released = true;
    snapshot.input_ready = true;
    try requireReadyInput(snapshot);
    snapshot.input_handed_off = true;
    snapshot.shell.prompt_ready = false;
    try std.testing.expectError(error.ShellPromptNotObserved, requireReadyInput(snapshot));
    snapshot.shell.prompt_ready = true;
    try requireReadyInput(snapshot);
}
/// Non-secret immutable/monotonic facts persisted beside the execution's
/// original journal key. Native-written never means foreground-consumed.
pub const PublicReceipt = struct {
    execution_id: identity.ExecutionId,
    command_hash: [32]u8,
    completion_source: CompletionSource = .unknown,
    input_receipt: ?InputReceipt = null,
    input_fence: u64,
    input_epoch: u64,
    accepted_sequence: u64 = 0,
    submit_sequence: u64 = 0,
    submit_ack_sequence: u64 = 0,
    submit_native_bytes: u64 = 0,
    native_wake_written: bool = false,
    recording_id: ?[32]u8 = null,
    recording_generation: u64 = 0,
    start: ?Boundary = null,
    end: ?Boundary = null,
    manifest_revision: u64 = 0,
    process: ?ProcessReceipt = null,
    recording_settled: bool = false,
    recording_failed: bool = false,
    sealed: bool = false,
    output_scope: OutputScope = .exact,
    output_attribution: OutputAttribution = .unverified,
    output_attribution_reason: ?[]const u8 = null,
    interval_saved: bool = false,
    local_released: bool = false,
    input_handed_off: bool = false,
    stop_requested: bool = false,
    remote_effect_unknown: bool = false,
    pub fn fromSnapshot(value: Snapshot) ?PublicReceipt {
        const id = value.execution_id orelse return null;
        if (value.execution_fence == 0) return null;
        return .{ .execution_id = id, .command_hash = value.command_hash, .completion_source = value.completion_source, .input_receipt = value.input_receipt, .input_fence = value.execution_fence, .input_epoch = value.execution_input_epoch, .accepted_sequence = value.accepted_sequence, .submit_sequence = value.submit_sequence, .submit_ack_sequence = value.submit_ack_sequence, .submit_native_bytes = value.submit_native_bytes, .native_wake_written = value.native_wake_written, .recording_id = value.recording_id, .recording_generation = value.recording_generation, .start = value.start, .end = value.end, .manifest_revision = value.manifest_revision, .process = value.process, .recording_settled = value.recording_settled, .recording_failed = value.recording_failed, .sealed = value.state == .sealed, .output_scope = value.output_scope, .output_attribution = value.output_attribution, .output_attribution_reason = value.output_attribution_reason, .interval_saved = value.interval_saved, .local_released = value.local_released, .input_handed_off = value.input_handed_off, .stop_requested = value.stop_requested, .remote_effect_unknown = value.remote_effect_unknown };
    }
    pub fn validate(self: PublicReceipt) !void {
        if (!self.execution_id.valid() or self.input_fence == 0) return error.InvalidExecutionReceipt;
        if (self.input_receipt) |receipt| {
            if (receipt.kind == .host_secret and receipt.stage == .written) return error.InvalidExecutionReceipt;
            if (receipt.input_sequence == 0 or receipt.wait_sequence == 0 or receipt.accepted_bytes > 4096 or ((receipt.kind == .enter or receipt.kind == .host_secret) and receipt.accepted_bytes != 0) or ((receipt.stage == .awaiting_host_secret or receipt.stage == .queued or receipt.stage == .cancelled_unsent) and receipt.accepted_bytes != 0)) return error.InvalidExecutionReceipt;
        }
        if (self.output_attribution_reason) |reason| if (reason.len > 96 or !std.unicode.utf8ValidateSlice(reason)) return error.InvalidExecutionReceipt;
        if (self.submit_native_bytes > 0 and (self.accepted_sequence == 0 or self.submit_sequence == 0)) return error.InvalidExecutionReceipt;
        if (self.native_wake_written and (self.submit_native_bytes == 0 or self.submit_ack_sequence == 0)) return error.InvalidExecutionReceipt;
        if (self.recording_id) |id| {
            var raw: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&raw, &id) catch return error.InvalidExecutionReceipt;
            if (self.recording_generation == 0) return error.InvalidExecutionReceipt;
        }
        if (self.end) |end| {
            const start = self.start orelse return error.InvalidExecutionReceipt;
            if (end.raw_offset < start.raw_offset or end.sequence <= start.sequence or end.event_sequence <= start.event_sequence) return error.InvalidExecutionReceipt;
        }
        if (self.sealed and (self.start == null or self.end == null or !self.recording_settled or self.recording_failed or !self.local_released or self.remote_effect_unknown or self.process == null or !self.process.?.foreground_finished or (self.process.?.background_jobs or self.process.?.background_jobs_unknown))) return error.InvalidExecutionReceipt;
        if (self.sealed and (self.completion_source == .shell_reported or self.output_scope != .exact or self.interval_saved)) return error.InvalidExecutionReceipt;
        if (self.interval_saved and (self.output_scope != .session_interval or self.sealed or self.accepted_sequence == 0 or self.submit_sequence == 0 or self.submit_native_bytes == 0 or self.start == null or self.end == null or self.recording_id == null or self.manifest_revision == 0 or !self.recording_settled or self.recording_failed or !self.local_released or self.remote_effect_unknown or self.process == null or !self.process.?.foreground_finished)) return error.InvalidExecutionReceipt;
        if (self.interval_saved and self.completion_source != .shell_reported and (self.submit_ack_sequence == 0 or !self.native_wake_written)) return error.InvalidExecutionReceipt;
    }
    pub fn validateTransition(self: PublicReceipt, prior: PublicReceipt) !void {
        try self.validate();
        if (prior.input_receipt) |old| {
            const next = self.input_receipt orelse return error.ExecutionReceiptRegression;
            if (next.input_sequence < old.input_sequence or (next.wait_sequence != stream_wait_sequence and old.wait_sequence != stream_wait_sequence and next.wait_sequence < old.wait_sequence)) return error.ExecutionReceiptRegression;
            if (next.input_sequence == old.input_sequence and (next.kind != old.kind or next.wait_sequence != old.wait_sequence or ((old.stage == .written or old.stage == .consumed or old.stage == .cancelled_unsent or old.stage == .outcome_unknown) and !std.meta.eql(next, old)))) return error.ExecutionReceiptRegression;
        }
        if (self.completion_source != prior.completion_source) return error.ExecutionReceiptRegression;
        if (self.output_scope != prior.output_scope or (prior.interval_saved and !self.interval_saved)) return error.ExecutionReceiptRegression;
        if (prior.output_attribution == .concurrent_observed and self.output_attribution != .concurrent_observed) return error.ExecutionReceiptRegression;
        if (prior.interval_saved and (self.output_attribution != prior.output_attribution or !sameReason(self.output_attribution_reason, prior.output_attribution_reason))) return error.ExecutionReceiptRegression;
        if (prior.input_handed_off and !self.input_handed_off) return error.ExecutionReceiptRegression;
        if (prior.stop_requested and !self.stop_requested) return error.ExecutionReceiptRegression;
        if (!self.execution_id.eql(prior.execution_id) or !std.mem.eql(u8, &self.command_hash, &prior.command_hash) or self.input_fence != prior.input_fence or self.input_epoch != prior.input_epoch or self.accepted_sequence < prior.accepted_sequence or self.submit_sequence < prior.submit_sequence or self.submit_ack_sequence < prior.submit_ack_sequence or self.submit_native_bytes < prior.submit_native_bytes or self.manifest_revision < prior.manifest_revision or (prior.native_wake_written and !self.native_wake_written) or (prior.recording_settled and !self.recording_settled) or (prior.recording_failed and !self.recording_failed) or (prior.sealed and !self.sealed) or (prior.local_released and !self.local_released) or (prior.remote_effect_unknown and !self.remote_effect_unknown)) return error.ExecutionReceiptRegression;
        if (prior.recording_id != null and (!std.meta.eql(prior.recording_id, self.recording_id) or prior.recording_generation != self.recording_generation)) return error.ExecutionReceiptRegression;
        if (prior.start != null and !std.meta.eql(prior.start, self.start)) return error.ExecutionReceiptRegression;
        if (prior.end != null and !std.meta.eql(prior.end, self.end)) return error.ExecutionReceiptRegression;
        if (prior.process != null and !std.meta.eql(prior.process, self.process)) return error.ExecutionReceiptRegression;
    }
};
pub fn effectStateFromReceipt(receipt: PublicReceipt) EffectState {
    const submitted = receipt.submit_native_bytes > 0 or receipt.submit_sequence > 0 or receipt.accepted_sequence > 0;
    if (!submitted) return .not_started;
    if (receipt.remote_effect_unknown) return .unknown;
    if (receipt.stop_requested) return .partial_possible;
    if (receipt.process) |process| if (process.signal != null or (process.exit_code != null and process.exit_code.? == 130)) return .partial_possible;
    return .executed;
}
fn sameReason(left: ?[]const u8, right: ?[]const u8) bool {
    if (left) |value| return if (right) |other| std.mem.eql(u8, value, other) else false;
    return right == null;
}
pub const Lease = struct {
    fence: u64 = 0,
    input_epoch: u64 = 0,
    holder: ?Grant = null,
    expires_at: i64 = 0,
    /// Native in-flight data must finish under its original bytes/receipt.
    draining: bool = false,
    pub fn acquire(self: *Lease, request: Request, now: i64) !Grant {
        if (self.holder != null or self.draining) return error.OperationBusy;
        if (request.expected_input_epoch != self.input_epoch) return error.InputConflict;
        if (!request.execution_id.valid() or !request.task_id.valid() or request.ownership_revision == 0) return error.InvalidIdentity;
        self.fence = try identity.advance(@max(@as(u64, 1), self.fence));
        const grant: Grant = .{ .execution_id = request.execution_id, .task_id = request.task_id, .fence = self.fence, .input_epoch = self.input_epoch, .ownership_revision = request.ownership_revision };
        self.holder = grant;
        self.expires_at = now + ttl_ms;
        return grant;
    }
    pub fn check(self: *const Lease, grant: Grant, now: i64) !void {
        const current = self.holder orelse return error.StaleFence;
        if (!std.meta.eql(current, grant) or now >= self.expires_at) return error.StaleFence;
    }
    pub fn renew(self: *Lease, grant: Grant, now: i64) !void {
        try self.check(grant, now);
        self.expires_at = now + ttl_ms;
    }
    pub fn revoke(self: *Lease, in_flight: bool) void {
        self.holder = null;
        self.fence +|= 1;
        self.input_epoch +|= 1;
        self.draining = in_flight;
        self.expires_at = 0;
    }
    pub fn ordinaryInput(self: *Lease) !void {
        if (self.holder != null or self.draining) return error.TerminalControlled;
        self.input_epoch = try identity.advance(@max(@as(u64, 1), self.input_epoch));
    }
};

test "input handoff receipt is monotonic without claiming foreground completion" {
    const id = identity.ExecutionId.generate();
    var snapshot: Snapshot = .{ .owner = .{ .session_id = @fromBackingInt(7), .generation = 2 }, .execution_id = id, .execution_fence = 4, .execution_input_epoch = 8, .state = .running, .local_released = false, .input_ready = false };
    const prior = PublicReceipt.fromSnapshot(snapshot).?;
    snapshot.input_handed_off = true;
    snapshot.local_released = true;
    snapshot.input_ready = true;
    const handed = PublicReceipt.fromSnapshot(snapshot).?;
    try handed.validateTransition(prior);
    try std.testing.expect(!handed.sealed and !handed.recording_settled and handed.process == null and !handed.remote_effect_unknown);
    var regressed = handed;
    regressed.input_handed_off = false;
    try std.testing.expectError(error.ExecutionReceiptRegression, regressed.validateTransition(handed));
}
test "observed interval receipt saves real foreground facts without exact output claims" {
    const id = identity.ExecutionId.generate();
    const recording = std.fmt.bytesToHex(identity.RecordingId.generate().bytes, .lower);
    const snapshot: Snapshot = .{ .owner = .{ .session_id = @fromBackingInt(7), .generation = 2 }, .execution_id = id, .execution_fence = 4, .execution_input_epoch = 8, .state = .interval_recorded, .command_accepted = true, .submit_sent = true, .accepted_sequence = 1, .submit_sequence = 2, .submit_ack_sequence = 3, .submit_native_bytes = 5, .native_wake_written = true, .start = .{ .raw_offset = 0, .sequence = 1, .event_sequence = 1 }, .end = .{ .raw_offset = 10, .sequence = 2, .event_sequence = 2 }, .recording_id = recording, .recording_generation = 1, .manifest_revision = 3, .process = .{ .exit_code = 7, .foreground_finished = true, .background_jobs_unknown = true }, .recording_settled = true, .output_scope = .session_interval, .output_attribution = .unverified, .output_attribution_reason = "OutputProcessIdentityUnknown", .interval_saved = true };
    const receipt = PublicReceipt.fromSnapshot(snapshot).?;
    try receipt.validate();
    try std.testing.expect(!receipt.sealed and receipt.interval_saved and !receipt.remote_effect_unknown);
    try std.testing.expectEqual(@as(?u8, 7), receipt.process.?.exit_code);
    var false_exact = receipt;
    false_exact.sealed = true;
    try std.testing.expectError(error.InvalidExecutionReceipt, false_exact.validate());
    var missing_end = receipt;
    missing_end.end = null;
    try std.testing.expectError(error.InvalidExecutionReceipt, missing_end.validate());
    var regressed = receipt;
    regressed.interval_saved = false;
    try std.testing.expectError(error.ExecutionReceiptRegression, regressed.validateTransition(receipt));
    regressed = receipt;
    regressed.output_attribution = .no_concurrent_owner_observed;
    try std.testing.expectError(error.ExecutionReceiptRegression, regressed.validateTransition(receipt));
}
test "shell reported intervals do not fabricate private acknowledgements" {
    const snapshot: Snapshot = .{
        .owner = .{ .session_id = @fromBackingInt(7) },
        .execution_id = identity.ExecutionId.generate(),
        .completion_source = .shell_reported,
        .execution_fence = 4,
        .state = .interval_recorded,
        .accepted_sequence = 1,
        .submit_sequence = 2,
        .submit_native_bytes = 5,
        .start = .{ .raw_offset = 0, .sequence = 1, .event_sequence = 1 },
        .end = .{ .raw_offset = 10, .sequence = 2, .event_sequence = 2 },
        .recording_id = std.fmt.bytesToHex(identity.RecordingId.generate().bytes, .lower),
        .recording_generation = 1,
        .manifest_revision = 3,
        .process = .{ .exit_code = 7, .foreground_finished = true, .background_jobs_unknown = true },
        .recording_settled = true,
        .output_scope = .session_interval,
        .interval_saved = true,
    };
    const receipt = PublicReceipt.fromSnapshot(snapshot).?;
    try receipt.validate();
    try std.testing.expectEqual(CompletionSource.shell_reported, receipt.completion_source);
    try std.testing.expect(!receipt.native_wake_written and receipt.submit_ack_sequence == 0);
    var invalid = receipt;
    invalid.completion_source = .private_protocol;
    try std.testing.expectError(error.InvalidExecutionReceipt, invalid.validate());
    invalid = receipt;
    invalid.submit_native_bytes = 0;
    try std.testing.expectError(error.InvalidExecutionReceipt, invalid.validate());
    invalid = receipt;
    invalid.end = null;
    try std.testing.expectError(error.InvalidExecutionReceipt, invalid.validate());
}
test "native written input is final and stream tokens are not reader sequences" {
    var receipt: PublicReceipt = .{
        .execution_id = identity.ExecutionId.generate(),
        .command_hash = @splat(0),
        .completion_source = .private_protocol,
        .input_fence = 1,
        .input_epoch = 0,
        .input_receipt = .{ .input_sequence = 1, .wait_sequence = stream_wait_sequence, .kind = .text, .stage = .written, .accepted_bytes = 3 },
    };
    try receipt.validate();
    var changed = receipt;
    changed.input_receipt.?.kind = .host_secret;
    changed.input_receipt.?.accepted_bytes = 0;
    try std.testing.expectError(error.InvalidExecutionReceipt, changed.validate());
    changed = receipt;
    changed.input_receipt.?.stage = .consumed;
    try std.testing.expectError(error.ExecutionReceiptRegression, changed.validateTransition(receipt));
    changed = receipt;
    changed.completion_source = .shell_reported;
    try std.testing.expectError(error.ExecutionReceiptRegression, changed.validateTransition(receipt));
    changed = receipt;
    changed.input_receipt = .{ .input_sequence = 2, .wait_sequence = 1, .kind = .text, .stage = .queued };
    try changed.validateTransition(receipt);
    receipt = changed;
    changed.input_receipt.?.stage = .consumed;
    changed.input_receipt.?.accepted_bytes = 3;
    try changed.validateTransition(receipt);
}
pub fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}
/// CRLF is the sole normalization. No unsafe byte is silently removed.
pub fn normalizeCommand(a: std.mem.Allocator, input: []const u8) ![]u8 {
    if (input.len > max_command * 2 or !std.unicode.utf8ValidateSlice(input)) return error.InvalidCommand;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var index: usize = 0;
    while (index < input.len) : (index += 1) {
        const byte = input[index];
        if (byte == '\r') {
            if (index + 1 >= input.len or input[index + 1] != '\n') return error.InvalidCommand;
            index += 1;
            try out.append(a, '\n');
        } else try out.append(a, byte);
    }
    try validateCommand(out.items);
    return out.toOwnedSlice(a);
}
pub fn validateCommand(bytes: []const u8) !void {
    if (bytes.len == 0 or bytes.len > max_command or !std.unicode.utf8ValidateSlice(bytes) or std.mem.trim(u8, bytes, " \t\n").len == 0) return error.InvalidCommand;
    var iterator = (try std.unicode.Utf8View.init(bytes)).iterator();
    while (iterator.nextCodepoint()) |cp| if ((cp < 32 and cp != 9 and cp != 10) or cp == 127 or (cp >= 128 and cp <= 159)) return error.InvalidCommand;
}
pub fn validateInput(bytes: []const u8) !void {
    if (bytes.len == 0 or bytes.len > 4096 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidInput;
    var iterator = (try std.unicode.Utf8View.init(bytes)).iterator();
    while (iterator.nextCodepoint()) |cp| if (cp < 32 or cp == 127 or (cp >= 128 and cp <= 159)) return error.InvalidInput;
}
test "command normalization rejects controls without silent deletion" {
    const a = std.testing.allocator;
    const normalized = try normalizeCommand(a, "printf 中文\r\ntrue");
    defer a.free(normalized);
    try std.testing.expectEqualStrings("printf 中文\ntrue", normalized);
    for ([_][]const u8{ " \n", "echo\rfalse", "echo\x1b[0m", "echo\x7f", "echo\xc2\x85", "echo\x00" }) |bad| try std.testing.expectError(error.InvalidCommand, normalizeCommand(a, bad));
    for ([_][]const u8{ "x\n", "x\t", "x\r", "x\x1b", "x\xc2\x85" }) |bad| try std.testing.expectError(error.InvalidInput, validateInput(bad));
}
test "lease expiry revoke and epochs never authorize an old producer" {
    var lease: Lease = .{};
    const request: Request = .{ .execution_id = .{ .bytes = @splat(1) }, .task_id = .{ .bytes = @splat(2) }, .expected_input_epoch = 0, .ownership_revision = 1, .command = "true", .command_hash = digest("true") };
    const grant = try lease.acquire(request, 100);
    try std.testing.expectError(error.TerminalControlled, lease.ordinaryInput());
    try lease.check(grant, 100 + ttl_ms - 1);
    try std.testing.expectError(error.StaleFence, lease.check(grant, 100 + ttl_ms));
    lease.revoke(true);
    try std.testing.expectError(error.TerminalControlled, lease.ordinaryInput());
    lease.draining = false;
    try lease.ordinaryInput();
    try std.testing.expectError(error.StaleFence, lease.check(grant, 200));
    try std.testing.expectError(error.InputConflict, lease.acquire(request, 200));
}

test "command normalization accepts complete heredoc text unchanged" {
    const text = "cat <<'EOF'\nhello\nEOF";
    const normalized = try normalizeCommand(std.testing.allocator, text);
    defer std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings(text, normalized);
}
