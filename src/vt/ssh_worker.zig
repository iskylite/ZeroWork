const std = @import("std");
const Session = @import("../proto/ssh/session.zig").Session;
const Library = @import("../proto/ssh/session.zig").Library;
const Options = @import("../proto/ssh/session.zig").Options;
const JumpRoute = @import("../proto/ssh/jump_transport.zig").Route;
const VtAdapter = @import("ghostty_adapter.zig").Adapter;
const TextSlot = @import("text_slot.zig").TextSlot;
const InputQueue = @import("input_queue.zig").InputQueue;
const WorkerIo = @import("worker_io.zig").WorkerIo;
const PtyTransfer = @import("../transfer/pty_channel.zig");
const WorkerLoop = @import("worker_loop.zig").Loop;
const Reconnect = @import("reconnect.zig").Machine;
const replay_mod = @import("reconnect_replay.zig");
const Replay = replay_mod.Replay;
const Timeline = @import("timeline.zig").Timeline;
const realtime = @import("../platform/realtime.zig");
const CheckpointController = @import("checkpoint_controller.zig").Controller;
const SshExecBridge = @import("../proto/ssh/exec_bridge.zig").SshExecBridge;
const SharedTransfer = @import("../proto/ssh/shared_transfer_service.zig").Service;
const identity = @import("../host/identity.zig");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;
const manifest = @import("recording_manifest.zig");
const Bootstrap = @import("../proto/ssh/bootstrap.zig");
const ExecutionProtocol = @import("../local/execution.zig");
const ShellExecution = @import("ssh_shell_execution.zig");
const ShellIntegration = @import("shell_integration.zig");
const ExecutionRecording = @import("ssh_execution_recording.zig").Recording;
const Execution = ExecutionProtocol.execution;
const Channel = @import("../proto/ssh/channel.zig").Channel;
const ForwardService = @import("../proto/ssh/forward_service.zig").Service;

pub const RuntimeOptions = struct {
    /// Run the reviewed, in-memory shell hooks for each fresh shell generation.
    /// Hosts whose login rc owns the terminal can disable this independently.
    auto_shell_integration: bool = true,
    /// Borrowed only for owned-session construction; requires an exact Permit.
    bootstrap: ?*const Bootstrap.Plan = null,
    scrollback: ?u32 = null,
    timeline_max_events: usize = 4096,
    timeline_max_bytes: usize = 64 * 1024 * 1024,
    reconnect_max: u8 = 5,
    auto_reconnect: bool = true,
    buffer_input: bool = true,
    reconnect_backoff: [5]u8 = .{ 1, 2, 4, 8, 16 },
    connect_timeout_ms: u32 = 15_000,
    keepalive_sec: u16 = 30,
    compression: bool = false,
    /// Plain shell commands to inject once the interactive shell is opened.
    /// Each non-empty entry is sent in order with one LF terminator.  This is
    /// deliberately a one-way command list; expect/send pairs are not parsed
    /// or inferred here.
    startup_commands: []const []const u8 = &.{},
    initial_input: []const u8 = "",
    /// Production runtimes wait for the host's actual pane attachment receipt.
    wait_for_attachment: bool = false,
    /// Owned by SessionRuntime and valid through every worker reconnect.
    jump_options: []const Options = &.{},
    shared_connection: ?@import("../host/runtime_service.zig").SharedLease = null,
};

pub const current_directory_command = " printf '\\033]7;\\007\\033]7;file://localhost%s\\007' \"$(printf '%s' \"$PWD\" | sed 's/%/%25/g;s/ /%20/g')\"\n";

const startup_input_limit: usize = 64 * 1024;
const startup_prompt_timeout_ms = 5000;

// End offsets preserve configuration-item boundaries, including multiline text.
fn startupCommandEnds(allocator: std.mem.Allocator, commands: []const []const u8) ![]usize {
    var ends: std.ArrayList(usize) = .empty;
    errdefer ends.deinit(allocator);
    var end: usize = 0;
    for (commands) |command| {
        if (command.len == 0) continue;
        end += command.len + 1; // encodeStartupInput has already checked the limit.
        try ends.append(allocator, end);
    }
    return ends.toOwnedSlice(allocator);
}

const StartupCursor = struct {
    next: usize = 0,
    offset: usize = 0,
    prompt_after: ?u64 = null,
    deadline_ms: ?i64 = null,
    shell: ?struct { id: ?[32]u8, revision: u64 } = null,
};

/// Encode the declarative startup command list for the PTY input queue.
/// Commands remain shell text (quoting, pipes, etc. are intentional); the
/// only framing added by ZeroWork is one newline per non-empty command.
pub fn encodeStartupCommands(allocator: std.mem.Allocator, commands: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (commands) |command| {
        if (command.len == 0) continue;
        const with_newline = std.math.add(usize, command.len, 1) catch return error.StartupCommandsTooLarge;
        total = std.math.add(usize, total, with_newline) catch return error.StartupCommandsTooLarge;
        if (total > startup_input_limit) return error.StartupCommandsTooLarge;
    }
    if (total == 0) return allocator.dupe(u8, "");
    const bytes = try allocator.alloc(u8, total);
    errdefer allocator.free(bytes);
    var offset: usize = 0;
    for (commands) |command| {
        if (command.len == 0) continue;
        @memcpy(bytes[offset .. offset + command.len], command);
        offset += command.len;
        bytes[offset] = '\n';
        offset += 1;
    }
    return bytes;
}

fn encodeStartupInput(allocator: std.mem.Allocator, commands: []const []const u8, initial_input: []const u8) ![]u8 {
    const commands_input = try encodeStartupCommands(allocator, commands);
    defer allocator.free(commands_input);
    const total = std.math.add(usize, commands_input.len, initial_input.len) catch return error.StartupCommandsTooLarge;
    if (total > startup_input_limit) return error.StartupCommandsTooLarge;
    const bytes = try allocator.alloc(u8, total);
    @memcpy(bytes[0..commands_input.len], commands_input);
    @memcpy(bytes[commands_input.len..], initial_input);
    return bytes;
}

/// Owns the concrete single-hop SSH → VT → UI worker resources.
pub const SshWorker = struct {
    allocator: std.mem.Allocator,
    execution_mutex: UnfairMutex = .unlocked,
    execution: ?ExecutionProtocol.Bridge = null,
    shell_execution: ?ShellExecution.Bridge = null,
    shell_attach_active: bool = false,
    shell_attach_evidence: ?struct {
        observed: Execution.ShellAttachment,
        operation: ?@import("../host/operation.zig").OperationKey,
        // Admission revokes the old lease itself; fence subsequent changes.
        input_epoch: u64,
        raw_received: u64,
    } = null,
    shell_switch: @import("shell_switch.zig").Notice = .{},
    execution_control: ?Channel = null,
    execution_control_closing: bool = false,
    execution_nonce: [64]u8 = undefined,
    execution_deployment: ?Bootstrap.Deployment = null,
    execution_recording: ?ExecutionRecording = null,
    execution_wake: [1]u8 = .{0},
    execution_hello_deadline: i64 = 0,
    execution_output_error: ?[]const u8 = null,
    cwd_capture: @import("cwd_capture.zig").Capture = .{},
    wakeup: @import("../platform/wakeup.zig").Wakeup,
    library: *const Library,
    options: Options,
    session: Session,
    detected_os: std.atomic.Value(@import("../proto/ssh/remote_os.zig").Kind),
    os_probe_finished: std.atomic.Value(bool),
    os_probe: ?@import("../ai/execbridge.zig").ExecHandle = null,
    exec_bridge: SshExecBridge,
    shared_transfer: ?*SharedTransfer = null,
    // Facades stay at stable addresses across the actual Session/Route moves.
    // Native calls run only in this Worker or the selected upstream Relay.
    forward_services: [9]?*ForwardService = @splat(null),
    forward_count: usize = 0,
    jump_route: ?*JumpRoute = null,
    jump_options: []const Options = &.{},
    vt: VtAdapter,
    text: TextSlot,
    input: InputQueue,
    read_buffer: []u8,
    write_buffer: []u8,
    io: WorkerIo,
    pty_transfer: PtyTransfer.Channel = .{},
    loop: WorkerLoop,
    loop_active: bool = true,
    reconnect: Reconnect,
    replay: Replay,
    timeline: Timeline,
    /// Immutable cast header geometry; options may change on reconnect.
    recording_id: identity.RecordingId = .{},
    archive_key: identity.ArchiveKey = .{},
    recording_generations: std.ArrayList(manifest.Generation) = .empty,
    recording_generation_failed: bool = false,
    recording_initial_cols: u16 = 80,
    recording_initial_rows: u16 = 24,
    reconnect_backoff: [5]u8,
    auto_reconnect: bool,
    buffer_input: bool,
    startup_input: []u8,
    startup_commands_input_len: usize = 0,
    startup_command_ends: []usize = &.{},
    startup_cursor: StartupCursor = .{},
    shell_initializer_chunks: []const []u8 = &.{},
    shell_initializer_index: usize = 0,
    shell_initializer_expected: ?u64 = null,
    shell_initializer_deadline: i64 = 0,
    shell_initializer_started: i64 = 0,
    shell_initializer_failed: bool = false,
    auto_shell_integration: bool = true,
    /// Mirroring/launch input belongs to the original attach; configured host
    /// commands run once in every newly connected shell.
    initial_input_allowed: bool = true,
    ai_registered_execution: ?identity.ExecutionId = null,
    startup_pending: std.atomic.Value(bool) = .init(false),
    presentation_attached: std.atomic.Value(bool) = .init(true),
    startup_end_index: ?usize = null,
    shell_opened_ns: i128 = 0,
    /// UI→worker PTY resize request. UI thread stores (dims, seq); the worker
    /// applies the latest request on its next step. Low 16 bits = cols,
    /// high 16 = rows.
    pending_scrollback_limit: std.atomic.Value(u64) = .init(0),
    resize_dims: std.atomic.Value(u32) = .init(0),
    resize_seq: std.atomic.Value(u32) = .init(0),
    applied_resize_seq: u32 = 0,
    search_row: std.atomic.Value(usize) = .init(0),
    search_seq: std.atomic.Value(u32) = .init(0),
    applied_search_seq: u32 = 0,
    keepalive_watch: @import("../proto/ssh/keepalive_watch.zig").Watch = .{},
    /// IO-owner only. An SSH CHANNEL_EOF is independent of transport loss.
    shell_eof_ns: ?i128 = null,
    shell_close_for_transfers: std.atomic.Value(bool) = .init(false),
    shell_exit_code: ?i32 = null,

    native_mutex: UnfairMutex = .unlocked,
    rebuilding: std.atomic.Value(bool) = .init(false),
    shared_connection: ?*@import("shared_ssh_connection.zig").Connection = null,
    shared_close_registered: bool = false,
    notification_incident: ?u64 = null,
    connection_lifetime: ?@import("shared_ssh_connection.zig").Lifetime = null,
    /// Creation policy; lending an independent transport does not change it.
    prefer_shared_reconnect: bool = false,

    pub fn transportFailed(self: *SshWorker) void {
        self.lockNative();
        defer self.unlockNative();
        if (self.shared_connection) |group| {
            group.broken = true;
            if (group.native.handle) |handle| @import("generated_ssh_session").zw_libssh2_session_abort_io(handle, group.native.socket_fd);
        }
    }

    pub fn reuseConnection(self: *SshWorker) !@import("../host/runtime_service.zig").SharedLease {
        if (self.execution != null) return error.BootstrapTransportOwned;
        // Reconnect can hold the worker guard across authentication. A menu
        // request must not block the UI waiting for that network operation.
        while (!self.native_mutex.tryLock()) {
            if (self.rebuilding.load(.acquire)) return error.WorkerBusy;
            var unused: [1]std.c.pollfd = undefined;
            _ = std.c.poll(&unused, 0, 1);
        }
        if (self.rebuilding.load(.acquire)) {
            self.native_mutex.unlock();
            return error.WorkerBusy;
        }
        if (self.shared_connection) |group| group.lock();
        defer self.unlockNative();
        if (!self.loop_active or self.session.state != .active or self.io.closed) return error.SessionNotActive;
        if (self.shared_connection) |group| return group.lease();
        if (self.session.channel_open != null or self.session.rtt != null) return error.WorkerBusy;
        const group = try self.allocator.create(@import("shared_ssh_connection.zig").Connection);
        errdefer self.allocator.destroy(group);
        var library = try Library.init();
        errdefer library.deinit();
        group.* = .{ .allocator = self.allocator, .library = library, .native = self.session, .route = self.jump_route, .on_release = self.connection_lifetime, .notification_id = @import("shared_ssh_connection.zig").reserveNotificationId() };
        self.notification_incident = group.notification_id;
        if (self.session.resource_ledger) |ledger| {
            group.ledger = try @import("../proto/ssh/session.zig").ResourceLedger.init(null, ledger.hop_count);
            try ledger.transferConnectionOwnership(&group.ledger.?);
            group.native.resource_ledger = &group.ledger.?;
            group.source_ledger = ledger;
            if (group.route) |route| route.resource_ledger = &group.ledger.?;
        }
        if (self.connection_lifetime) |value| value.retain(value.context);
        self.jump_route = null;
        for (self.forward_services[0 .. self.forward_count - 1], 0..) |service, i| group.upstream[i] = service;
        group.native.channel = null;
        group.native.sftp = null;
        group.native.rtt = null;
        group.native.channel_open = self.session.channel_open;
        self.session.channel_open = null;
        self.session.direct_opens = null;
        self.session.borrowed_transport = true;
        self.session.shared_gate = &group.native;
        // Transfer the held native guard together with the transport.
        while (!group.mutex.tryLock()) std.atomic.spinLoopHint();
        self.shared_connection = group;
        return group.lease();
    }
    fn lockNative(self: *SshWorker) void {
        self.native_mutex.lock();
        if (self.shared_connection) |group| group.lock();
    }
    fn unlockNative(self: *SshWorker) void {
        if (self.shared_connection) |group| group.unlock();
        self.native_mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator, library: *const Library, options: Options, runtime: RuntimeOptions) !*SshWorker {
        @import("shared_ssh_connection.zig").Connection.retryPending();
        const worker = try allocator.create(SshWorker);
        errdefer allocator.destroy(worker);
        if (runtime.bootstrap) |plan| {
            const owner = if (options.operation_key) |key| if (key.owner == .session) key.owner.session else return error.StaleBootstrapOwner else return error.StaleBootstrapOwner;
            try plan.validate(owner, executionNow());
            if (runtime.shared_connection == null and runtime.jump_options.len != 0) return error.BootstrapJumpTransportUnavailable;
            if (runtime.startup_commands.len != 0 or runtime.initial_input.len != 0) return error.BootstrapStartupInputConflict;
        }
        var session_options = options;
        if (runtime.bootstrap != null) session_options.open_shell = false;
        session_options.connect_timeout_ms = runtime.connect_timeout_ms;
        session_options.keepalive_sec = runtime.keepalive_sec;
        session_options.compression = runtime.compression;
        var route: ?*JumpRoute = null;
        const shared_group: ?*@import("shared_ssh_connection.zig").Connection = if (runtime.shared_connection) |lease| @ptrCast(@alignCast(lease.context)) else null;
        var session = if (shared_group) |group| if (runtime.bootstrap != null) try group.borrowBootstrap(session_options) else try group.openShell(session_options) else if (runtime.jump_options.len == 0) try Session.connect(library, session_options) else blk: {
            route = try JumpRoute.connect(allocator, library, runtime.jump_options);
            break :blk route.?.takeTarget();
        };
        errdefer if (route) |value| value.deinit();
        var deployment: ?Bootstrap.Deployment = null;
        var control: ?Channel = null;
        var failure_owner: ?*@import("shared_ssh_connection.zig").Connection.BootstrapFailure = if (runtime.bootstrap != null and shared_group != null) try allocator.create(@import("shared_ssh_connection.zig").Connection.BootstrapFailure) else null;
        defer if (failure_owner) |pending| allocator.destroy(pending);
        errdefer {
            if (shared_group) |group| group.lock();
            defer if (shared_group) |group| group.unlock();
            if (runtime.bootstrap != null) {
                if (shared_group) |group| {
                    group.adoptBootstrapFailure(failure_owner.?, &session, &control, &deployment);
                    failure_owner = null;
                } else {
                    const released = Bootstrap.closeResources(&session, &control, &deployment, session_options);
                    if (released != .released) session.recordResource(.bootstrap, .unknown);
                    closeSessionForRollback(&session);
                }
            } else if (shared_group) |group| group.rollbackShell(&session) else closeSessionForRollback(&session);
        }
        if (runtime.bootstrap) |plan| {
            deployment = .{ .directory = plan.directory };
            try deployment.?.install(plan, &session, session_options, if (shared_group) |group| .{ .context = group, .lock = bootstrapLock, .unlock = bootstrapUnlock } else null);
            const shell_command = try plan.command(allocator, false);
            defer allocator.free(shell_command);
            if (shared_group) |group| {
                const sftp = session.sftp;
                session = try group.openBootstrapShell(session_options, shell_command);
                session.sftp = sftp;
            } else {
                session.channel = try session.openBootstrap(shell_command, session_options.term, session_options);
                session.recordResource(.shell, .owned);
            }
            const control_command = try plan.command(allocator, true);
            defer allocator.free(control_command);
            control = if (shared_group) |group| try group.openBootstrapControl(session_options, control_command) else try session.openBootstrap(control_command, null, session_options);
            session.recordResource(.execution_control, .owned);
        }
        var vt = try VtAdapter.init(allocator, options.rows, options.cols);
        errdefer vt.destroy();
        vt.configureTerminalType(options.term);
        try vt.setScrollbackLimit(runtime.scrollback orelse 25000);
        // The UI consumes the text slot only; the dirty-page slot is an
        // optional FeedBridge feature and stays unwired here because nobody
        // consumes it. Wiring it without a consumer used to trip ConsumerBehind
        // into the reconnect path ("typing dies after a few echoes").
        var text = try TextSlot.init(allocator, TextSlot.default_capacity);
        errdefer text.deinit(allocator);
        var wakeup = try @import("../platform/wakeup.zig").Wakeup.init();
        errdefer wakeup.deinit();
        var input = try InputQueue.init(allocator, 64 * 1024);
        errdefer input.deinit(allocator);
        const read_buffer = try allocator.alloc(u8, 32 * 1024);
        errdefer allocator.free(read_buffer);
        const write_buffer = try allocator.alloc(u8, 32 * 1024);
        errdefer allocator.free(write_buffer);
        var timeline = try Timeline.init(allocator, runtime.timeline_max_events, runtime.timeline_max_bytes);
        errdefer timeline.deinit();
        const startup_input = try encodeStartupInput(allocator, runtime.startup_commands, runtime.initial_input);
        errdefer allocator.free(startup_input);
        const startup_command_ends = try startupCommandEnds(allocator, runtime.startup_commands);
        errdefer allocator.free(startup_command_ends);
        const initializer_nonce = std.fmt.bytesToHex(identity.ExecutionId.generate().bytes, .lower);
        const initializer_chunks: []const []u8 = if (runtime.bootstrap == null and runtime.auto_shell_integration) try ShellIntegration.initializerChunks(allocator, &initializer_nonce) else &.{};
        errdefer {
            for (initializer_chunks) |chunk| allocator.free(chunk);
            if (initializer_chunks.len != 0) allocator.free(initializer_chunks);
        }
        worker.* = undefined;
        worker.allocator = allocator;
        worker.native_mutex = .unlocked;
        worker.execution_mutex = .unlocked;
        worker.execution = null;
        worker.shell_execution = null;
        worker.shell_attach_active = false;
        worker.shell_attach_evidence = null;
        worker.shell_switch = .{};
        worker.shell_initializer_chunks = &.{};
        worker.shell_initializer_index = 0;
        worker.shell_initializer_expected = null;
        worker.shell_initializer_deadline = 0;
        worker.shell_initializer_started = 0;
        worker.shell_initializer_failed = false;
        worker.auto_shell_integration = runtime.auto_shell_integration;
        worker.initial_input_allowed = true;
        worker.ai_registered_execution = null;
        worker.execution_control = control;
        worker.execution_control_closing = false;
        worker.execution_recording = null;
        worker.execution_deployment = deployment;
        worker.execution_wake = .{0};
        worker.execution_hello_deadline = executionNow() + 5000;
        worker.execution_output_error = null;
        if (runtime.bootstrap) |plan| {
            worker.execution_nonce = plan.nonce;
            worker.execution = ExecutionProtocol.Bridge.initTransport(allocator, plan.owner, .{ .context = worker, .nonce = &worker.execution_nonce, .read = executionRead, .write = executionWrite, .close = executionClose });
        }
        if (runtime.bootstrap == null) {
            const shell_owner: identity.SessionHandle = if (options.operation_key) |key| if (key.owner == .session) key.owner.session else .{ .session_id = @fromBackingInt(0) } else .{ .session_id = @fromBackingInt(0) };
            worker.shell_execution = ShellExecution.Bridge.init(allocator, shell_owner);
            worker.shell_execution.?.initialization_nonce = initializer_nonce;
        }
        worker.rebuilding = .init(false);
        worker.shared_connection = shared_group;
        worker.shared_close_registered = false;
        worker.notification_incident = if (shared_group) |group| if (group.notification_id != 0) group.notification_id else null else null;
        worker.prefer_shared_reconnect = shared_group != null;
        worker.connection_lifetime = null;
        const retained_lease = if (runtime.shared_connection) |lease| lease.retain() else null;
        errdefer if (retained_lease) |lease| lease.release();
        worker.library = library;
        worker.options = session_options;
        worker.keepalive_watch = .{};
        worker.shell_eof_ns = null;
        worker.shell_close_for_transfers = .init(false);
        worker.shell_exit_code = null;
        worker.session = session;
        worker.exec_bridge = SshExecBridge.init(&worker.session, allocator);
        worker.detected_os = .init(.unknown);
        worker.os_probe = null;
        worker.os_probe_finished = .init(false);
        worker.shared_transfer = try SharedTransfer.init(allocator, &worker.session);
        errdefer worker.shared_transfer.?.deinitLocal() catch {};
        worker.forward_services = @splat(null);
        worker.forward_count = if (runtime.jump_options.len == 0) 1 else runtime.jump_options.len;
        errdefer for (worker.forward_services[0..worker.forward_count]) |service| if (service) |value| value.deinitLocal() catch {};
        for (worker.forward_services[0..worker.forward_count]) |*service| service.* = try ForwardService.init(allocator, session_options.operation_key);
        worker.jump_route = route;
        worker.jump_options = runtime.jump_options;
        // Reader/writer contexts must point at the stored Session, not the
        // init-local copy (their ctx is &session.channel, stack-dangling otherwise).
        const reader = try worker.session.reader();
        const writer = try worker.session.writer();
        worker.vt = vt;
        worker.vt.configureCwdTracking();
        worker.text = text;
        worker.input = input;
        worker.wakeup = wakeup;
        worker.input.wakeup = &worker.wakeup;
        worker.text.producer_wakeup = &worker.wakeup;
        worker.exec_bridge.wakeup = &worker.wakeup;
        if (worker.shared_transfer) |shared| shared.wakeup = &worker.wakeup;
        worker.read_buffer = read_buffer;
        worker.write_buffer = write_buffer;
        worker.timeline = timeline;
        worker.recording_id = identity.RecordingId.generate();
        worker.archive_key = identity.ArchiveKey.generate();
        worker.recording_generations = .empty;
        worker.recording_generation_failed = false;
        const recording_owner: identity.SessionHandle = if (options.operation_key) |key| if (key.owner == .session) key.owner.session else .{ .session_id = @fromBackingInt(0), .generation = 0 } else .{ .session_id = @fromBackingInt(0), .generation = 0 };
        worker.recording_generations.append(allocator, .{ .session_id = @backingInt(recording_owner.session_id), .session_generation = recording_owner.generation, .initial_cols = options.cols, .initial_rows = options.rows, .receive_time_origin = realtime.milliseconds(undefined), .raw_offset_start = 0, .event_sequence_start = 1 }) catch {
            worker.recording_generation_failed = true;
        };
        worker.recording_initial_cols = options.cols;
        worker.recording_initial_rows = options.rows;
        worker.vt.setCommandObserver(.{ .context = worker, .changed = commandObserved });
        worker.startup_input = startup_input;
        worker.startup_commands_input_len = startup_input.len - runtime.initial_input.len;
        worker.startup_command_ends = startup_command_ends;
        worker.startup_cursor = .{};
        worker.shell_initializer_chunks = initializer_chunks;
        worker.startup_pending = .init(runtime.wait_for_attachment or startup_input.len != 0 or initializer_chunks.len != 0);
        if (startup_input.len == 0) {
            if (worker.startup_pending.load(.acquire)) {
                worker.vt.setQuietHold(true, 10_000);
            } else {
                worker.vt.armQuietWindow(1_500);
            }
        }
        worker.presentation_attached = .init(!runtime.wait_for_attachment);
        worker.pending_scrollback_limit = .init(0);
        worker.resize_dims = .init(0);
        worker.resize_seq = .init(0);
        worker.applied_resize_seq = 0;
        worker.search_row = .init(0);
        worker.search_seq = .init(0);
        worker.applied_search_seq = 0;
        worker.startup_end_index = null;
        worker.shell_opened_ns = realtime.monotonicNs();
        worker.reconnect_backoff = runtime.reconnect_backoff;
        worker.auto_reconnect = runtime.auto_reconnect and runtime.bootstrap == null;
        worker.buffer_input = runtime.buffer_input and runtime.bootstrap == null;
        worker.cwd_capture = .{};
        worker.pty_transfer = .{};
        worker.io = .{
            .pty_transfer = &worker.pty_transfer,
            .output_filter = .{ .context = worker, .feed = captureDirectoryOutput, .finish = finishDirectoryOutput },
            .feed = .{ .engine = @import("engine.zig").VtEngine.from(VtAdapter, &worker.vt), .text_slot = &worker.text },
            .input = &worker.input,
            .reader = reader,
            .writer = writer,
            .read_buffer = worker.read_buffer,
            .write_buffer = worker.write_buffer,
            .timeline = &worker.timeline,
            .timestamp_ctx = worker,
            .timestamp_fn = realtime.milliseconds,
        };
        worker.loop = try WorkerLoop.init(try worker.session.socketFd(), worker.io.handler());
        errdefer worker.loop.deinit();
        try worker.loop.setWakeup(&worker.wakeup);
        worker.loop_active = true;
        worker.reconnect = try Reconnect.init(@max(runtime.reconnect_max, 1), &worker.reconnect_backoff);
        worker.replay = try Replay.init(allocator, 8192);
        worker.replay.configure(session_options.operation_key, runtime.buffer_input, !runtime.wait_for_attachment and startup_input.len == 0 and initializer_chunks.len == 0);
        errdefer worker.replay.deinit();
        try worker.loop.setInterest(.{ .read = true });
        // No relay can borrow facades until every fallible Worker allocation
        // succeeded. Failed initialization therefore cannot strand a facade.
        if (worker.jump_route) |value| value.bindForwards(worker.forward_services[0..worker.forward_count]);
        // Opening the shell channel is not the same as prompt readiness.
        // step waits for a 500ms quiet interval before injecting setup.
        // A separate bounded exec request shares the existing IO owner.
        worker.os_probe = worker.exec_bridge.diagnostic(@import("../proto/ssh/remote_os.zig").command, .{ .timeout_ms = 3000, .capture_cap = 8192 }) catch null;
        if (worker.os_probe == null) worker.os_probe_finished.store(true, .release);
        if (shared_group) |group| try group.bindUpstreamForwards(worker.forward_services[0..worker.forward_count], worker.session.connection_details);
        worker.requestInitialRtt();
        return worker;
    }

    // Queue only; the existing IO owner performs and publishes the sample.
    fn requestInitialRtt(self: *SshWorker) void {
        const store = self.session.connection_details orelse return;
        const key = self.session.resource_key orelse return;
        _ = store.request(key, self.session.resource_hop, 1500) catch return;
    }

    pub fn deinit(self: *SshWorker) void {
        const group = self.shared_connection;
        const closing_borrower = group != null and self.shared_close_registered;
        for (self.forward_services[0..self.forward_count]) |service| if (service) |value| value.requestClose();
        if (self.releaseConnection() != .released) {
            // An owner-driven Listener may still borrow this exact Session
            // and EAGAIN buffers. Pin the complete graph for cleanup retry.
            if (self.forward_count != 0) return;
            const ledger = self.options.resource_ledger orelse return;
            // Initializer rollback may need to free VT/queues while native
            // cleanup is still pending. Move only those native owners into the
            // original job's bounded ledger; never destroy their handles here.
            if (self.session.handle != null or self.session.socket_fd >= 0) {
                if (!ledger.retainFailure(&self.session)) return;
            }
            if (self.jump_route) |route| {
                if (!ledger.retainRoute(route)) return;
                self.jump_route = null;
            }
        }
        // releaseConnection either freed the parent native Session or moved
        // its complete native graph to the original attempt ledger above.
        if (self.shared_transfer) |shared| {
            shared.deinitLocal() catch return;
            self.shared_transfer = null;
        }
        for (self.forward_services[0..self.forward_count]) |service| if (service) |value| {
            if (group) |owner| {
                var shared_upstream = false;
                for (owner.upstream) |shared| if (shared == value) {
                    shared_upstream = true;
                    break;
                };
                if (shared_upstream) continue;
            }
            value.adoptIoAfterOwnerStopped();
            value.stepPaused() catch return;
            value.deinitLocal() catch return;
        };
        self.forward_count = 0;
        self.pty_transfer.deinit();
        if (self.execution) |*bridge| bridge.deinit();
        if (self.shell_execution) |*bridge| bridge.deinit();
        if (self.execution_recording) |*recording| recording.deinit();
        self.exec_bridge.deinitLocal();
        self.allocator.free(self.read_buffer);
        self.allocator.free(self.write_buffer);
        self.allocator.free(self.startup_input);
        self.allocator.free(self.startup_command_ends);
        for (self.shell_initializer_chunks) |chunk| self.allocator.free(chunk);
        if (self.shell_initializer_chunks.len != 0) self.allocator.free(self.shell_initializer_chunks);
        self.recording_generations.deinit(self.allocator);
        self.timeline.deinit();
        self.replay.deinit();
        self.input.deinit(self.allocator);
        self.wakeup.deinit();
        self.text.deinit(self.allocator);
        self.vt.destroy();
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
        if (group) |value| {
            if (closing_borrower) value.releaseClosedBorrower() else @import("shared_ssh_connection.zig").Connection.release(value);
        }
    }

    fn pollOsProbe(self: *SshWorker) void {
        const handle = self.os_probe orelse return;
        if (SshExecBridge.pollHandle(handle)) |result| {
            self.os_probe_finished.store(true, .release);
            if (result.status == .completed) {
                const kind = @import("../proto/ssh/remote_os.zig").parse(result.stdout);
                if (kind != .unknown) self.detected_os.store(kind, .release);
            }
            if ((self.exec_bridge.closeCall(handle) catch .awaiting) == .released) self.os_probe = null;
        }
    }

    pub fn requestScrollbackLimit(self: *SshWorker, limit: u32) void {
        self.pending_scrollback_limit.store(@as(u64, limit) + 1, .release);
        self.wakeup.notify();
    }
    pub fn applyPendingScrollbackLimit(self: *SshWorker) !void {
        const pending = self.pending_scrollback_limit.swap(0, .acq_rel);
        if (pending == 0) return;
        try self.vt.setScrollbackLimit(@intCast(pending - 1));
        self.io.feed.publishCurrentText(realtime.milliseconds(undefined));
    }

    pub fn step(self: *SshWorker, timeout_ms: u32) !void {
        if (self.shell_close_for_transfers.load(.acquire)) return self.stepWithoutShell(timeout_ms);
        if (self.text.projection_requested.swap(false, .acq_rel)) self.io.feed.republish_pending = true;
        try self.applyPendingScrollbackLimit();
        for (self.forward_services[0..self.forward_count]) |service| if (service) |value| if (value.parentCloseRequested()) return error.ForwardParentClosing;
        if (!self.loop_active) return error.WorkerStopped;
        if (self.io.closed) {
            self.lockNative();
            defer self.unlockNative();
            self.execution_mutex.lock();
            defer self.execution_mutex.unlock();
            self.stepExecution();
            if (self.shared_connection) |group| {
                if (group.broken) return error.SharedTransportLost;
                group.stepShellCleanup();
            }
            return self.finishShellStep();
        }
        const shared_pending = if (self.shared_transfer) |shared| shared.hasPending() else false;
        const forward_pending = if (self.targetForward()) |service| service.isActive() else false;
        const wait_ms = if (shared_pending or self.pty_transfer.active()) @min(timeout_ms, 1) else if (forward_pending or self.input.pending() != 0 or self.io.repliesPending()) @min(timeout_ms, 5) else if (self.exec_bridge.hasPending()) @min(timeout_ms, 10) else timeout_ms;
        // A bounded read can leave packets in libssh2 even when the socket is
        // empty. Yield through the rest of this step, but don't sleep before
        // the next batch; only would-block returns us to readiness waiting.
        try self.loop.wait(self.io.readTimeout(self.io.feed.publicationTimeout(wait_ms, realtime.milliseconds(undefined))));
        self.lockNative();
        defer self.unlockNative();
        if (self.shared_connection) |group| {
            if (group.broken) return error.SharedTransportLost;
            group.stepShellCleanup();
        }
        self.execution_mutex.lock();
        defer self.execution_mutex.unlock();
        self.loop.dispatchReady() catch |err| {
            // A readable event can consume protocol EOF before a writable
            // event from the same batch reports that the shell is closed.
            if (self.io.closed) {
                self.stepExecution();
                return self.finishShellStep();
            }
            self.reconnect.suspect(null);
            return err;
        };
        // UI-side backpressure retry: a text frame publication deferred while
        // the UI was a generation behind is retried here. This must never be
        // classified as a connection failure — only socket/VT errors are.
        self.publishPendingPresentation();
        // SSH flow-control deadlock breaker: probe the channel EVERY step.
        // libssh2's channel_read entry force-sends the receive-window adjust
        // the remote needs to keep sending, and the remote stops (and no
        // kqueue READ event ever fires) once its window runs dry — the last
        // successful read does NOT mean the window is healthy. A conditional
        // probe missed exactly that case: last read of the burst returned
        // data, flag stayed clear, output froze until a user keypress
        // happened to send a packet and wake the remote. One non-blocking
        // read per 50ms step costs ~1µs idle.
        try self.io.pollChannelRead();
        try self.io.pumpWrites();
        self.stepExecution();
        if (self.io.closed) return self.finishShellStep();
        try self.session.stepRtt(realtime.monotonicNs());
        try self.exec_bridge.step();
        self.pollOsProbe();
        if (self.shared_transfer) |shared| try shared.step();
        if (self.targetForward()) |service| try service.step(&self.session);
        try self.enqueueStartupIfReady(realtime.monotonicNs(), @max(self.shell_opened_ns, self.io.last_output_ns));
        self.stepKeepalive() catch |err| {
            @import("../platform/applog.zig").err(.ssh, "keepalive failed host={s}:{d}: {s}", .{ self.options.host, self.options.port, @errorName(err) });
            self.reconnect.suspect(null);
            return err;
        };
        self.io.diagBurstIfQuiet(realtime.milliseconds(undefined));
        // Apply the latest UI-requested PTY/grid resize (if any). Session
        // resize first: on transient libssh2 EAGAIN it fails and we simply
        // retry next step (applied_resize_seq not advanced). Only after the
        // remote accepted do we resize the local grid and republish a frame,
        // keeping remote wrap and local layout consistent.
        self.applyPendingResize() catch |err| {
            std.log.warn("[worker] pty resize deferred: {s}", .{@errorName(err)});
        };
        const search_seq = self.search_seq.load(.acquire);
        if (search_seq != self.applied_search_seq) {
            try self.vt.scrollToRow(self.search_row.load(.acquire));
            self.io.feed.publishCurrentText(realtime.milliseconds(undefined));
            self.applied_search_seq = search_seq;
        }
        // EAGAIN may mean remote channel-window exhaustion, even while the
        // TCP socket is writable. Suppress level-triggered WRITE spinning;
        // the bounded pending-input tick above retries after any sibling IO.
        if (self.presentation_attached.load(.acquire) and !self.startup_pending.load(.acquire)) {
            _ = self.replay.attached(&self.input, self.options.operation_key, replay_mod.InputMode.from(self.vt.snapshot().modes)) catch false;
        }
        _ = self.replay.snapshot(&self.input);
        const needs_write = self.input.pending() != 0 or self.io.repliesPending();
        const next_interest = @import("worker_interest.zig").Interest{ .read = true, .write = needs_write and !self.io.write_blocked };
        if (!std.meta.eql(self.loop.interest, next_interest)) {
            std.log.debug("[worker] interest change write={} pending={d}", .{ next_interest.write, self.input.pending() });
            try self.loop.setInterest(next_interest);
        }
    }

    pub fn requestShellCloseForTransfers(self: *SshWorker) void {
        if (self.shell_close_for_transfers.load(.acquire)) return;
        self.invalidateInput();
        self.presentation_attached.store(false, .release);
        self.shell_close_for_transfers.store(true, .release);
        self.wakeup.notify();
    }

    fn stepWithoutShell(self: *SshWorker, timeout_ms: u32) !void {
        self.pty_transfer.abort();
        const pending = if (self.shared_transfer) |shared| shared.hasPending() else false;
        if (!self.loop_active) return error.WorkerStopped;
        if (self.loop.interest.write) try self.loop.setInterest(.{ .read = true });
        try self.loop.wait(@min(timeout_ms, if (pending) @as(u32, 1) else 25));
        self.lockNative();
        defer self.unlockNative();
        if (self.shared_connection) |group| {
            if (group.broken) return error.SharedTransportLost;
            group.stepShellCleanup();
        }
        for (self.loop.ready_events[0..self.loop.ready_count]) |event| {
            if (event.ident == @as(usize, @intCast(self.wakeup.read_fd))) {
                self.wakeup.drain();
            } else if (event.flags & (std.c.EV.EOF | std.c.EV.ERROR) != 0) return error.TransferTransportClosed;
        }
        self.loop.ready_count = 0;
        if (self.session.channel) |*channel| {
            // libssh2 may still own an exact write buffer for this channel.
            // Settle that packet before closing, without starting future writes.
            if (try self.finishPendingShellWrite(channel) and self.finishPendingControlWrite()) switch (self.session.closeChannelReceipt(channel)) {
                .awaiting => {},
                .unknown => return error.ShellCloseUnknown,
                .released => {
                    self.settleReleasedShell();
                    @import("../platform/applog.zig").info(.ssh, "terminal channel released while transfers drain", .{});
                },
            };
        }
        if (self.session.channel == null and self.finishPendingControlWrite()) if (self.execution_control) |*channel| switch (self.session.closeChannelReceipt(channel)) {
            .awaiting => {},
            .unknown => return error.ExecutionControlCloseUnknown,
            .released => {
                self.execution_control = null;
                self.session.recordResource(.execution_control, .released);
                self.execution_mutex.lock();
                defer self.execution_mutex.unlock();
                if (self.execution) |*bridge| self.settleReleasedPrivateExecution(bridge);
            },
        };
        try self.session.stepRtt(realtime.monotonicNs());
        try self.exec_bridge.step();
        if (self.shared_transfer) |shared| try shared.step();
        if (self.targetForward()) |service| try service.step(&self.session);
        try self.stepKeepalive();
    }

    fn finishPendingShellWrite(self: *SshWorker, channel: *@import("../proto/ssh/channel.zig").Channel) !bool {
        const native = @import("generated_ssh_session");
        if (native.zw_libssh2_channel_write_pending(@ptrCast(channel.handle)) == 0) return true;
        self.execution_mutex.lock();
        defer self.execution_mutex.unlock();
        if (self.io.repliesPending()) {
            const count = try self.io.writer.write(self.io.reply_buffer[self.io.reply_offset..self.io.reply_len]);
            self.io.reply_offset += count;
            return count != 0;
        }
        if (self.io.transfer_write_len != 0) {
            if (try self.io.writer.write(self.io.write_buffer[0..self.io.transfer_write_len]) == 0) return false;
            self.io.transfer_write_len = 0;
            return true;
        }
        if (self.io.write_len != 0) {
            const count = try self.io.writer.write(self.io.write_buffer[0..self.io.write_len]);
            if (count == 0) return false;
            try self.input.consume(count);
            self.io.write_len = 0;
            if (self.shell_execution) |*bridge| bridge.written(&self.input, executionNow());
            return true;
        }
        if (self.execution) |*bridge| if (bridge.wake_pending) {
            if (try self.io.writer.write(&self.execution_wake) == 0) return false;
            bridge.wakeCompleted();
            return true;
        };
        return error.ShellWriteOwnerUnknown;
    }

    fn finishPendingControlWrite(self: *SshWorker) bool {
        const channel = if (self.execution_control) |*value| value else return true;
        const native = @import("generated_ssh_session");
        if (native.zw_libssh2_channel_write_pending(@ptrCast(channel.handle)) == 0) return true;
        self.execution_mutex.lock();
        defer self.execution_mutex.unlock();
        if (self.execution) |*bridge| bridge.writePending();
        return native.zw_libssh2_channel_write_pending(@ptrCast(channel.handle)) == 0;
    }

    fn settleReleasedShell(self: *SshWorker) void {
        self.execution_mutex.lock();
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| {
            bridge.flushInitializationEcho(.{ .context = self, .output = shellExecutionOutput, .boundary = shellExecutionBoundary, .semantic_context = shellSemanticContext }, executionNow());
            self.io.stream_offset = bridge.raw_received;
            bridge.channelReleased();
            self.settleShellFailure(bridge);
            for (bridge.contexts.items) |context| {
                context.channelReleased();
                self.settleShellFailure(context);
            }
        } else if (self.execution_control == null) {
            if (self.execution) |*bridge| self.settleReleasedPrivateExecution(bridge);
        }
        // The replay gate was invalidated before the owner entered this step.
        // Retire pending bytes only after settling what actually reached SSH.
        self.io.closed = true;
        self.io.write_len = 0;
        self.replay.disconnected(&self.input);
        self.startup_pending.store(false, .release);
    }

    fn settleReleasedPrivateExecution(self: *SshWorker, bridge: *ExecutionProtocol.Bridge) void {
        bridge.fail("SessionClosed", false);
        // Neither the control channel nor the terminal can complete a write.
        bridge.lease.draining = false;
        bridge.wake_pending = false;
        bridge.awaiting_submit_ack = false;
        bridge.snapshot.grant = null;
        bridge.snapshot.input_ready = false;
        bridge.snapshot.local_released = true;
        bridge.snapshot.interactive_execution = false;
        if (bridge.last_execution) |id| if (!bridge.snapshot.recording_settled) {
            if (self.execution_recording) |*rec| {
                const snapshot = bridge.snapshot;
                self.execution_mutex.unlock();
                const result = rec.abandon(id, snapshot, self.io.stream_offset);
                self.execution_mutex.lock();
                if (result) |revision| bridge.failureSettled(revision, false) else |_| bridge.failureSettled(rec.revision, true);
                bridge.snapshot.input_ready = false;
            } else bridge.failureSettled(bridge.snapshot.manifest_revision, true);
        };
        bridge.snapshot.revision +|= 1;
    }

    /// IO-owner only, including while the transport is ended or awaiting
    /// reconnect. Presentation updates do not require a live SSH socket.
    pub fn publishPendingPresentation(self: *SshWorker) void {
        if (self.text.projection_requested.swap(false, .acq_rel)) self.io.feed.republish_pending = true;
        if (self.io.feed.republish_pending) self.io.feed.publishCurrentText(realtime.milliseconds(undefined));
    }

    fn stepKeepalive(self: *SshWorker) !void {
        const native = @import("generated_ssh_session");
        const now = realtime.monotonicNs();
        const packets = native.zw_libssh2_session_received_packets(self.session.handle.?);
        if (try self.keepalive_watch.step(now, packets, self.options.keepalive_sec)) {
            const rc = native.zw_libssh2_session_send_keepalive(self.session.handle.?);
            if (rc != 0 and rc != -37) @import("../platform/applog.zig").err(.ssh, "keepalive send rc={d} detail={s}", .{ rc, std.mem.span(native.zw_libssh2_last_error(self.session.handle.?)) });
            try self.keepalive_watch.sent(now, rc, self.options.keepalive_sec);
        }
    }

    /// Preserve the final text frame, then allow a late exit-status packet
    /// during the ordinary nonblocking channel-close exchange. EOF itself is
    /// enough to end the shell; absent status stays unknown, never exit 0.
    fn finishShellStep(self: *SshWorker) !void {
        if (self.shell_eof_ns == null) {
            self.shell_eof_ns = realtime.monotonicNs();
            self.replay.ended(&self.input);
            self.startup_pending.store(false, .release);
            self.startup_end_index = null;
            self.presentation_attached.store(false, .release);
            self.reconnect.close();
        }
        if (self.io.feed.republish_pending) {
            self.io.feed.publishCurrentText(realtime.milliseconds(undefined));
            if (self.io.feed.republish_pending) return;
        }
        if (self.session.channel) |channel| {
            const native = @import("generated_ssh_channel");
            const close_result = native.zw_libssh2_channel_wait_closed_step(channel.handle);
            var status: c_int = 0;
            if (native.zw_libssh2_channel_exit_status_received(channel.handle, &status) == 1) self.shell_exit_code = status;
            if (close_result == 1 and realtime.monotonicNs() - self.shell_eof_ns.? < std.time.ns_per_s) return;
        }
        return error.ShellEnded;
    }

    /// UI-thread entry: requests a PTY/grid resize. The worker applies the
    /// latest request on its next step; stale requests are superseded.
    pub fn requestResize(self: *SshWorker, cols: u16, rows: u16) void {
        if (cols == 0 or rows == 0) return;
        const dims: u32 = @as(u32, cols) | (@as(u32, rows) << 16);
        self.resize_dims.store(dims, .release);
        _ = self.resize_seq.fetchAdd(1, .release);
        self.vt.armQuietWindow(800);
    }

    /// ServiceHost supplies the current real exec binding; this returns only
    /// the mailbox facade. Native execution stays in this worker's step loop.
    pub fn execService(self: *SshWorker, binding: @import("../host/session_host.zig").ServiceHandle) !@import("../ai/execbridge.zig").ExecBridge {
        try self.exec_bridge.bindService(binding);
        return self.exec_bridge.asBridge();
    }

    /// A transfer service over this exact original SSH Session. Submission
    /// performs no native IO; the existing worker step owns every SFTP call.
    pub fn transferService(self: *SshWorker, binding: @import("../host/session_host.zig").ServiceHandle) !*SharedTransfer {
        const shared = self.shared_transfer orelse return error.TransferServiceUnavailable;
        try shared.bindService(binding);
        return shared;
    }

    pub fn readonlyProvider(self: *SshWorker) !@import("../proto/ssh/shared_readonly_mailbox.zig").Provider {
        const shared = self.shared_transfer orelse return error.TransferServiceUnavailable;
        return shared.readonlyProvider();
    }

    /// UI receives only this memory-command/value-snapshot facade. The hop's
    /// Session, socket and Listener remain confined to its native IO owner.
    pub fn forwardService(self: *SshWorker, binding: @import("../host/session_host.zig").ServiceHandle, exit_index: ?usize) !*ForwardService {
        if (binding.kind != .forward or binding.resource_owner != .session or binding.origin_session == null or !binding.resource_owner.session.eql(binding.origin_session.?) or binding.binding_generation != binding.origin_session.?.generation or binding.binding_id == 0) return error.InvalidForwardAuthority;
        const index = exit_index orelse if (self.forward_count == 0) return error.ForwardServiceUnavailable else self.forward_count - 1;
        if (index >= self.forward_count) return error.InvalidForwardExit;
        const service = self.forward_services[index] orelse return error.ForwardServiceUnavailable;
        const original = service.snapshot().origin orelse return error.ForwardServiceUnavailable;
        if (original.owner != .session or !original.owner.session.eql(binding.origin_session.?)) return error.StaleForwardOrigin;
        return service;
    }

    fn targetForward(self: *SshWorker) ?*ForwardService {
        return if (self.forward_count == 0) null else self.forward_services[self.forward_count - 1];
    }
    /// Only after releaseConnection acknowledged every target/upstream native
    /// owner. The waiting worker then responds locally from retained ports.
    pub fn stepPausedForwards(self: *SshWorker) !void {
        for (self.forward_services[0..self.forward_count], 0..) |service, index| if (service) |value| {
            if (self.shared_connection) |group| if (index + 1 < self.forward_count and service == group.upstream[index]) continue;
            try value.stepPaused();
        };
    }

    /// Worker-thread: applies the pending resize (remote PTY first, then the
    /// local grid, then a fresh frame) or fails transiently for a retry.
    fn applyPendingResize(self: *SshWorker) !void {
        const seq = self.resize_seq.load(.acquire);
        if (seq == self.applied_resize_seq) return;
        const dims = self.resize_dims.load(.acquire);
        const cols: u16 = @truncate(dims);
        const rows: u16 = @truncate(dims >> 16);
        try self.session.resize(cols, rows);
        try @import("engine.zig").VtEngine.from(VtAdapter, &self.vt).resize(cols, rows);
        self.recordAppliedResize(cols, rows);
        self.io.feed.publishTextFrame(realtime.milliseconds(undefined));
        self.applied_resize_seq = seq;
        std.log.info("[worker] pty resize applied {d}x{d}", .{ cols, rows });
    }

    fn recordAppliedResize(self: *SshWorker, cols: u16, rows: u16) void {
        if (self.io.timeline) |timeline| timeline.appendResize(realtime.milliseconds(undefined), self.io.stream_offset, cols, rows) catch |err| {
            std.log.warn("[worker] recording resize dropped: {s}", .{@errorName(err)});
            // Later output would have the wrong geometry: retire this prefix.
            self.io.timeline = null;
        };
    }

    /// A controller-issued successor replaces only protocol resources. VT,
    /// output, recording and this IO owner stay with the original pane.
    pub fn rebuildForOperation(self: *SshWorker, previous: @import("../host/operation.zig").OperationKey, next: @import("../host/operation.zig").OperationKey) !void {
        return self.rebuildForOperationWithInitialization(previous, next, false);
    }
    pub fn rebuildForOperationWithInitialization(self: *SshWorker, previous: @import("../host/operation.zig").OperationKey, next: @import("../host/operation.zig").OperationKey, skip: bool) !void {
        return self.rebuildForOperationConfigured(previous, next, skip, null);
    }

    pub fn rebuildForOperationConfigured(self: *SshWorker, previous: @import("../host/operation.zig").OperationKey, next: @import("../host/operation.zig").OperationKey, skip: bool, configuration: ?@import("reconnect.zig").Configuration) !void {
        switch (self.releaseConnection()) {
            .released => {},
            .awaiting => return error.CleanupNotReleased,
            .unknown => return error.CleanupUnknown,
        }
        if (self.options.operation_key == null or !self.options.operation_key.?.eql(previous)) return error.StaleOperation;
        if (self.options.resource_ledger) |ledger| try ledger.beginAttempt(previous, next) else return error.MissingResourceLedger;
        self.options.operation_key = next;
        self.options.attempt_id = next.attempt_id orelse return error.InvalidOperation;
        try self.replay.authorize(previous, next);
        if (configuration) |value| try self.configureStartup(value);
        // A new shell is a new in-memory integration. Never reuse the old
        // owner's lease, partial ACK, parser or nonce after a reconnect.
        try self.resetShellInitialization(!skip and self.auto_shell_integration);
        const dims = self.resize_dims.load(.acquire);
        if (dims != 0) {
            self.options.cols = @truncate(dims);
            self.options.rows = @truncate(dims >> 16);
        }
        // Each attempt re-reads the real trust store. A previous attempt-only
        // acceptance never becomes persistent trust on a replacement socket.
        if (self.options.host_key_store) |store| try store.refresh();
        try self.rebuildReleasedTransport();
    }

    /// Compatibility entry cannot allocate an attempt or bypass the host gate.
    pub fn rebuildConnection(self: *SshWorker) !void {
        switch (self.releaseConnection()) {
            .released => return error.ReconnectAuthorizationRequired,
            .awaiting => return error.CleanupNotReleased,
            .unknown => return error.CleanupUnknown,
        }
    }

    fn detachSharedConnection(self: *SshWorker) void {
        if (self.shared_connection) |group| {
            for (self.forward_services[0 .. self.forward_count - 1], 0..) |*service, i| if (service.* == group.upstream[i]) {
                service.* = null;
            };
            self.shared_connection = null;
            @import("shared_ssh_connection.zig").Connection.release(group);
        }
    }

    fn rebuildReleasedTransport(self: *SshWorker) !void {
        if (self.execution != null) return error.BootstrapReconnectRequiresFreshAuthorization;
        // UI-side reuseConnection reads the owner under this guard. Keep it
        // stable while reconnect either retains or detaches that owner; the
        // group itself is locked only for bounded native work by openShell.
        self.rebuilding.store(true, .release);
        defer self.rebuilding.store(false, .release);
        self.native_mutex.lock();
        defer self.native_mutex.unlock();
        const reuse = if (self.shared_connection) |group| self.prefer_shared_reconnect and group.isReusable() else false;
        if (!reuse) {
            self.detachSharedConnection();
            self.notification_incident = null;
        }
        for (self.forward_services[0..self.forward_count], 0..) |*service, index| {
            if (service.*) |value| {
                if (reuse and index + 1 < self.forward_count) try value.prepareSharedReplacement(self.options.operation_key) else try value.prepareReplacement();
            } else service.* = try ForwardService.init(self.allocator, self.options.operation_key);
        }
        var route_options: [9]Options = undefined;
        if (self.jump_options.len > route_options.len) return error.InvalidJumpRoute;
        for (self.jump_options, 0..) |options, index| {
            route_options[index] = options;
            route_options[index].operation_key = self.options.operation_key;
            route_options[index].attempt_id = self.options.attempt_id;
            // Shared shell creation skips Route.connect, but every hop still
            // needs an endpoint owned by this successor's operation key.
            try route_options[index].prepareDetails();
            if (index + 1 == self.jump_options.len) {
                route_options[index].cols = self.options.cols;
                route_options[index].rows = self.options.rows;
            }
        }
        var replacement_route: ?*JumpRoute = null;
        var replacement = replacement: {
            if (reuse) {
                const group = self.shared_connection.?;
                if (group.openShell(self.options)) |shell| break :replacement shell else |err| {
                    // A transport can disappear after the availability check.
                    // Keep channel failures visible while a healthy parent exists.
                    if (group.isReusable()) return err;
                    self.detachSharedConnection();
                }
            }
            break :replacement if (self.jump_options.len == 0) try Session.connect(self.library, self.options) else blk: {
                replacement_route = try JumpRoute.connect(self.allocator, self.library, route_options[0..self.jump_options.len]);
                break :blk replacement_route.?.takeTarget();
            };
        };
        var replacement_installed = false;
        errdefer if (replacement_route) |route| route.deinit();
        errdefer {
            // The worker guard is already held by this rebuild.
            const group = self.shared_connection;
            if (group) |value| value.lock();
            defer if (group) |value| value.unlock();
            const failed = if (replacement_installed) &self.session else &replacement;
            if (group) |value| value.rollbackShell(failed) else closeSessionForRollback(failed);
        }
        var replacement_loop = try WorkerLoop.init(try replacement.socketFd(), self.io.handler());
        errdefer replacement_loop.deinit();
        try replacement_loop.setWakeup(&self.wakeup);
        try replacement_loop.setInterest(.{ .read = true });

        // Old calls remain terminal and are never replayed onto a replacement
        // transport. A fresh real host binding is required for new submissions.
        if (self.shared_transfer) |shared| try shared.prepareReplacement();
        try self.exec_bridge.transportReplaced(replacement);
        replacement_installed = true;
        if (self.os_probe) |old| _ = self.exec_bridge.closeCall(old) catch .unknown;
        self.os_probe = self.exec_bridge.diagnostic(@import("../proto/ssh/remote_os.zig").command, .{ .timeout_ms = 3000, .capture_cap = 8192 }) catch null;
        self.os_probe_finished.store(self.os_probe == null, .release);
        self.requestInitialRtt();
        if (self.shared_transfer) |shared| shared.transportReplaced();
        self.keepalive_watch = .{};
        self.jump_route = replacement_route;
        self.loop = replacement_loop;
        self.loop_active = true;
        self.resetRetainedTerminalForReconnect(try self.session.reader(), try self.session.writer());
        const recording_owner: identity.SessionHandle = if (self.options.operation_key) |key| if (key.owner == .session) key.owner.session else .{ .session_id = @fromBackingInt(0), .generation = 0 } else .{ .session_id = @fromBackingInt(0), .generation = 0 };
        if (self.recording_generations.items.len < 256) {
            self.recording_generations.append(self.allocator, .{ .recording_generation = self.recording_generations.items.len + 1, .session_id = @backingInt(recording_owner.session_id), .session_generation = recording_owner.generation, .initial_cols = self.options.cols, .initial_rows = self.options.rows, .receive_time_origin = realtime.milliseconds(undefined), .raw_offset_start = self.io.stream_offset, .event_sequence_start = self.timeline.next_event_sequence }) catch {
                self.recording_generation_failed = true;
            };
        } else self.recording_generation_failed = true;
        if (self.execution_recording) |*rec| rec.beginGeneration(self.recording_generations.items) catch |err| {
            self.recording_generation_failed = true;
            rec.failure = @errorName(err);
        };
        self.shell_eof_ns = null;
        self.shell_exit_code = null;
        self.shell_opened_ns = realtime.monotonicNs();
        self.io.last_output_ns = 0;
        self.applied_resize_seq = 0;
        if (self.jump_route) |value| value.bindForwards(self.forward_services[0..self.forward_count]);
        if (self.targetForward()) |service| {
            // Rebuild already holds the worker guard; only acquire the
            // connection guard here, without recursively locking the worker.
            const group = self.shared_connection;
            if (group) |value| value.lock();
            defer if (group) |value| value.unlock();
            if (group) |value| if (value.broken) return error.SharedTransportLost;
            try service.step(&self.session);
        }
        try self.resumeInputAfterReconnect();
        self.reconnect.connected();
        try self.loop.setInterest(.{ .read = true });
        // A failed shared open may have detached the old group and established
        // an independent transport. Bind only the owner actually retained.
        if (self.shared_connection) |group| try group.bindUpstreamForwards(self.forward_services[0..self.forward_count], self.session.connection_details);
    }

    fn resetRetainedTerminalForReconnect(self: *SshWorker, reader: @import("worker_io.zig").ChannelReader, writer: @import("channel_pump.zig").ChannelWriter) void {
        self.execution_mutex.lock();
        self.io.resetTransport(reader, writer);
        self.execution_mutex.unlock();
        self.vt.abandonCommands();
        self.vt.resetForReconnect();
        self.publishPendingPresentation();
    }

    /// Sole IO owner: unregister readiness, close target, then release each
    /// relay/tunnel/upstream hop. A nonterminal receipt preserves every owner.
    pub fn releaseConnection(self: *SshWorker) @import("../proto/ssh/session.zig").ReleaseReceipt {
        return self.releaseConnectionStep(false);
    }

    /// Terminal runtime close, after its IO thread joined. Reconnect release
    /// never enrolls a still-live borrower in whole-transport shutdown.
    pub fn releaseForClose(self: *SshWorker) @import("../proto/ssh/session.zig").ReleaseReceipt {
        self.pty_transfer.abort();
        return self.releaseConnectionStep(true);
    }

    fn releaseConnectionStep(self: *SshWorker, closing: bool) @import("../proto/ssh/session.zig").ReleaseReceipt {
        self.lockNative();
        defer self.unlockNative();
        if (closing and self.execution == null) if (self.shared_connection) |group| {
            if (!self.shared_close_registered) {
                group.closeBorrower();
                self.shared_close_registered = true;
            }
            if (!group.broken and group.allBorrowersClosing()) {
                @import("../platform/applog.zig").info(.ssh, "shared close abort transport incident={d} borrowers={d}", .{ group.notification_id, group.closing_refs });
                group.broken = true;
                if (group.native.handle) |handle| @import("generated_ssh_session").zw_libssh2_session_abort_io(handle, group.native.socket_fd);
            }
        };
        if (self.shell_execution != null) {
            self.execution_mutex.lock();
            self.shell_execution.?.flushInitializationEcho(.{ .context = self, .output = shellExecutionOutput, .boundary = shellExecutionBoundary, .semantic_context = shellSemanticContext }, executionNow());
            self.io.stream_offset = self.shell_execution.?.raw_received;
            self.shell_execution.?.fail("SessionClosed");
            self.settleShellFailure(&self.shell_execution.?);
            for (self.shell_execution.?.contexts.items) |context| {
                context.fail("SessionClosed");
                self.settleShellFailure(context);
            }
            self.execution_mutex.unlock();
        }
        if (self.execution != null) {
            self.execution_mutex.lock();
            defer self.execution_mutex.unlock();
            const bridge = &self.execution.?;
            bridge.fail("SessionClosed", false);
            if (bridge.last_execution) |id| if (!bridge.snapshot.recording_settled) {
                if (self.execution_recording) |*rec| {
                    const snapshot = bridge.snapshot;
                    self.execution_mutex.unlock();
                    const result = rec.abandon(id, snapshot, self.io.stream_offset);
                    self.execution_mutex.lock();
                    if (result) |revision| bridge.failureSettled(revision, false) else |_| bridge.failureSettled(rec.revision, true);
                } else bridge.failureSettled(bridge.snapshot.manifest_revision, true);
            };
            const released = Bootstrap.closeResources(&self.session, &self.execution_control, &self.execution_deployment, self.options);
            if (released != .released) return released;
            // Exact native channel release cancels every pending write. It
            // grants no completion receipt and does not invent a wake write.
            bridge.lease.draining = false;
            bridge.wake_pending = false;
            bridge.awaiting_submit_ack = false;
            bridge.snapshot.grant = null;
            bridge.snapshot.input_ready = true;
            bridge.snapshot.local_released = true;
            bridge.snapshot.interactive_execution = false;
            bridge.snapshot.revision +|= 1;
        }
        if (self.shared_connection) |group| if (group.broken) {
            // Only the last borrower (or when all borrowers are closing) may close
            // the shared socket_fd; sibling workers may still be waiting in kqueue
            // on it after shutdown(SHUT_RDWR) woke them.
            const native_receipt = if (group.allBorrowersClosing() or group.refs.load(.acquire) <= 1) group.releaseBroken() else .released;
            if (native_receipt != .released) return native_receipt;
            self.session.handle = null;
            self.session.channel = null;
            self.session.sftp = null;
            self.session.socket_fd = -1;
            self.session.state = .closed;
            self.session.rtt = null;
            self.session.recordResource(.shell, .released);
            self.session.recordResource(.rtt_channel, .released);
            if (self.session.connection_details) |store| if (self.session.resource_key) |key| for (0..self.session.resource_hop + 1) |hop| store.status(key, hop, .released);
            self.exec_bridge.sessionReleased() catch return .awaiting;
            if (self.shared_transfer) |shared| shared.sessionReleased() catch return .awaiting;
        };
        if (self.shared_connection) |group| {
            var waiting = false;
            for (self.forward_services[0 .. self.forward_count - 1], 0..) |service, index| if (service) |value| {
                if (service == group.upstream[index]) continue;
                if (value.relay_registered.load(.acquire)) {
                    value.relay_detach.store(true, .release);
                    waiting = true;
                } else value.adoptIoAfterOwnerStopped();
            };
            if (waiting) return .awaiting;
        }
        if (self.targetForward()) |service| {
            service.adoptIoAfterOwnerStopped();
            service.transportLost() catch return .unknown;
            if (self.session.borrowed_transport and self.session.handle != null) {
                const children = service.detachReceipt() catch return .unknown;
                if (children != .released) return children;
            }
        }
        self.exec_bridge.close();
        if (self.shared_transfer) |shared| {
            shared.transportLost();
            shared.adoptIoAfterOwnerStopped();
            shared.step() catch return .unknown;
        }
        // The only alternate caller is cleanup after WorkerThread.join. The
        // same mailbox/native graph is handed to that stopped owner's task.
        self.exec_bridge.adoptIoAfterOwnerStopped() catch return .awaiting;
        self.exec_bridge.step() catch return .unknown;
        if (self.loop_active) {
            self.loop.deinit();
            self.loop_active = false;
        }
        if (self.shared_connection != null) {
            const exec_receipt = self.exec_bridge.closeReceipt();
            if (exec_receipt != .released) return exec_receipt;
        }
        const target = self.session.closeReceipt();
        if (target != .released) return target;
        if (self.targetForward()) |service| service.sessionReleased() catch return .unknown;
        self.exec_bridge.sessionReleased() catch return .awaiting;
        if (self.shared_transfer) |shared| {
            shared.sessionReleased() catch return .awaiting;
            // Paused checkpoints keep their service alive until the host
            // explicitly exports them or cancels their original jobs.
            if (!shared.canReleaseParent()) return .awaiting;
        }
        if (self.shared_connection != null) return .released;
        if (self.options.resource_ledger) |ledger| {
            const pending = ledger.drainRetained();
            if (pending != .released and ledger.snapshot().retained_count != 0) return pending;
        }
        if (self.jump_route) |route| {
            const receipt = route.closeReceipt();
            if (receipt != .released) return receipt;
            route.deinit();
            self.jump_route = null;
        }
        if (self.options.resource_ledger) |ledger| {
            const resources = ledger.snapshot();
            if (!resources.released()) return if (resources.hasUnknown()) .unknown else .awaiting;
        }
        return .released;
    }

    fn closeSessionForRollback(session: *Session) void {
        if (session.closeReceipt() != .released) {
            if (session.resource_ledger) |ledger| _ = ledger.retainFailure(session);
        }
    }

    pub fn onReconnected(self: *SshWorker) !void {
        try self.rebuildConnection();
    }

    pub fn reconnectState(self: *const SshWorker) @import("reconnect.zig").State {
        return self.reconnect.currentState();
    }

    /// Free input-queue capacity in bytes. Atomic SPSC reads, safe to call
    /// from the UI thread (used by the large-paste pump).
    pub fn inputFreeCapacity(self: *const SshWorker) usize {
        return self.input.freeCapacity();
    }

    /// Binds a runtime-owned checkpoint controller before the worker thread starts.
    pub fn bindCheckpoint(self: *SshWorker, checkpoint: *CheckpointController) void {
        self.io.checkpoint = checkpoint;
    }

    /// Export uses the immutable starting grid followed by recorded resizes.
    pub fn exportTimeline(self: *SshWorker, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
        if (std.mem.endsWith(u8, path, ".cast"))
            try self.timeline.saveCast(io, dir, path, self.recording_initial_cols, self.recording_initial_rows)
        else
            try self.timeline.save(io, dir, path);
    }

    pub fn timelinePtr(self: *SshWorker) *Timeline {
        return &self.timeline;
    }

    pub fn textSlot(self: *SshWorker) *@import("text_slot.zig").TextSlot {
        return &self.text;
    }

    /// Copy selection from the worker-owned VT snapshot without exposing the adapter.
    pub fn searchText(self: *SshWorker, allocator: std.mem.Allocator) ![]u8 {
        return self.vt.searchText(allocator);
    }

    /// Copy the shell-reported cwd (OSC 7/9/1337) for UI/AI consumers.
    pub fn configureExecutionRecording(self: *SshWorker, io: std.Io, dir: std.Io.Dir, options: @import("ssh_recording_manifest.zig").Options) !void {
        if (self.execution == null and self.shell_execution == null) return;
        if (self.execution_recording != null) return error.RecordingAlreadyConfigured;
        self.execution_recording = try ExecutionRecording.init(self.allocator, io, dir, options);
    }
    pub fn executionSnapshot(self: *SshWorker) !Execution.Snapshot {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| {
            var snapshot = bridge.snapshot;
            snapshot.shell_switch = self.shell_switch;
            if (self.pty_transfer.active()) {
                snapshot.input_ready = false;
                snapshot.input_wait = null;
                snapshot.command_edit = .input_conflict;
            }
            if (self.execution_recording == null or self.execution_recording.?.failure != null) {
                snapshot.interactive_execution = false;
                snapshot.failure = if (self.execution_recording) |rec| rec.failure orelse "RecordingUnavailable" else "RecordingUnavailable";
            }
            if (self.startup_pending.load(.acquire) or self.input.pending() != 0 or self.io.write_len != 0) snapshot.input_ready = false;
            if (self.shell_initializer_failed or self.startup_pending.load(.acquire)) {
                snapshot.interactive_execution = false;
                snapshot.failure = if (self.shell_initializer_failed) (if (bridge.initialization_restored) "ShellInitializationFailed" else "ShellInitializationRecoveryUnknown") else "ShellIntegrationPending";
            }
            return snapshot;
        }
        const bridge = if (self.execution) |*value| value else return .{ .owner = if (self.options.operation_key) |key| key.owner.session else .{ .session_id = @fromBackingInt(0) }, .failure = "IntegrationUnavailable" };
        if (bridge.lease.holder != null and executionNow() >= bridge.lease.expires_at) bridge.fail("LeaseExpired", false);
        var snapshot = bridge.snapshot;
        if (self.execution_recording == null or self.execution_recording.?.failure != null) {
            snapshot.interactive_execution = false;
            if (bridge.last_execution == null) snapshot.state = .unavailable;
            snapshot.failure = if (self.execution_recording) |rec| rec.failure orelse "RecordingUnavailable" else "RecordingUnavailable";
        }
        return snapshot;
    }
    /// Observation-only exact lookup. An absent historical execution must not
    /// fall back to whichever execution currently owns the shell.
    pub fn observeExecution(self: *SshWorker, id: identity.ExecutionId) !Execution.Snapshot {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| return bridge.snapshotFor(id) orelse error.ExecutionNotFound;
        const snapshot = if (self.execution) |*bridge| bridge.snapshot else return error.ExecutionNotFound;
        if (snapshot.execution_id == null or !snapshot.execution_id.?.eql(id)) return error.ExecutionNotFound;
        return snapshot;
    }
    /// Retained parent observers survive child commands and layer returns.
    pub fn executionSnapshotFor(self: *SshWorker, id: identity.ExecutionId) !Execution.Snapshot {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| return bridge.snapshotFor(id) orelse bridge.snapshot;
        if (self.execution) |*bridge| return bridge.snapshot;
        return error.ExecutionNotFound;
    }
    /// Admit the helper under the same locks as native PTY IO and shell
    /// control. The caller has checked the provider's input sequence; check
    /// live output and ownership here, after any time spent in the picker.
    pub fn startPtyTransfer(self: *SshWorker, owner: identity.SessionHandle, handle: *PtyTransfer.Handle) !void {
        if (!self.native_mutex.tryLock()) return error.WorkerBusy;
        defer self.native_mutex.unlock();
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        const key = try self.replay.notificationKey();
        if (key.owner != .session or !key.owner.session.eql(owner)) return error.TransferTargetChanged;
        if (self.reconnect.currentState() != .connected or self.io.closed or !self.presentation_attached.load(.acquire) or self.rebuilding.load(.acquire)) return error.SessionNotWritable;
        const bridge = if (self.shell_execution) |*value| value else return error.UnsupportedShell;
        const shell = bridge.snapshot.shell;
        const nested = if (self.shell_switch.pending) self.shell_switch.kind == .ssh else shell.depth > 0;
        if (!bridge.snapshot.owner.eql(owner) or !nested) return error.TransferTargetChanged;
        if (bridge.active or bridge.lease.holder != null or bridge.lease.draining or self.pty_transfer.active()) return error.TerminalControlled;
        if (self.startup_pending.load(.acquire) or self.shell_attach_active or self.input.pending() != 0 or self.io.write_len != 0 or self.io.transfer_write_len != 0 or self.io.repliesPending() or
            self.cwd_capture.active or self.cwd_capture.requested.load(.acquire)) return error.InputConflict;
        const state = try self.vt.trySnapshot();
        if (state.output_sequence != handle.output_sequence) return error.TransferTargetChanged;
        const modes = state.modes;
        if (modes.alternate_screen or modes.keyboard_disabled or modes.mouse_tracking != .none or
            (!modes.bracketed_paste and (self.shell_switch.pending or shell.prompt_ready != true))) return error.UnsupportedInteraction;
        // Invalidate old prompt/AI observations once, without ever passing
        // helper commands or file bytes through ordinary input or replay.
        try bridge.ordinaryInput();
        try self.pty_transfer.start(handle);
        self.wakeup.notify();
    }

    /// Human recovery and AI tools share initialization. AI admission also
    /// fences the observed screen, input epoch and Shell under the same lock.
    pub fn attachCurrentShell(self: *SshWorker) !void {
        return self.attachShell(null);
    }
    pub fn attachShell(self: *SshWorker, expected: ?Execution.ShellAttachment) !void {
        if (!self.native_mutex.tryLock()) return error.WorkerBusy;
        defer self.native_mutex.unlock();
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        const bridge = if (self.shell_execution) |*value| value else return error.UnsupportedShell;
        if (self.pty_transfer.active()) return error.TerminalControlled;
        if (expected) |evidence| {
            if (!std.meta.eql(bridge.snapshot.shell.id, evidence.shell_id) or bridge.snapshot.shell.revision != evidence.shell_revision) return error.ShellContextChanged;
            if (bridge.snapshot.input_epoch != evidence.input_epoch or self.vt.snapshot().output_sequence != evidence.output_sequence) return error.ShellAttachmentStale;
            if (bridge.lease.holder) |grant| if (!grant.task_id.eql(evidence.task_id)) return error.TerminalBusy;
        }
        if (self.reconnect.currentState() != .connected or self.io.closed or !self.presentation_attached.load(.acquire)) return error.SessionNotWritable;
        if (self.startup_pending.load(.acquire) or self.shell_attach_active or self.input.pending() != 0 or self.io.write_len != 0 or self.io.repliesPending()) return error.InputConflict;
        const modes = self.vt.snapshot().modes;
        if (modes.alternate_screen or modes.mouse_tracking != .none or modes.application_cursor) return error.UnsupportedInteraction;
        const nonce = std.fmt.bytesToHex(identity.ExecutionId.generate().bytes, .lower);
        const chunks = try ShellIntegration.contextInitializerChunks(self.allocator, &nonce);
        errdefer {
            for (chunks) |chunk| self.allocator.free(chunk);
            self.allocator.free(chunks);
        }
        if (bridge.lease.holder) |grant| try bridge.revoke(grant, true, &self.input, false, executionNow());
        try bridge.expectContext(nonce, bridge.snapshot.shell.id);
        // Revoke only future AI input. Parent output observation remains live.
        bridge.lease.revoke(false);
        bridge.snapshot.grant = null;
        bridge.snapshot.local_released = true;
        bridge.snapshot.input_ready = false;
        bridge.initialization_nonce = nonce;
        bridge.initialization_expected = 0;
        bridge.initialization_ack = 0;
        bridge.initialization_ack_size = 0;
        bridge.initialization_restored = false;
        bridge.attach_failure = null;
        for (self.shell_initializer_chunks) |chunk| self.allocator.free(chunk);
        if (self.shell_initializer_chunks.len != 0) self.allocator.free(self.shell_initializer_chunks);
        self.shell_initializer_chunks = chunks;
        self.shell_initializer_index = 0;
        self.shell_initializer_expected = null;
        self.shell_initializer_deadline = 0;
        self.shell_initializer_started = 0;
        self.shell_initializer_failed = false;
        self.shell_attach_active = true;
        self.shell_attach_evidence = if (expected) |evidence| .{ .observed = evidence, .operation = self.options.operation_key, .input_epoch = bridge.lease.input_epoch, .raw_received = bridge.raw_received } else null;
        self.startup_pending.store(true, .release);
        self.wakeup.notify();
    }
    pub fn executionRequest(self: *SshWorker, request: Execution.Request) !void {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| {
            if (self.pty_transfer.active()) return error.TerminalControlled;
            if (self.shell_initializer_failed) return error.IntegrationUnavailable;
            if (self.execution_recording == null or self.execution_recording.?.failure != null or self.io.timeline == null) return error.RecordingUnavailable;
            if (self.reconnect.currentState() != .connected or self.io.closed or !self.presentation_attached.load(.acquire)) return error.SessionNotWritable;
            if (self.input.pending() != 0 or self.io.write_len != 0 or self.io.repliesPending() or self.startup_pending.load(.acquire)) return error.InputConflict;
            try bridge.begin(request, executionNow());
            self.wakeup.notify();
            return;
        }
        const bridge = if (self.execution) |*value| value else return error.IntegrationUnavailable;
        if (self.execution_recording == null or self.execution_recording.?.failure != null or self.io.timeline == null) return error.RecordingUnavailable;
        if (self.reconnect.currentState() != .connected or self.io.closed or !self.presentation_attached.load(.acquire)) return error.SessionNotWritable;
        if (self.input.pending() != 0 or self.io.write_len != 0 or self.io.repliesPending() or self.startup_pending.load(.acquire)) return error.InputConflict;
        try bridge.begin(request, executionNow());
        self.wakeup.notify();
    }
    pub fn executionRenew(self: *SshWorker, grant: Execution.Grant) !void {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| return bridge.renew(grant, executionNow());
        const bridge = if (self.execution) |*value| value else return error.IntegrationUnavailable;
        try bridge.renew(grant, executionNow());
    }
    pub fn executionRevoke(self: *SshWorker, grant: Execution.Grant, takeover: bool) !void {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| {
            try bridge.revoke(grant, takeover, &self.input, self.io.write_len != 0, executionNow());
            self.wakeup.notify();
            return;
        }
        const bridge = if (self.execution) |*value| value else return error.IntegrationUnavailable;
        // No guessed Ctrl-C injection: first BootstrapV1 supports precise input
        // handoff, but has not negotiated a foreground interrupt capability.
        if (!takeover and bridge.snapshot.submit_sent) return error.UnsupportedInteraction;
        try bridge.revoke(grant, takeover, executionNow());
        self.wakeup.notify();
    }
    pub fn readExecutionOutput(self: *SshWorker, id: identity.ExecutionId, allocator: std.mem.Allocator, cursor: u64, max_bytes: usize) !Execution.Output {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.shell_execution) |*bridge| return bridge.readOutput(id, allocator, cursor, max_bytes);
        const bridge = if (self.execution) |*value| value else return error.IntegrationUnavailable;
        return bridge.readOutput(id, allocator, cursor, max_bytes);
    }
    /// The caller keeps this short guard through admission of the same bytes.
    pub fn lockOrdinaryExecutionInput(self: *SshWorker) !bool {
        if (self.execution == null and self.shell_execution == null) return false;
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        errdefer self.execution_mutex.unlock();
        if (self.shell_execution != null and self.pty_transfer.active()) return error.TerminalControlled;
        if (self.shell_initializer_chunks.len != 0 and self.startup_pending.load(.acquire)) return error.TerminalControlled;
        if (self.shell_execution) |*bridge| try bridge.ordinaryInput() else try self.execution.?.ordinaryInput();
        return true;
    }
    fn stepExecution(self: *SshWorker) void {
        if (self.shell_execution != null) {
            self.stepShellExecution();
            return;
        }
        const bridge = if (self.execution) |*value| value else return;
        const now = executionNow();
        bridge.poll(0, now);
        if (!bridge.hello and now >= self.execution_hello_deadline and !bridge.disabled) {
            bridge.fail("IntegrationUnavailable", false);
            bridge.disabled = true;
            bridge.snapshot.interactive_execution = false;
            bridge.snapshot.state = .unavailable;
            self.execution_control_closing = true;
        }
        if (self.execution_output_error) |reason| bridge.fail(reason, true);
        if (bridge.wake_pending and self.io.write_len == 0 and !self.io.repliesPending()) {
            const count = self.io.writer.write(&self.execution_wake) catch {
                bridge.fail("ProtocolWakeFailed", false);
                return;
            };
            if (count == 1) bridge.wakeCompleted();
        }
        self.advanceExecutionRecording();
        if (bridge.last_execution) |id| if (!bridge.snapshot.recording_settled and bridge.lease.holder == null and bridge.observationGrant() == null) {
            if (self.execution_recording) |*rec| {
                const snapshot = bridge.snapshot;
                self.execution_mutex.unlock();
                const result = rec.abandon(id, snapshot, self.io.stream_offset);
                self.execution_mutex.lock();
                if (result) |revision| bridge.failureSettled(revision, false) else |_| bridge.failureSettled(rec.revision, true);
            } else bridge.failureSettled(bridge.snapshot.manifest_revision, true);
        };
        if (self.execution_control_closing) if (self.execution_control) |*channel| {
            if (self.session.closeChannelReceipt(channel) == .released) {
                self.execution_control = null;
                self.session.recordResource(.execution_control, .released);
            }
        };
    }
    fn advanceExecutionRecording(self: *SshWorker) void {
        const bridge = if (self.execution) |*value| value else return;
        const observer = bridge.observationGrant() orelse return;
        const rec = if (self.execution_recording) |*value| value else {
            bridge.fail("RecordingUnavailable", true);
            return;
        };
        if (bridge.snapshot.state == .preparing) {
            self.execution_mutex.unlock();
            const result = rec.startBarrier(observer.execution_id, self.io.stream_offset);
            self.execution_mutex.lock();
            if (bridge.lease.holder == null or !bridge.observes(observer)) return;
            const barrier = result catch |err| {
                bridge.fail(@errorName(err), true);
                return;
            };
            bridge.prepared(barrier.recording_id, barrier.generation, barrier.revision, executionNow()) catch |err| {
                bridge.fail(@errorName(err), false);
                return;
            };
        }
        if (bridge.startPaired()) {
            const boundary = bridge.start_seen.?;
            self.execution_mutex.unlock();
            const result = rec.noteBoundary(observer.execution_id, true, boundary, self.io.stream_offset);
            self.execution_mutex.lock();
            if (bridge.lease.holder == null or !bridge.observes(observer)) return;
            const receipt = result catch |err| {
                bridge.fail(@errorName(err), true);
                return;
            };
            bridge.startCommitted(receipt.revision, executionNow()) catch |err| {
                bridge.fail(@errorName(err), false);
                return;
            };
            if (bridge.snapshot.start) |*start| start.event_sequence = receipt.position.event_sequence;
        }
        if (bridge.endPaired()) {
            const boundary = bridge.end_seen.?;
            self.execution_mutex.unlock();
            const result = rec.noteBoundary(observer.execution_id, false, boundary, self.io.stream_offset);
            self.execution_mutex.lock();
            if (!bridge.observes(observer)) return;
            const receipt = result catch |err| {
                bridge.fail(@errorName(err), true);
                return;
            };
            bridge.endCommitted(receipt.revision);
            if (bridge.snapshot.end) |*end| end.event_sequence = receipt.position.event_sequence;
            const snapshot = bridge.snapshot;
            self.execution_mutex.unlock();
            const saved = rec.saveInterval(observer.execution_id, snapshot, self.io.stream_offset);
            self.execution_mutex.lock();
            if (!bridge.observes(observer)) return;
            bridge.intervalRecorded(saved catch |err| {
                bridge.fail(@errorName(err), true);
                return;
            });
        }
    }
    pub fn executionInput(self: *SshWorker, request: Execution.InputRequest) !Execution.InputReceipt {
        if (!self.execution_mutex.tryLock()) return error.WorkerBusy;
        defer self.execution_mutex.unlock();
        if (self.reconnect.currentState() != .connected or self.io.closed or !self.presentation_attached.load(.acquire)) return error.SessionNotWritable;
        if (self.io.write_len != 0 or self.io.repliesPending() or self.vt.modes.alternate_screen) return error.UnsupportedInteraction;
        const bridge = if (self.shell_execution) |*value| value else return error.UnsupportedInteraction;
        if (self.pty_transfer.active()) return error.TerminalControlled;
        const receipt = try bridge.sendInput(request, &self.input, executionNow());
        self.wakeup.notify();
        return receipt;
    }
    fn stepShellExecution(self: *SshWorker) void {
        const bridge = &self.shell_execution.?;
        if (bridge.prompt_clean) self.shell_switch.pending = false;
        bridge.written(&self.input, executionNow());
        self.registerShellAiSubmission();
        self.stepShellObserver(bridge);
        for (bridge.contexts.items) |context| self.stepShellObserver(context);
    }
    fn stepShellObserver(self: *SshWorker, bridge: *ShellExecution.Bridge) void {
        if (self.execution_output_error) |reason| bridge.fail(reason);
        if (self.io.closed) bridge.fail("SessionClosed");
        const id = bridge.snapshot.execution_id orelse return;
        const rec = if (self.execution_recording) |*value| value else {
            bridge.fail("RecordingUnavailable");
            bridge.settled(bridge.snapshot.manifest_revision, true);
            return;
        };
        if (bridge.snapshot.state == .preparing) {
            var parent_ids: [32]identity.ExecutionId = undefined;
            var parent_count: usize = 0;
            const root = &self.shell_execution.?;
            for (root.contexts.items) |context| if (context.active) {
                if (context.snapshot.shell.id) |shell| if (root.ancestor(shell)) {
                    if (context.snapshot.execution_id) |parent_id| {
                        parent_ids[parent_count] = parent_id;
                        parent_count += 1;
                    }
                };
            };
            const shell_id = bridge.snapshot.shell.id;
            self.execution_mutex.unlock();
            const result = rec.startShellBarrier(id, self.io.stream_offset, shell_id, parent_ids[0..parent_count]);
            self.execution_mutex.lock();
            const barrier = result catch |err| {
                bridge.fail(@errorName(err));
                return;
            };
            if (bridge.lease.holder != null and bridge.snapshot.state == .preparing) bridge.prepared(barrier.recording_id, barrier.generation, barrier.revision);
        }
        if (bridge.snapshot.state == .awaiting_submit) bridge.enqueue(&self.input) catch |err| {
            bridge.fail(@errorName(err));
        };
        if (bridge.start_pending) {
            bridge.start_pending = false;
            const boundary = bridge.snapshot.start.?;
            self.execution_mutex.unlock();
            const result = rec.noteBoundary(id, true, boundary, self.io.stream_offset);
            self.execution_mutex.lock();
            const receipt = result catch |err| {
                bridge.fail(@errorName(err));
                return;
            };
            bridge.snapshot.start.?.event_sequence = receipt.position.event_sequence;
            bridge.snapshot.manifest_revision = receipt.revision;
        }
        if (bridge.end_pending) {
            bridge.end_pending = false;
            const boundary = bridge.snapshot.end.?;
            self.execution_mutex.unlock();
            const result = rec.noteBoundary(id, false, boundary, self.io.stream_offset);
            self.execution_mutex.lock();
            const receipt = result catch |err| {
                bridge.fail(@errorName(err));
                return;
            };
            bridge.snapshot.end.?.event_sequence = receipt.position.event_sequence;
            bridge.snapshot.manifest_revision = receipt.revision;
        }
        if (bridge.snapshot.state == .process_finished and !bridge.lease.draining and !bridge.snapshot.recording_settled) {
            const snapshot = bridge.snapshot;
            self.execution_mutex.unlock();
            const result_saved = rec.saveInterval(id, snapshot, self.io.stream_offset);
            self.execution_mutex.lock();
            const revision = result_saved catch |err| {
                bridge.fail(@errorName(err));
                bridge.settled(rec.revision, true);
                return;
            };
            bridge.recorded(revision);
        }
        self.settleShellFailure(bridge);
    }
    fn settleShellFailure(self: *SshWorker, bridge: *ShellExecution.Bridge) void {
        const id = bridge.snapshot.execution_id orelse return;
        if (bridge.snapshot.recording_settled or (bridge.snapshot.state != .outcome_unknown and bridge.snapshot.state != .cancelled_unsent and bridge.snapshot.state != .recording_degraded)) return;
        if (self.execution_recording) |*rec| {
            const snapshot = bridge.snapshot;
            self.execution_mutex.unlock();
            const result = rec.abandon(id, snapshot, self.io.stream_offset);
            self.execution_mutex.lock();
            if (result) |revision| bridge.settled(revision, bridge.snapshot.recording_failed) else |_| bridge.settled(rec.revision, true);
        } else bridge.settled(bridge.snapshot.manifest_revision, true);
    }
    fn shellSemanticContext(raw: *anyopaque, id: ?[32]u8, enabled: bool) void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        self.vt.selectShellSemantics(id, enabled);
    }
    fn shellExecutionOutput(raw: *anyopaque, bytes: []const u8, raw_start: u64) void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        if (self.shell_execution) |*bridge| bridge.capture(bytes);
        self.io.stream_offset = raw_start;
        self.cwd_capture.feed(&self.io, bytes, realtime.monotonicNs()) catch |err| {
            self.execution_output_error = @errorName(err);
        };
    }
    fn registerShellAiSubmission(self: *SshWorker) void {
        const bridge = if (self.shell_execution) |*value| value else return;
        const id = bridge.snapshot.execution_id orelse return;
        if (!bridge.snapshot.submit_sent or (self.ai_registered_execution != null and self.ai_registered_execution.?.eql(id))) return;
        // Attempt once at the actual native write. A later retry could consume
        // an unrelated human command with the same text.
        self.ai_registered_execution = id;
        self.vt.clearQuietActivity();
        self.shell_switch.submitted(std.mem.trim(u8, bridge.command orelse "", "\r\n"));
        self.vt.registerAiSubmission(id, bridge.command orelse return) catch {};
    }
    fn commandObserved(raw: *anyopaque, value: @import("snapshot.zig").Command) void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        if (value.state == .running) if (value.command) |command| {
            if (!self.shell_switch.pending or !std.mem.eql(u8, self.shell_switch.text(), command)) self.shell_switch.submitted(command);
        };
        if (self.recording_generations.items.len == 0) return;
        const generation = self.recording_generations.items[self.recording_generations.items.len - 1].recording_generation;
        self.timeline.recordCommand(generation, value) catch {
            self.recording_generation_failed = true;
        };
    }
    fn shellExecutionBoundary(raw: *anyopaque, boundary: Execution.Boundary) Execution.Boundary {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        var result = boundary;
        if (self.execution_recording) |*rec| {
            const position = rec.markBoundary(boundary.raw_offset, executionNow()) catch |err| {
                self.execution_output_error = @errorName(err);
                return result;
            };
            result.event_sequence = position.event_sequence;
        } else self.execution_output_error = "RecordingUnavailable";
        return result;
    }
    fn bootstrapLock(raw: *anyopaque) void {
        const group: *@import("shared_ssh_connection.zig").Connection = @ptrCast(@alignCast(raw));
        group.lock();
    }
    fn bootstrapUnlock(raw: *anyopaque) void {
        const group: *@import("shared_ssh_connection.zig").Connection = @ptrCast(@alignCast(raw));
        group.unlock();
    }
    fn executionRead(raw: *anyopaque, bytes: []u8, count: *usize) c_int {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        const channel = if (self.execution_control) |*value| value else return -1;
        const result = channel.reader().read(bytes) catch return -1;
        return switch (result) {
            .would_block => 0,
            .eof => 2,
            .bytes => |n| blk: {
                count.* = n;
                break :blk 1;
            },
        };
    }
    fn executionWrite(raw: *anyopaque, bytes: []const u8, count: *usize) c_int {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        const channel = if (self.execution_control) |*value| value else return -1;
        count.* = channel.writer().write(bytes) catch return -1;
        return 0;
    }
    fn executionClose(raw: *anyopaque) void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        self.execution_control_closing = true;
    }
    fn executionOutput(raw: *anyopaque, bytes: []const u8, raw_start: u64) void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        if (self.execution) |*bridge| bridge.capture(bytes);
        self.io.stream_offset = raw_start;
        self.cwd_capture.feed(&self.io, bytes, realtime.monotonicNs()) catch |err| {
            self.execution_output_error = @errorName(err);
        };
    }
    fn executionBoundary(raw: *anyopaque, _: ExecutionProtocol.BoundaryKind, position: Execution.Boundary) void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        const rec = if (self.execution_recording) |*value| value else {
            if (self.execution) |*bridge| bridge.fail("RecordingUnavailable", true);
            return;
        };
        _ = rec.markBoundary(position.raw_offset, realtime.milliseconds(undefined)) catch |err| {
            if (self.execution) |*bridge| bridge.fail(@errorName(err), true);
        };
    }
    fn finishDirectoryOutput(raw: *anyopaque, io: *WorkerIo) !void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        if (self.shell_execution) |*bridge| {
            bridge.flushInitializationEcho(.{ .context = self, .output = shellExecutionOutput, .boundary = shellExecutionBoundary, .semantic_context = shellSemanticContext }, executionNow());
            io.stream_offset = bridge.raw_received;
            bridge.fail("SessionClosed");
            for (bridge.contexts.items) |context| context.fail("SessionClosed");
        }
        if (self.execution) |*bridge| {
            bridge.flushOutput(.{ .context = self, .output = executionOutput, .boundary = executionBoundary });
            io.stream_offset = bridge.raw_received;
        }
        try self.cwd_capture.finish(io);
    }
    fn captureDirectoryOutput(raw: *anyopaque, io: *WorkerIo, bytes: []const u8) !void {
        const self: *SshWorker = @ptrCast(@alignCast(raw));
        if (self.shell_execution) |*bridge| {
            bridge.written(&self.input, executionNow());
            self.registerShellAiSubmission();
            bridge.output(bytes, .{ .context = self, .output = shellExecutionOutput, .boundary = shellExecutionBoundary, .semantic_context = shellSemanticContext }, executionNow());
            io.stream_offset = bridge.raw_received;
            return;
        }
        if (self.execution) |*bridge| {
            bridge.output(bytes, .{ .context = self, .output = executionOutput, .boundary = executionBoundary });
            io.stream_offset = bridge.raw_received;
            return;
        }
        try self.cwd_capture.feed(io, bytes, realtime.monotonicNs());
    }
    pub fn requestCurrentDirectory(self: *SshWorker) !void {
        self.vt.clearCwd();
        self.cwd_capture.arm();
        // Execute in the interactive shell: a separate exec channel starts in
        // the login directory and cannot observe a preceding `cd`.
        self.pushInput(current_directory_command) catch |err| {
            self.cwd_capture.requested.store(false, .release);
            return err;
        };
    }

    pub fn copyCwd(self: *SshWorker, allocator: std.mem.Allocator) !?[]u8 {
        return self.vt.copyCwd(allocator);
    }

    pub fn searchViewportOffset(self: *SshWorker) u64 {
        return self.vt.viewportOffset();
    }

    pub fn locateSearchRow(self: *SshWorker, row: usize) void {
        self.search_row.store(row, .release);
        _ = self.search_seq.fetchAdd(1, .release);
    }

    pub fn copySelection(self: *SshWorker, selection: @import("engine.zig").Selection, allocator: std.mem.Allocator) ![]u8 {
        return @import("engine.zig").VtEngine.from(VtAdapter, &self.vt).selectionText(selection, .plain, allocator);
    }

    /// Freeze the original legacy SSH VT range without retargeting a newer
    /// owner or output revision. The adapter serializes every read; revisions
    /// on both sides reject any mutation between the snapshot and byte copy.
    pub fn captureAiSelection(self: *SshWorker, allocator: std.mem.Allocator, owner: @import("../host/identity.zig").SessionHandle, selected: @import("engine.zig").Selection, version: u64) !@import("../host/ai_terminal_selection.zig").Captured {
        const before = try self.replay.notificationKey();
        if (before.owner != .session or !before.owner.session.eql(owner)) return error.StaleOwner;
        const snapshot = self.vt.snapshot();
        if (snapshot.version != version) return error.StaleSelection;
        if (selected.start_row > selected.end_row or selected.end_row >= snapshot.rows or selected.start_col >= snapshot.cols or selected.end_col >= snapshot.cols or (selected.start_row == selected.end_row and selected.start_col > selected.end_col)) return error.StaleSelection;
        const start = try self.vt.createAnchor(.{ .row = @intCast(selected.start_row), .col = selected.start_col });
        defer self.vt.releaseAnchor(start) catch {};
        const end = try self.vt.createAnchor(.{ .row = @intCast(selected.end_row), .col = selected.end_col + 1 });
        defer self.vt.releaseAnchor(end) catch {};
        const bytes = try self.copySelection(selected, allocator);
        errdefer allocator.free(bytes);
        if (bytes.len == 0) return error.NoSelection;
        if (bytes.len > @import("../host/ai_terminal_selection.zig").max_service_bytes) return error.SelectionTooLarge;
        if (self.vt.snapshot().version != version) return error.StaleSelection;
        const after = try self.replay.notificationKey();
        if (!before.eql(after)) return error.StaleOwner;
        return .{ .allocator = allocator, .owner = owner, .selection = .{ .start = .{ .owner = owner, .id = start }, .end = .{ .owner = owner, .id = end } }, .bytes = bytes, .source_version = version, .selected_rows = @intCast(selected.end_row - selected.start_row + 1) };
    }

    /// Compatibility/application bytes are deliberately never reconnect input.
    pub fn pushInput(self: *SshWorker, bytes: []const u8) !void {
        try self.pushInputFrom(bytes, .application);
    }

    pub fn pushInputFrom(self: *SshWorker, bytes: []const u8, source: replay_mod.Source) !void {
        const execution_locked = try self.lockOrdinaryExecutionInput();
        defer if (execution_locked) self.execution_mutex.unlock();
        const mode = if (source == .ordinary) replay_mod.InputMode.from(self.vt.snapshot().modes) else replay_mod.InputMode{};
        try self.replay.submit(&self.input, bytes, source, mode);
        if (execution_locked and source == .ordinary) self.observeOrdinaryInput(bytes);
    }
    /// Caller owns execution_mutex; mouse/TUI input is not a Shell command.
    pub fn observeOrdinaryInput(self: *SshWorker, bytes: []const u8) void {
        if (self.shell_execution) |*bridge| {
            // The native input provider already holds the VT guard. Output
            // cannot change modes while execution_mutex is held either; do
            // not recursively acquire the VT mutex through snapshot().
            const modes = self.vt.modes;
            if (modes.alternate_screen or (modes.application_cursor and !modes.bracketed_paste) or modes.mouse_tracking != .none) {
                bridge.switch_input.markUnknown();
                return;
            }
            bridge.observeInput(bytes, &self.shell_switch);
        }
    }

    pub fn allowsBufferedOrdinaryInput(self: *SshWorker) bool {
        return (!self.presentation_attached.load(.acquire) or self.reconnect.currentState() != .connected) and self.replay.allowsOrdinary();
    }
    pub fn setInputBufferEnabled(self: *SshWorker, enabled: bool) void {
        self.replay.setEnabled(enabled);
    }
    pub fn discardBufferedInput(self: *SshWorker) void {
        self.replay.discardBuffered();
    }
    pub fn invalidateInput(self: *SshWorker) void {
        self.replay.invalidate();
    }
    pub fn inputSnapshot(self: *SshWorker) replay_mod.Replay.Snapshot {
        return self.replay.snapshot(&self.input);
    }
    /// The replay gate owns reconnect/close identity. Check it on both sides
    /// of the independently locked VT snapshot so a generation change cannot
    /// attribute old notification facts to the caller's captured owner.
    pub fn notificationSnapshot(self: *SshWorker, expected: @import("../host/identity.zig").SessionHandle) !@import("../host/terminal_service.zig").NotificationSnapshot {
        const before = try self.replay.notificationKey();
        if (before.owner != .session or !before.owner.session.eql(expected)) return error.StaleOwner;
        const snapshot = self.vt.snapshot();
        const after = try self.replay.notificationKey();
        if (!before.eql(after)) return error.StaleOwner;
        return .{ .owner = expected, .output_sequence = snapshot.output_sequence, .activity_sequence = snapshot.activity_sequence, .quiet_activity_from = snapshot.quiet_activity_from, .quiet_activity_to = snapshot.quiet_activity_to, .bell_count = snapshot.bell_count };
    }

    pub const NotificationPublication = struct { text_generation: u64, output_sequence: u64, activity_sequence: ?u64 = null, at_tail: bool };
    /// Proves a successful projection for the exact current operation/VT
    /// version. The view must additionally prove it consumed this generation.
    pub fn notificationPublication(self: *SshWorker, expected: @import("../host/identity.zig").SessionHandle) !?NotificationPublication {
        const before = try self.replay.notificationKey();
        if (before.owner != .session or !before.owner.session.eql(expected)) return error.StaleOwner;
        const published = self.io.feed.notificationPublication() orelse return null;
        const scalar = self.vt.snapshot();
        const tail = self.vt.viewportAtTail() orelse return null;
        const after = self.vt.snapshot();
        if (!before.eql(try self.replay.notificationKey())) return error.StaleOwner;
        if (scalar.version != after.version or published.vt_version != scalar.version or published.output_sequence != scalar.output_sequence) return null;
        return .{ .text_generation = published.text_generation, .output_sequence = published.output_sequence, .activity_sequence = published.activity_sequence, .at_tail = tail };
    }

    /// Sole IO owner after a fault, before releasing or awaiting a new grant.
    pub fn disconnectInput(self: *SshWorker) void {
        self.pty_transfer.abort();
        self.shell_attach_evidence = null;
        self.replay.disconnected(&self.input);
        if (self.options.cancel_token) |token| if (token.load(.acquire)) self.replay.discardBuffered();
        self.startup_pending.store(false, .release);
        self.vt.setQuietHold(false, 0);
        self.startup_end_index = null;
    }

    pub fn markAttached(self: *SshWorker) void {
        self.presentation_attached.store(true, .release);
    }

    /// Flush only proven initialization bytes before releasing this failed
    /// channel. Restoration never reopens its ordinary input admission gate.
    fn recoverShellInitialization(self: *SshWorker) !void {
        const bridge = if (self.shell_execution) |*value| value else return;
        bridge.flushInitializationEcho(.{ .context = self, .output = shellExecutionOutput, .boundary = shellExecutionBoundary, .semantic_context = shellSemanticContext }, executionNow());
        self.io.stream_offset = bridge.raw_received;
        // Keep the startup gate closed even when restoration is acknowledged:
        // the controller may replace this failed shell. No business input may
        // race the asynchronously delivered initialization-failure receipt.
        if (bridge.initialization_restored) return;
        // Only a nonce-matched ready receipt proves our initializer is the
        // input target. Finish any original native buffer, then cancel once.
        // No business/startup command has been admitted at this point.
        if (bridge.initialization_ack != 0 and self.shell_initializer_index < self.shell_initializer_chunks.len and self.shell_initializer_expected == null and self.input.pending() == 0 and self.io.write_len == 0) {
            const nonce = bridge.initialization_nonce orelse return;
            var buffer: [35]u8 = undefined;
            // Drain the complete native batch first. The receiver discards
            // its tail until this nonce line, even with remote NOFLSH set.
            const cancel = try std.fmt.bufPrint(&buffer, "\x03\n{s}\n", .{nonce});
            try self.replay.startup(&self.input, cancel);
            self.shell_initializer_expected = 0;
        }
        // Missing restoration receipt remains input-not-ready; the ordinary
        // disconnect action is available instead of guessing echo recovered.
    }

    fn finishShellAttachFailure(self: *SshWorker) !void {
        const bridge = &self.shell_execution.?;
        try self.recoverShellInitialization();
        // Without the first receipt, a written header may already own stdin.
        // Only a rejection before enqueueing is proven safe to release.
        if (self.shell_initializer_index != 0 and bridge.initialization_ack == 0) return;
        if (bridge.initialization_ack != 0 and (!bridge.initialization_restored or self.input.pending() != 0 or self.io.write_len != 0)) return;
        bridge.pending_context = null;
        bridge.prompt_clean = false;
        bridge.snapshot.input_ready = false;
        bridge.snapshot.shell.prompt_ready = false;
        bridge.snapshot.failure = bridge.attach_failure orelse "ShellAttachUnconfirmed";
        self.shell_attach_active = false;
        self.shell_attach_evidence = null;
        self.shell_initializer_failed = false;
        self.startup_pending.store(false, .release);
        self.vt.setQuietHold(false, 0);
    }
    /// Called with native/execution guards held, immediately before enqueuing
    /// and pumping the first native write. No output dispatch occurs between
    /// this check and that call; EAGAIN retries keep their original buffer.
    fn validateShellAttachWrite(self: *SshWorker) !void {
        const evidence = self.shell_attach_evidence orelse return;
        const bridge = &self.shell_execution.?;
        if (!std.meta.eql(self.options.operation_key, evidence.operation)) return error.ShellContextChanged;
        if (self.reconnect.currentState() != .connected or self.io.closed or !self.presentation_attached.load(.acquire)) return error.SessionNotWritable;
        if (self.options.cancel_token) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        if (!std.meta.eql(bridge.snapshot.shell.id, evidence.observed.shell_id) or bridge.snapshot.shell.revision != evidence.observed.shell_revision) return error.ShellContextChanged;
        if (bridge.lease.input_epoch != evidence.input_epoch or bridge.raw_received != evidence.raw_received or self.vt.snapshot().output_sequence != evidence.observed.output_sequence) return error.ShellAttachmentStale;
        if (bridge.lease.holder != null or bridge.lease.draining) return error.TerminalBusy;
        const modes = self.vt.snapshot().modes;
        if (modes.alternate_screen or modes.mouse_tracking != .none or modes.application_cursor) return error.UnsupportedInteraction;
    }
    fn enqueueStartupIfReady(self: *SshWorker, now_ns: i128, last_output_ns: i128) !void {
        if (!self.presentation_attached.load(.acquire) or !self.startup_pending.load(.acquire)) return;
        const now = executionNow();
        if (self.shell_initializer_failed) {
            if (self.shell_attach_active) {
                try self.finishShellAttachFailure();
                return;
            }
            return error.ShellInitializationFailed;
        }
        if (self.shell_initializer_chunks.len != 0) {
            const bridge = &self.shell_execution.?;
            // Existing complete events are reused before sending any hook text.
            if (!self.shell_attach_active and self.shell_initializer_index == 0 and bridge.snapshot.interactive_execution) self.shell_initializer_index = self.shell_initializer_chunks.len;
            if (self.shell_initializer_expected) |expected| {
                if (bridge.initialization_ack != expected) {
                    if (now >= self.shell_initializer_deadline or now - self.shell_initializer_started > 60_000) {
                        self.shell_initializer_failed = true;
                        bridge.attach_failure = "ShellInitializationTimedOut";
                        bridge.fail("ShellInitializationTimedOut");
                        // Never send remaining script or configured commands after
                        // a partially observed initialization. No replay/Enter.
                        self.shell_initializer_expected = null;
                        try self.recoverShellInitialization();
                        if (self.shell_attach_active) {
                            try self.finishShellAttachFailure();
                            return;
                        }
                        return error.ShellInitializationFailed;
                    }
                    return;
                }
                const final = self.shell_initializer_index == self.shell_initializer_chunks.len;
                if ((final and bridge.initialization_ack_size != 0) or (!final and (bridge.initialization_ack_size == 0 or bridge.initialization_ack_size > ShellIntegration.initialization_batch_bytes))) {
                    self.shell_initializer_failed = true;
                    bridge.attach_failure = "ShellInitializationInvalidAck";
                    bridge.fail("ShellInitializationInvalidAck");
                    self.shell_initializer_expected = null;
                    try self.recoverShellInitialization();
                    if (self.shell_attach_active) {
                        try self.finishShellAttachFailure();
                        return;
                    }
                    return error.ShellInitializationFailed;
                }
                self.shell_initializer_expected = null;
            }
            if (self.shell_initializer_index < self.shell_initializer_chunks.len) {
                if (self.input.pending() != 0 or self.io.write_len != 0 or self.io.repliesPending()) return;
                const observed_attach = self.shell_initializer_index == 0 and self.shell_attach_evidence != null;
                if (observed_attach) {
                    // RTT/exec/transfer work can buffer shell packets after
                    // the earlier read pass. Consume them before fencing.
                    try self.io.pollChannelRead();
                    self.validateShellAttachWrite() catch |err| {
                        bridge.attach_failure = @errorName(err);
                        try self.finishShellAttachFailure();
                        return;
                    };
                    if (self.io.read_budget_exhausted or self.input.pending() != 0 or self.io.write_len != 0 or self.io.repliesPending()) return;
                } else if (self.shell_initializer_index == 0 and !startupReadyAt(now_ns, last_output_ns)) return;
                if (self.shell_initializer_started == 0) self.shell_initializer_started = now;
                const sequence = self.shell_initializer_index + 1;
                bridge.initialization_expected = sequence;
                try self.replay.startup(&self.input, self.shell_initializer_chunks[self.shell_initializer_index]);
                if (self.shell_initializer_index == 0) bridge.initialization_echo.arm(self.shell_initializer_chunks[0], &bridge.initialization_nonce.?);
                self.shell_initializer_expected = sequence;
                self.shell_initializer_deadline = now + 5000;
                self.shell_initializer_index += 1;
                if (observed_attach) {
                    self.shell_attach_evidence = null;
                    // Keep validation and the first native call in this turn.
                    try self.io.pumpWrites();
                }
                return;
            }
        }
        if (self.shell_attach_active) {
            const bridge = &self.shell_execution.?;
            if (bridge.pending_context != null or !bridge.prompt_clean) {
                if (bridge.attach_failure != null or now > self.shell_initializer_deadline) {
                    self.shell_initializer_failed = true;
                    if (bridge.attach_failure == null) bridge.attach_failure = "ShellHooksConflict";
                    try self.finishShellAttachFailure();
                }
                return;
            }
            self.shell_attach_active = false;
            self.startup_pending.store(false, .release);
            if (self.startup_input.len == 0) self.vt.setQuietHold(false, 1_000);
            return;
        }
        if (self.shell_initializer_chunks.len == 0 and !startupReadyAt(now_ns, last_output_ns)) return;
        const startup_input = self.startup_input[0..if (self.initial_input_allowed) self.startup_input.len else self.startup_commands_input_len];
        if (startup_input.len != 0) if (self.shell_execution) |*bridge| {
            // An initializer ACK is emitted before Readline/ZLE resumes. Only
            // a subsequent prompt in this shell is safe for automatic input.
            if (self.shell_initializer_chunks.len != 0 or bridge.snapshot.interactive_execution) {
                try self.enqueueStartupAtPrompt(bridge, startup_input, now);
                return;
            }
        };
        if (startup_input.len != 0) if (self.shell_execution) |*bridge| try bridge.ordinaryInput();
        try self.replay.startup(&self.input, startup_input);
        self.startup_end_index = self.input.write_index.load(.acquire);
        self.startup_pending.store(false, .release);
        if (self.startup_input.len == 0) self.vt.setQuietHold(false, 1_000);
        _ = self.replay.attached(&self.input, self.options.operation_key, replay_mod.InputMode.from(self.vt.snapshot().modes)) catch |err| switch (err) {
            error.Full => false,
            else => return err,
        };
    }

    fn stopStartupCommands(self: *SshWorker, bridge: *ShellExecution.Bridge, reason: []const u8) void {
        // Never deliver pre-startup typeahead into an unknown foreground (for
        // example a password prompt). Fresh human input remains available.
        self.replay.discardBuffered();
        bridge.snapshot.failure = reason;
        bridge.snapshot.revision +|= 1;
        @import("../platform/applog.zig").warn(.ssh, "startup commands stopped: {s}; remaining commands and buffered input were not sent", .{reason});
        self.startup_pending.store(false, .release);
        self.vt.setQuietHold(false, 0);
        _ = self.replay.attached(&self.input, self.options.operation_key, replay_mod.InputMode.from(self.vt.snapshot().modes)) catch false;
    }

    fn enqueueStartupAtPrompt(self: *SshWorker, bridge: *ShellExecution.Bridge, bytes: []const u8, now: i64) !void {
        const cursor = &self.startup_cursor;
        if (cursor.deadline_ms == null) cursor.deadline_ms = now + startup_prompt_timeout_ms;
        if (cursor.shell) |shell| {
            if (!std.meta.eql(shell.id, bridge.snapshot.shell.id) or shell.revision != bridge.snapshot.shell.revision) {
                self.stopStartupCommands(bridge, "StartupShellContextChanged");
                return;
            }
        }
        const modes = self.vt.snapshot().modes;
        if (modes.alternate_screen or modes.application_cursor or modes.mouse_tracking != .none) {
            self.stopStartupCommands(bridge, "StartupInteractiveProgram");
            return;
        }
        const after = cursor.prompt_after orelse bridge.initialization_ack_offset;
        if (bridge.attach_failure != null or now >= cursor.deadline_ms.?) {
            self.stopStartupCommands(bridge, bridge.attach_failure orelse "StartupPromptTimedOut");
            return;
        }
        if (bridge.pending_context != null or !bridge.prompt_clean or bridge.active or bridge.prompt_offset <= after) return;
        if (self.input.pending() != 0 or self.io.write_len != 0 or self.io.repliesPending()) return;
        if (cursor.next < self.startup_command_ends.len) {
            const end = self.startup_command_ends[cursor.next];
            const command = bytes[cursor.offset..end];
            if (bridge.lease.holder != null or bridge.lease.draining) return;
            if (bridge.lease.input_epoch == std.math.maxInt(u64)) {
                self.stopStartupCommands(bridge, "InputSequenceExhausted");
                return;
            }
            self.replay.startup(&self.input, command) catch |err| switch (err) {
                error.Full, error.InputEventsFull => return,
                else => return err,
            };
            try bridge.ordinaryInput();
            cursor.shell = .{ .id = bridge.snapshot.shell.id, .revision = bridge.snapshot.shell.revision };
            cursor.prompt_after = bridge.prompt_offset;
            cursor.offset = end;
            cursor.next += 1;
            cursor.deadline_ms = now + startup_prompt_timeout_ms;
            self.startup_end_index = self.input.write_index.load(.acquire);
            return;
        }
        // One-time launch input is handed off only after configured commands
        // have returned to their shell; reconnect never replays this suffix.
        if (bytes.len > cursor.offset) {
            if (bridge.lease.holder != null or bridge.lease.draining) return;
            if (bridge.lease.input_epoch == std.math.maxInt(u64)) {
                self.stopStartupCommands(bridge, "InputSequenceExhausted");
                return;
            }
        }
        self.replay.startup(&self.input, bytes[cursor.offset..]) catch |err| switch (err) {
            error.Full, error.InputEventsFull => return,
            else => return err,
        };
        if (bytes.len > cursor.offset) try bridge.ordinaryInput();
        self.startup_end_index = self.input.write_index.load(.acquire);
        self.startup_pending.store(false, .release);
        _ = self.replay.attached(&self.input, self.options.operation_key, replay_mod.InputMode.from(modes)) catch |err| switch (err) {
            error.Full => false,
            else => return err,
        };
    }

    fn resumeInputAfterReconnect(self: *SshWorker) !void {
        // Start from the declarative command list, never an old queue suffix.
        // One-time mirroring/launch input still belongs to the original shell.
        self.initial_input_allowed = false;
        self.startup_cursor = .{};
        self.startup_end_index = null;
        self.startup_pending.store(true, .release);
        if (self.startup_input.len == 0) self.vt.setQuietHold(true, 10_000);
    }

    fn configureStartup(self: *SshWorker, configuration: @import("reconnect.zig").Configuration) !void {
        const input = try encodeStartupCommands(self.allocator, configuration.startup_commands);
        errdefer self.allocator.free(input);
        const ends = try startupCommandEnds(self.allocator, configuration.startup_commands);
        self.allocator.free(self.startup_input);
        self.allocator.free(self.startup_command_ends);
        self.startup_input = input;
        self.startup_command_ends = ends;
        self.startup_cursor = .{};
        self.startup_commands_input_len = input.len;
        self.auto_shell_integration = configuration.auto_shell_integration;
    }

    fn resetShellInitialization(self: *SshWorker, enabled: bool) !void {
        if (self.execution != null) return error.BootstrapReconnectRequiresFreshAuthorization;
        self.execution_mutex.lock();
        defer self.execution_mutex.unlock();
        const nonce = std.fmt.bytesToHex(identity.ExecutionId.generate().bytes, .lower);
        const chunks: []const []u8 = if (enabled) try ShellIntegration.initializerChunks(self.allocator, &nonce) else &.{};
        if (self.ai_registered_execution) |id| self.vt.cancelAiSubmission(id);
        self.ai_registered_execution = null;
        if (self.shell_execution) |*bridge| bridge.deinit();
        for (self.shell_initializer_chunks) |chunk| self.allocator.free(chunk);
        if (self.shell_initializer_chunks.len != 0) self.allocator.free(self.shell_initializer_chunks);
        self.shell_execution = ShellExecution.Bridge.init(self.allocator, self.options.operation_key.?.owner.session);
        self.shell_execution.?.initialization_nonce = nonce;
        self.shell_execution.?.raw_received = self.io.stream_offset;
        self.shell_initializer_chunks = chunks;
        self.shell_initializer_index = 0;
        self.shell_initializer_expected = null;
        self.shell_initializer_deadline = 0;
        self.shell_initializer_started = 0;
        self.shell_initializer_failed = false;
        self.execution_output_error = null;
        self.shell_attach_active = false;
        self.shell_attach_evidence = null;
    }

    pub fn interest(self: *const SshWorker) @import("worker_interest.zig").Interest {
        return self.loop.interest;
    }
};

fn startupReadyAt(now_ns: i128, last_output_ns: i128) bool {
    return now_ns >= last_output_ns and now_ns - last_output_ns >= 500 * std.time.ns_per_ms;
}

test "startup injection waits for a full quiet interval and resets on output" {
    const ms = std.time.ns_per_ms;
    try std.testing.expect(!startupReadyAt(499 * ms, 0));
    try std.testing.expect(startupReadyAt(500 * ms, 0));
    try std.testing.expect(!startupReadyAt(800 * ms, 400 * ms));
    try std.testing.expect(startupReadyAt(900 * ms, 400 * ms));
    try std.testing.expect(!startupReadyAt(0, 1));
}

test "AI shell initialization rechecks evidence and writes before any later output dispatch" {
    const Writer = struct {
        calls: usize = 0,
        block_once: bool = false,
        pointer: ?[*]const u8 = null,
        length: usize = 0,
        pending_output: bool = false,
        detach_worker: ?*SshWorker = null,
        fn write(ctx: *anyopaque, bytes: []const u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.pointer) |pointer| {
                try std.testing.expect(pointer == bytes.ptr and self.length == bytes.len);
            }
            self.pointer = bytes.ptr;
            self.length = bytes.len;
            if (self.block_once) {
                self.block_once = false;
                return 0;
            }
            return bytes.len;
        }
        fn read(ctx: *anyopaque, bytes: []u8) !@import("worker_io.zig").Read {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.detach_worker) |worker| worker.presentation_attached.store(false, .release);
            if (self.pending_output) {
                self.pending_output = false;
                bytes[0] = 'x';
                return .{ .bytes = 1 };
            }
            return .would_block;
        }
    };
    const cases = enum { fresh, output, raw_output, buffered_output, detached, input, shell, operation, cancelled, startup, manual, eagain };
    inline for (std.meta.tags(cases)) |scenario| {
        var worker: SshWorker = undefined;
        try inputTestWorker(&worker);
        defer deinitInputTestWorker(&worker);
        worker.execution = null;
        worker.execution_mutex = .unlocked;
        worker.shell_execution = ShellExecution.Bridge.init(std.testing.allocator, worker.options.operation_key.?.owner.session);
        defer worker.shell_execution.?.deinit();
        worker.shell_attach_active = scenario != .startup;
        worker.shell_initializer_chunks = &.{ @constCast("receiver\n"), @constCast("payload\n") };
        worker.shell_initializer_index = 0;
        worker.shell_initializer_expected = null;
        worker.shell_initializer_started = 0;
        worker.shell_initializer_failed = false;
        worker.shell_execution.?.initialization_nonce = @splat('a');
        worker.reconnect = try Reconnect.init(1, &.{1});
        worker.presentation_attached.store(true, .release);
        var writer: Writer = .{ .block_once = scenario == .eagain };
        var scratch: [64]u8 = undefined;
        var read_scratch: [16]u8 = undefined;
        worker.io = .{ .input = &worker.input, .feed = .{ .engine = @import("engine.zig").VtEngine.from(VtAdapter, &worker.vt) }, .writer = .{ .ctx = &writer, .write_fn = Writer.write }, .reader = .{ .ctx = &writer, .read_fn = Writer.read }, .read_buffer = &read_scratch, .write_buffer = &scratch };
        worker.shell_attach_evidence = if (scenario == .startup or scenario == .manual) null else .{
            .observed = .{ .task_id = .generate(), .shell_id = null, .shell_revision = 0, .input_epoch = 0, .output_sequence = worker.vt.snapshot().output_sequence },
            .operation = worker.options.operation_key,
            .input_epoch = 0,
            .raw_received = 0,
        };
        var cancel: std.atomic.Value(bool) = .init(scenario == .cancelled);
        worker.options.cancel_token = &cancel;
        switch (scenario) {
            .output => _ = try worker.vt.feed("new output"),
            .raw_output => worker.shell_execution.?.raw_received += 1,
            .buffered_output => writer.pending_output = true,
            .detached => writer.detach_worker = &worker,
            .input => worker.shell_execution.?.lease.input_epoch += 1,
            .shell => worker.shell_execution.?.snapshot.shell.revision += 1,
            .operation => worker.options.operation_key.?.owner.session.generation += 1,
            else => {},
        }
        // No quiet interval has elapsed. Only fresh AI evidence may start.
        try worker.enqueueStartupIfReady(std.time.ns_per_ms, std.time.ns_per_ms);
        switch (scenario) {
            .fresh, .eagain => {
                try std.testing.expectEqual(@as(usize, 1), writer.calls);
                try std.testing.expectEqual(@as(usize, 1), worker.shell_initializer_index);
                try std.testing.expect(worker.shell_attach_evidence == null);
                if (scenario == .eagain) {
                    _ = try worker.vt.feed("output after first native attempt");
                    try worker.io.pumpWrites();
                    try std.testing.expectEqual(@as(usize, 2), writer.calls);
                }
                try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
            },
            .startup, .manual => {
                try std.testing.expectError(error.TerminalControlled, worker.lockOrdinaryExecutionInput());
                try std.testing.expect(worker.execution_mutex.tryLock());
                worker.execution_mutex.unlock();
                try std.testing.expectEqual(@as(usize, 0), writer.calls);
                try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
                try worker.enqueueStartupIfReady(501 * std.time.ns_per_ms, std.time.ns_per_ms);
                try std.testing.expectEqualStrings("receiver\n", worker.input.peek(&scratch));
            },
            else => {
                try std.testing.expectEqual(@as(usize, 0), writer.calls);
                try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
                try std.testing.expect(!worker.startup_pending.load(.acquire));
                const reason = switch (scenario) {
                    .shell, .operation => "ShellContextChanged",
                    .cancelled => "Cancelled",
                    .detached => "SessionNotWritable",
                    else => "ShellAttachmentStale",
                };
                try std.testing.expectEqualStrings(reason, worker.shell_execution.?.snapshot.failure.?);
                try std.testing.expect(worker.shell_execution.?.pending_context == null);
                try std.testing.expectEqual(@as(?bool, false), worker.shell_execution.?.snapshot.shell.prompt_ready);
                try std.testing.expectEqual(.connected, worker.reconnect.currentState());
            },
        }
    }
}

test "startup command encoder preserves order and skips empty rows" {
    const commands = [_][]const u8{ "cd /opt/deploy", "", "printf 'ready'" };
    const encoded = try encodeStartupCommands(std.testing.allocator, &commands);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("cd /opt/deploy\nprintf 'ready'\n", encoded);
}

test "startup command encoder bounds input before allocation" {
    const huge = try std.testing.allocator.alloc(u8, startup_input_limit);
    defer std.testing.allocator.free(huge);
    const commands = [_][]const u8{huge};
    try std.testing.expectError(error.StartupCommandsTooLarge, encodeStartupCommands(std.testing.allocator, &commands));
}

fn inputTestWorker(worker: *SshWorker) !void {
    worker.pty_transfer = .{};
    worker.shell_attach_evidence = null;
    worker.initial_input_allowed = true;
    worker.startup_commands_input_len = 0;
    worker.startup_command_ends = &.{};
    worker.startup_cursor = .{};
    worker.auto_shell_integration = true;
    worker.ai_registered_execution = null;
    worker.cwd_capture = .{};
    worker.input = try InputQueue.init(std.testing.allocator, 256);
    worker.replay = try Replay.init(std.testing.allocator, 256);
    worker.options = .{ .host = "fixture", .user = "fixture", .auth = .agent, .operation_key = .{ .owner = .{ .session = .{ .session_id = @fromBackingInt(8) } }, .operation_id = 1, .attempt_id = 1 } };
    worker.replay.configure(worker.options.operation_key, true, false);
    worker.vt = try VtAdapter.init(std.testing.allocator, 3, 80);
    worker.startup_pending = .init(true);
    worker.presentation_attached = .init(false);
    worker.startup_end_index = null;
}
fn deinitInputTestWorker(worker: *SshWorker) void {
    worker.pty_transfer.deinit();
    std.testing.allocator.free(worker.startup_command_ends);
    worker.input.deinit(std.testing.allocator);
    worker.replay.deinit();
    worker.vt.destroy();
}

fn startupPromptTestWorker(worker: *SshWorker, commands: []const []const u8, initial: []const u8) !void {
    try inputTestWorker(worker);
    worker.allocator = std.testing.allocator;
    worker.startup_input = try encodeStartupInput(worker.allocator, commands, initial);
    worker.startup_commands_input_len = worker.startup_input.len - initial.len;
    worker.startup_command_ends = try startupCommandEnds(worker.allocator, commands);
    worker.io.write_len = 0;
    worker.io.reply_len = 0;
    worker.io.reply_offset = 0;
}

test "startup prompt gate rejects stale prompt and admits each configuration item once" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    const commands = &.{ "cd /tmp", "export READY=1" };
    try startupPromptTestWorker(&worker, commands, "launch\n");
    defer deinitInputTestWorker(&worker);
    defer a.free(worker.startup_input);
    var bridge = ShellExecution.Bridge.init(a, worker.options.operation_key.?.owner.session);
    defer bridge.deinit();
    bridge.prompt_clean = true;
    bridge.prompt_offset = 100;
    bridge.initialization_ack_offset = 200;
    try worker.replay.submit(&worker.input, "human\n", .ordinary, replay_mod.InputMode.from(worker.vt.snapshot().modes));
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 1000);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    bridge.prompt_offset = 300;
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 1100);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("cd /tmp\n", worker.input.drain(&buffer));
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 1200);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    bridge.prompt_clean = true;
    bridge.prompt_offset = 400;
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 1300);
    try std.testing.expectEqualStrings("export READY=1\n", worker.input.drain(&buffer));
    try std.testing.expect(worker.startup_pending.load(.acquire));
    bridge.prompt_clean = true;
    bridge.prompt_offset = 500;
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 1400);
    try std.testing.expectEqualStrings("launch\nhuman\n", worker.input.drain(&buffer));
    try std.testing.expect(!bridge.prompt_clean);
    try std.testing.expect(!worker.startup_pending.load(.acquire));
}

test "startup prompt timeout never sends commands or stale typeahead and releases fresh human input" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    try startupPromptTestWorker(&worker, &.{"never-send"}, "never-launch\n");
    defer deinitInputTestWorker(&worker);
    defer a.free(worker.startup_input);
    var bridge = ShellExecution.Bridge.init(a, worker.options.operation_key.?.owner.session);
    defer bridge.deinit();
    try worker.replay.submit(&worker.input, "old typeahead\n", .ordinary, .{});
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 10);
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 10 + startup_prompt_timeout_ms);
    try std.testing.expectEqualStrings("StartupPromptTimedOut", bridge.snapshot.failure.?);
    try std.testing.expect(!worker.startup_pending.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    try worker.replay.submit(&worker.input, "fresh", .ordinary, .{});
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("fresh", worker.input.drain(&buffer));
}

test "startup prompt queue backpressure retries only unadmitted commands" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    try startupPromptTestWorker(&worker, &.{"once"}, "");
    defer deinitInputTestWorker(&worker);
    defer a.free(worker.startup_input);
    var bridge = ShellExecution.Bridge.init(a, worker.options.operation_key.?.owner.session);
    defer bridge.deinit();
    bridge.prompt_clean = true;
    bridge.prompt_offset = 1;
    const full: [256]u8 = @splat('x');
    try worker.input.push(&full);
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 10);
    try std.testing.expectEqual(@as(usize, 0), worker.startup_cursor.next);
    try worker.input.consume(full.len);
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 20);
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("once\n", worker.input.drain(&buffer));
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 30);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
}

test "startup prompt context change abandons later commands and preserves multiline item boundaries" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    try startupPromptTestWorker(&worker, &.{ "printf first\nprintf second", "never-next" }, "");
    defer deinitInputTestWorker(&worker);
    defer a.free(worker.startup_input);
    var bridge = ShellExecution.Bridge.init(a, worker.options.operation_key.?.owner.session);
    defer bridge.deinit();
    bridge.prompt_clean = true;
    bridge.prompt_offset = 1;
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 10);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("printf first\nprintf second\n", worker.input.drain(&buffer));
    bridge.snapshot.shell.revision += 1;
    bridge.prompt_clean = true;
    bridge.prompt_offset = 2;
    try worker.enqueueStartupAtPrompt(&bridge, worker.startup_input, 20);
    try std.testing.expectEqualStrings("StartupShellContextChanged", bridge.snapshot.failure.?);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
}

test "notification SSH read receipt requires successful current publication and actual viewport tail" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.text = try TextSlot.init(a, 4096);
    defer worker.text.deinit(a);
    worker.io.feed = .{ .engine = @import("engine.zig").VtEngine.from(VtAdapter, &worker.vt), .text_slot = &worker.text };
    const owner = worker.options.operation_key.?.owner.session;
    try std.testing.expect(try worker.notificationPublication(owner) == null);
    _ = try worker.io.feed.feedAndPublish("one", 100);
    const first = (try worker.notificationPublication(owner)).?;
    try std.testing.expect(first.at_tail);
    _ = try worker.io.feed.feedAndPublish("two", 101);
    try std.testing.expect(try worker.notificationPublication(owner) == null);
    worker.io.feed.publishCurrentText(110);
    try std.testing.expectEqual(@as(u64, 2), (try worker.notificationPublication(owner)).?.output_sequence);
    _ = try worker.io.feed.feedAndPublish("\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6", 120);
    try worker.vt.scrollToRow(0);
    try std.testing.expect(try worker.notificationPublication(owner) == null);
    var scratch: [4096]u8 = undefined;
    _ = (try worker.text.take(0, &scratch)).?;
    worker.io.feed.publishCurrentText(130);
    try std.testing.expect(!(try worker.notificationPublication(owner)).?.at_tail);
    try worker.vt.scroll(.bottom);
    worker.io.feed.publishCurrentText(140);
    try std.testing.expect((try worker.notificationPublication(owner)).?.at_tail);
    var wrong = owner;
    wrong.generation += 1;
    try std.testing.expectError(error.StaleOwner, worker.notificationPublication(wrong));
    worker.replay.invalidate();
    try std.testing.expectError(error.TerminalClosed, worker.notificationPublication(owner));
}

test "notification SSH snapshot retains actual parser facts for only the live operation owner" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    const original = worker.options.operation_key.?;
    const owner = original.owner.session;
    const baseline = try worker.notificationSnapshot(owner);
    try std.testing.expect(baseline.owner.eql(owner));
    try std.testing.expectEqual(@as(u64, 0), baseline.output_sequence);
    try std.testing.expectEqual(@as(u64, 0), baseline.bell_count);
    _ = try worker.vt.feed("\x1b]0;title\x07");
    _ = try worker.vt.feed("\x07\x07output");
    const first = try worker.notificationSnapshot(owner);
    try std.testing.expectEqual(@as(u64, 2), first.output_sequence);
    try std.testing.expectEqual(@as(u64, 2), first.bell_count);
    try std.testing.expectEqualDeep(first, try worker.notificationSnapshot(owner));
    worker.replay.ended(&worker.input);
    try std.testing.expectEqualDeep(first, try worker.notificationSnapshot(owner));
    var next = original;
    next.owner.session = try owner.nextGeneration();
    next.operation_id += 1;
    next.attempt_id = 2;
    try worker.replay.authorize(original, next);
    try std.testing.expectError(error.StaleOwner, worker.notificationSnapshot(owner));
    const successor = try worker.notificationSnapshot(next.owner.session);
    try std.testing.expect(successor.owner.eql(next.owner.session));
    try std.testing.expectEqual(first.output_sequence, successor.output_sequence);
    try std.testing.expectEqual(first.bell_count, successor.bell_count);
    _ = try worker.vt.feed("new\x07");
    const latest = try worker.notificationSnapshot(next.owner.session);
    try std.testing.expectEqual(@as(u64, 3), latest.output_sequence);
    try std.testing.expectEqual(@as(u64, 3), latest.bell_count);
    worker.invalidateInput();
    try std.testing.expectError(error.TerminalClosed, worker.notificationSnapshot(next.owner.session));
}

test "startup and initial input wait for attached and are consumed once" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.startup_input = try encodeStartupInput(std.testing.allocator, &.{"printf ready"}, "cd /tmp\n");
    defer std.testing.allocator.free(worker.startup_input);
    try worker.pushInputFrom("pwd\n", .ordinary);
    try std.testing.expectError(error.DisconnectedApplicationInput, worker.pushInput("APP\n"));
    try worker.enqueueStartupIfReady(2 * std.time.ns_per_s, 0);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    worker.markAttached();
    try worker.enqueueStartupIfReady(2 * std.time.ns_per_s, 0);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("printf ready\ncd /tmp\npwd\n", worker.input.drain(&buffer));
    worker.markAttached();
    try worker.enqueueStartupIfReady(3 * std.time.ns_per_s, 0);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
}

test "reconnect refreshes configured commands and initialization without retaining launch input" {
    var worker: SshWorker = undefined;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.allocator = std.testing.allocator;
    worker.startup_input = try encodeStartupInput(worker.allocator, &.{"old command"}, "one-time input\n");
    defer worker.allocator.free(worker.startup_input);
    try worker.configureStartup(.{ .startup_commands = &.{ "cd /tmp", "export READY=1" }, .auto_shell_integration = false });
    try std.testing.expect(!worker.auto_shell_integration);
    try std.testing.expectEqualStrings("cd /tmp\nexport READY=1\n", worker.startup_input);
    try std.testing.expectEqual(worker.startup_input.len, worker.startup_commands_input_len);
    try worker.configureStartup(.{ .auto_shell_integration = true });
    try std.testing.expect(worker.auto_shell_integration);
    try std.testing.expectEqual(@as(usize, 0), worker.startup_input.len);
}

test "quiet initializer failure keeps business input gated through restoration and cancels its receiver once" {
    var worker: SshWorker = undefined;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.shell_execution = ShellExecution.Bridge.init(std.testing.allocator, worker.options.operation_key.?.owner.session);
    defer worker.shell_execution.?.deinit();
    const chunks = [_][]u8{ @constCast("receiver\n"), @constCast("payload\n") };
    worker.shell_initializer_chunks = &chunks;
    worker.shell_initializer_index = 1;
    worker.shell_initializer_failed = true;
    worker.shell_initializer_expected = null;
    worker.startup_input = @constCast("DO_NOT_SEND_BUSINESS\n");
    worker.io.write_len = 0;
    try worker.recoverShellInitialization();
    try std.testing.expect(worker.startup_pending.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    try worker.finishShellAttachFailure();
    try std.testing.expect(worker.startup_pending.load(.acquire));
    worker.shell_execution.?.initialization_ack = 1;
    worker.shell_execution.?.initialization_nonce = @splat('a');
    worker.io.write_len = 2;
    try worker.recoverShellInitialization();
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    worker.io.write_len = 0;
    try worker.input.push("old suffix");
    try worker.recoverShellInitialization();
    try std.testing.expectEqual(@as(usize, 10), worker.input.pending());
    try worker.input.consume(10);
    try worker.recoverShellInitialization();
    try worker.recoverShellInitialization();
    var bytes: [35]u8 = undefined;
    try std.testing.expectEqualStrings("\x03\naaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", worker.input.drain(&bytes));
    try worker.recoverShellInitialization();
    try std.testing.expect(worker.startup_pending.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    worker.shell_execution.?.initialization_restored = true;
    try worker.recoverShellInitialization();
    try std.testing.expect(worker.startup_pending.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    try worker.input.push("marker tail");
    worker.io.write_len = 1;
    try worker.finishShellAttachFailure();
    try std.testing.expect(worker.startup_pending.load(.acquire));
    try worker.input.consume(worker.input.pending());
    try worker.finishShellAttachFailure();
    try std.testing.expect(worker.startup_pending.load(.acquire));
    worker.io.write_len = 0;
    try worker.finishShellAttachFailure();
    try std.testing.expect(!worker.startup_pending.load(.acquire));
}

test "reconnected shell resets owner nonce ACK and excludes one-time initial input" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.allocator = a;
    worker.execution_mutex = .unlocked;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.io.stream_offset = 42;
    worker.startup_input = @constCast("ONE_TIME_INITIAL_INPUT\n");
    worker.initial_input_allowed = false;
    worker.options.operation_key.?.owner.session.generation += 1;
    worker.replay.configure(worker.options.operation_key, true, false);
    try worker.resetShellInitialization(true);
    defer {
        worker.shell_execution.?.deinit();
        for (worker.shell_initializer_chunks) |chunk| a.free(chunk);
        if (worker.shell_initializer_chunks.len != 0) a.free(worker.shell_initializer_chunks);
    }
    const nonce = worker.shell_execution.?.initialization_nonce.?;
    worker.shell_execution.?.initialization_ack = 17;
    worker.shell_execution.?.initialization_restored = true;
    try worker.resetShellInitialization(true);
    try std.testing.expect(!std.mem.eql(u8, &nonce, &worker.shell_execution.?.initialization_nonce.?));
    try std.testing.expectEqual(@as(u64, 0), worker.shell_execution.?.initialization_ack);
    try std.testing.expect(!worker.shell_execution.?.initialization_restored);
    try std.testing.expectEqual(@as(u64, 2), worker.shell_execution.?.snapshot.owner.generation);
    try std.testing.expectEqual(@as(u64, 42), worker.shell_execution.?.raw_received);
    try worker.resetShellInitialization(false);
    try std.testing.expectEqual(@as(usize, 0), worker.shell_initializer_chunks.len);
    try std.testing.expect(worker.auto_shell_integration); // transient override
    worker.markAttached();
    try worker.enqueueStartupIfReady(2 * std.time.ns_per_s, 0);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    try std.testing.expect(!worker.startup_pending.load(.acquire));
}

test "reconnect discards one-time initial input and waits for new attachment" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.startup_input = @constCast("never-replay\n");
    worker.disconnectInput();
    var next = worker.options.operation_key.?;
    next.owner.session.generation += 1;
    next.operation_id += 1;
    next.attempt_id = 2;
    try worker.replay.authorize(worker.options.operation_key.?, next);
    worker.options.operation_key = next;
    try worker.resumeInputAfterReconnect();
    try worker.pushInputFrom("explicit input\n", .ordinary);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    worker.markAttached();
    _ = try worker.replay.attached(&worker.input, next, replay_mod.InputMode.from(worker.vt.snapshot().modes));
    try worker.enqueueStartupIfReady(2 * std.time.ns_per_s, 0);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("explicit input\n", worker.input.drain(&buffer));
}

test "reconnect resets retained VT modes and publishes visible cursor before new remote bytes" {
    const a = std.testing.allocator;
    const StubChannel = struct {
        fn read(_: *anyopaque, _: []u8) !@import("worker_io.zig").Read {
            return .would_block;
        }
        fn write(_: *anyopaque, bytes: []const u8) !usize {
            return bytes.len;
        }
    };
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.text = try TextSlot.init(a, 4096);
    defer worker.text.deinit(a);
    worker.text.enableStructured();
    var stub: StubChannel = .{};
    var rx: [64]u8 = undefined;
    var tx: [64]u8 = undefined;
    const reader: @import("worker_io.zig").ChannelReader = .{ .ctx = &stub, .read_fn = StubChannel.read };
    const writer: @import("channel_pump.zig").ChannelWriter = .{ .ctx = &stub, .write_fn = StubChannel.write };
    worker.io = .{
        .feed = .{ .engine = @import("engine.zig").VtEngine.from(VtAdapter, &worker.vt), .text_slot = &worker.text },
        .input = &worker.input,
        .reader = reader,
        .writer = writer,
        .read_buffer = &rx,
        .write_buffer = &tx,
    };
    const clean_modes = worker.vt.snapshot().modes;
    _ = try worker.io.feed.feedAndPublish("Running Base Benchmark 0/1\x1b[?25l\x1b[?1049h\x1b[?1000h\x1b[?2026h\x1b[?1h\x1b[38;2;255", 100);
    const before = worker.vt.snapshot();
    try std.testing.expect(!before.cursor.visible);
    try std.testing.expect(before.modes.alternate_screen);
    try std.testing.expect(before.modes.synchronized_output);
    try std.testing.expectEqual(@as(@TypeOf(before.modes.mouse_tracking), .normal), before.modes.mouse_tracking);

    worker.resetRetainedTerminalForReconnect(reader, writer);

    const after = worker.vt.snapshot();
    try std.testing.expect(after.cursor.visible);
    try std.testing.expectEqualDeep(clean_modes, after.modes);
    try std.testing.expectEqual(before.output_sequence, after.output_sequence);
    try std.testing.expectEqual(before.activity_sequence, after.activity_sequence);
    try std.testing.expectEqual(before.bell_count, after.bell_count);
    try std.testing.expectEqualDeep(replay_mod.InputMode.from(clean_modes), replay_mod.InputMode.from(after.modes));

    const published = try worker.text.projections.acquire();
    defer published.release();
    try std.testing.expect(published.projection.cursor.visible);
    try std.testing.expectEqualDeep(clean_modes, published.projection.modes);
    try std.testing.expect(!worker.io.feed.republish_pending);

    const text = try worker.vt.searchText(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Running Base Benchmark 0/1") != null);
}

test "resetRetainedTerminalForReconnect holds execution_mutex across output filter finish" {
    const Stub = struct {
        saw_locked: bool = false,
        called: bool = false,
        fn read(_: *anyopaque, _: []u8) !@import("worker_io.zig").Read {
            return .would_block;
        }
        fn write(_: *anyopaque, bytes: []const u8) !usize {
            return bytes.len;
        }
        fn feed(_: *anyopaque, _: *@import("worker_io.zig").WorkerIo, _: []const u8) !void {}
        fn finish(raw: *anyopaque, _: *@import("worker_io.zig").WorkerIo) !void {
            const w: *SshWorker = @ptrCast(@alignCast(raw));
            const acquired = w.execution_mutex.tryLock();
            if (acquired) w.execution_mutex.unlock();
            probe_saw_locked = !acquired;
            probe_called = true;
        }
        var probe_saw_locked: bool = false;
        var probe_called: bool = false;
    };
    Stub.probe_saw_locked = false;
    Stub.probe_called = false;
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.text = try TextSlot.init(a, 4096);
    defer worker.text.deinit(a);
    worker.text.enableStructured();
    var stub: Stub = .{};
    var rx: [64]u8 = undefined;
    var tx: [64]u8 = undefined;
    const reader: @import("worker_io.zig").ChannelReader = .{ .ctx = &stub, .read_fn = Stub.read };
    const writer: @import("channel_pump.zig").ChannelWriter = .{ .ctx = &stub, .write_fn = Stub.write };
    worker.io = .{
        .feed = .{ .engine = @import("engine.zig").VtEngine.from(VtAdapter, &worker.vt), .text_slot = &worker.text },
        .input = &worker.input,
        .reader = reader,
        .writer = writer,
        .read_buffer = &rx,
        .write_buffer = &tx,
        .output_filter = .{ .context = &worker, .feed = Stub.feed, .finish = Stub.finish },
    };
    worker.resetRetainedTerminalForReconnect(reader, writer);
    try std.testing.expect(Stub.probe_called);
    try std.testing.expect(Stub.probe_saw_locked);
    try std.testing.expect(worker.execution_mutex.tryLock());
    worker.execution_mutex.unlock();
}

test "reconnect restarts configured commands before buffered input and drops old queue suffixes" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.startup_input = @constCast("configured command\none-time input\n");
    worker.startup_commands_input_len = "configured command\n".len;
    worker.markAttached();
    try worker.enqueueStartupIfReady(2 * std.time.ns_per_s, 0);
    try worker.input.consume(4);
    try worker.pushInputFrom("explicit queued input\n", .ordinary);
    try worker.pushInputFrom("old approved paste\n", .paste);
    worker.disconnectInput();
    var next = worker.options.operation_key.?;
    next.owner.session.generation += 1;
    next.operation_id += 1;
    next.attempt_id = 2;
    try worker.replay.authorize(worker.options.operation_key.?, next);
    worker.options.operation_key = next;
    try worker.resumeInputAfterReconnect();
    worker.markAttached();
    try worker.enqueueStartupIfReady(3 * std.time.ns_per_s, 0);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("configured command\nexplicit queued input\n", worker.input.drain(&buffer));
    try worker.enqueueStartupIfReady(4 * std.time.ns_per_s, 0);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    try std.testing.expectEqual(@as(usize, 4), worker.inputSnapshot().uncertain);
}

test "full startup queue defers ordinary handoff without failing the transport" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    var startup: [256]u8 = @splat('s');
    worker.startup_input = &startup;
    try worker.pushInputFrom("中", .ordinary);
    worker.markAttached();
    try worker.enqueueStartupIfReady(2 * std.time.ns_per_s, 0);
    try std.testing.expectEqual(startup.len, worker.input.pending());
    try worker.input.consume(startup.len);
    try std.testing.expect(try worker.replay.attached(&worker.input, worker.options.operation_key, replay_mod.InputMode.from(worker.vt.snapshot().modes)));
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualStrings("中", worker.input.drain(&bytes));
}

test "AI legacy SSH selection capture freezes actual VT bytes original owner version and releases anchors" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    _ = try worker.vt.feed("ZW_SSH_CAPTURE_ORIGINAL\r\nsecond");
    const owner = worker.options.operation_key.?.owner.session;
    const version = worker.vt.snapshot().version;
    const range: @import("engine.zig").Selection = .{ .start_row = 0, .start_col = 0, .end_row = 0, .end_col = 22 };
    var captured = try worker.captureAiSelection(a, owner, range, version);
    defer captured.deinit();
    try std.testing.expectEqualStrings("ZW_SSH_CAPTURE_ORIGINAL", captured.bytes);
    try std.testing.expect(captured.owner.eql(owner));
    try std.testing.expectEqual(version, captured.source_version);
    try std.testing.expect(captured.selection.start.owner.eql(owner));
    try std.testing.expect(captured.selection.end.owner.eql(owner));
    try std.testing.expect(captured.selection.start.id != 0 and captured.selection.end.id != 0);
    try std.testing.expectEqual(@as(usize, 0), worker.vt.view_store.refs.items.len);
    var reference = try @import("../ai/terminal_text_attachments.zig").createSelection(a, .{ .owner = captured.owner, .source_name = "original SSH", .source_version = captured.source_version, .selected_rows = captured.selected_rows, .selection = captured.selection, .legacy_range = range }, captured.bytes, 1234);
    defer reference.release();
    var sent = reference.retain();
    defer sent.release();
    try std.testing.expect(sent.content().?.source.terminal.owner.eql(owner));
    try std.testing.expectEqual(version, sent.content().?.source.terminal.origin.selection.source_version);
    try std.testing.expectEqualDeep(range, sent.content().?.source.terminal.origin.selection.legacy_range.?);
    _ = try worker.vt.feed(" changed");
    try std.testing.expectEqualStrings("ZW_SSH_CAPTURE_ORIGINAL", sent.content().?.bytes);
    try std.testing.expectEqualStrings("ZW_SSH_CAPTURE_ORIGINAL", captured.bytes);
    try std.testing.expectError(error.StaleSelection, worker.captureAiSelection(a, owner, range, version));
    try std.testing.expectError(error.StaleOwner, worker.captureAiSelection(a, try owner.nextGeneration(), range, worker.vt.snapshot().version));
    try std.testing.expectEqual(@as(usize, 0), worker.vt.view_store.refs.items.len);
}

test "current directory request clears stale paths and consumes a fresh shell report" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    try inputTestWorker(&worker);
    defer deinitInputTestWorker(&worker);
    worker.vt.configureCwdTracking();
    worker.replay.configure(worker.options.operation_key, true, true);
    _ = try worker.vt.feed("\x1b]7;file://localhost/old\x07");
    try worker.requestCurrentDirectory();
    try std.testing.expect((try worker.copyCwd(std.testing.allocator)) == null);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(current_directory_command, worker.input.drain(&buffer));
    _ = try worker.vt.feed("\x1b]7;\x07\x1b]7;file://localhost/srv/a%20b%25c\x07");
    const path = (try worker.copyCwd(std.testing.allocator)).?;
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/srv/a b%c", path);
}

test "live scrollback requests apply to existing SSH engine and zero removes the limit" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    worker.vt = try VtAdapter.init(a, 4, 80);
    defer worker.vt.destroy();
    worker.pending_scrollback_limit = .init(0);
    worker.wakeup = try @import("../platform/wakeup.zig").Wakeup.init();
    defer worker.wakeup.deinit();
    var text = try TextSlot.init(a, TextSlot.default_capacity);
    defer text.deinit(a);
    worker.io.feed = .{ .engine = @import("engine.zig").VtEngine.from(VtAdapter, &worker.vt), .text_slot = &text };
    try worker.vt.setScrollbackLimit(0);
    for (0..3000) |i| {
        var buffer: [32]u8 = undefined;
        _ = try worker.vt.feed(try std.fmt.bufPrint(&buffer, "live-row-{d}\r\n", .{i}));
    }
    worker.requestScrollbackLimit(128);
    try worker.applyPendingScrollbackLimit();
    var limited = try worker.vt.copyProjection(a);
    defer limited.deinit(a);
    try std.testing.expect(limited.scrollback.total_rows < 3000);
    worker.requestScrollbackLimit(0);
    try worker.applyPendingScrollbackLimit();
    for (0..3000) |i| {
        var buffer: [32]u8 = undefined;
        _ = try worker.vt.feed(try std.fmt.bufPrint(&buffer, "after-row-{d}\r\n", .{i}));
    }
    var unlimited = try worker.vt.copyProjection(a);
    defer unlimited.deinit(a);
    try std.testing.expect(unlimited.scrollback.total_rows >= 3000);
}

test "queued RTT gets the next channel-open turn under continuous forwarding" {
    const ConnectionDetails = @import("../proto/ssh/connection_details.zig");
    const key: ConnectionDetails.OperationKey = .{ .owner = .{ .session = .{ .session_id = @fromBackingInt(7) } }, .operation_id = 2, .attempt_id = 1 };
    var store: ConnectionDetails.Store = .{};
    try store.begin(key, 1, .session);
    store.negotiated(key, 0, .{});
    // No native call is reached: the existing forward owns the open slot.
    var session: Session = .{ .state = .active, .handle = @ptrFromInt(16), .resource_key = key, .connection_details = &store };
    const first: Session.OpenTicket = .{ .kind = .forward, .id = 10 };
    const next: Session.OpenTicket = .{ .kind = .forward, .id = 11 };
    try std.testing.expect(session.claimChannelOpen(first));
    const id = try store.request(key, null, 1500);
    try session.stepRtt(1);
    try std.testing.expectEqual(.waiting, session.rtt.?.phase);
    try std.testing.expect(session.claimChannelOpen(first));
    session.finishChannelOpen(first);
    // The forwarding loop must yield before admitting its next client.
    try std.testing.expect(!session.claimChannelOpen(next));
    try std.testing.expect(!session.claimChannelOpen(.{ .kind = .exec, .id = 12 }));
    const sample: Session.OpenTicket = .{ .kind = .rtt, .id = id };
    try std.testing.expect(session.claimChannelOpen(sample));
    try std.testing.expect(!session.claimChannelOpen(next));
    try store.cancel(key, id);
    try session.stepRtt(2);
    try std.testing.expect(session.claimChannelOpen(next));
}

test "queued RTT expires without disturbing the current channel owner" {
    const Details = @import("../proto/ssh/connection_details.zig");
    const key: Details.OperationKey = .{ .owner = .{ .session = .{ .session_id = @fromBackingInt(7) } }, .operation_id = 2, .attempt_id = 1 };
    var store: Details.Store = .{};
    try store.begin(key, 1, .session);
    store.negotiated(key, 0, .{});
    var session: Session = .{ .state = .active, .handle = @ptrFromInt(16), .resource_key = key, .connection_details = &store };
    const owner: Session.OpenTicket = .{ .kind = .exec, .id = 10 };
    try std.testing.expect(session.claimChannelOpen(owner));
    const id = try store.request(key, null, 1500);
    try session.stepRtt(1);
    try session.stepRtt(1500 * std.time.ns_per_ms + 1);
    const sample = (try store.snapshot(key)).hops[0].rtt_sample.?;
    try std.testing.expectEqual(id, sample.request_id);
    try std.testing.expectEqual(.unavailable, sample.status);
    try std.testing.expectEqual(.timed_out, sample.reason.?);
    try std.testing.expectEqual(.released, sample.cleanup);
    try std.testing.expect(sample.started_ns == null and sample.duration_ms == null);
    try std.testing.expect(session.rtt == null);
    try std.testing.expectEqual(owner, session.channel_open.?);
}

test "SSH reuse request does not block behind a reconnect owner" {
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    worker.native_mutex = .unlocked;
    worker.rebuilding = .init(true);
    try std.testing.expect(worker.native_mutex.tryLock());
    defer worker.native_mutex.unlock();
    try std.testing.expectError(error.WorkerBusy, worker.reuseConnection());
}

test "shared shell EOF waits for the native owner before observing released transport" {
    const Group = @import("shared_ssh_connection.zig").Connection;
    const Probe = struct {
        worker: *SshWorker,
        entered: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.entered.store(true, .release);
            self.worker.step(0) catch |err| {
                self.failure = err;
            };
            self.done.store(true, .release);
        }
    };
    var group: Group = .{ .allocator = std.testing.allocator, .library = .{ .active = false }, .native = .{ .state = .closed } };
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    worker.native_mutex = .unlocked;
    worker.shared_connection = &group;
    worker.text.projection_requested = .init(false);
    worker.pending_scrollback_limit = .init(0);
    worker.forward_count = 0;
    worker.loop_active = true;
    worker.io.closed = true;
    // No native handle may be inspected: another borrower already released it.
    var probe: Probe = .{ .worker = &worker };
    group.lock();
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&probe});
    while (!probe.entered.load(.acquire)) std.atomic.spinLoopHint();
    var delay: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&delay, null);
    const waited = !probe.done.load(.acquire);
    group.broken = true;
    group.unlock();
    thread.join();
    try std.testing.expect(waited);
    try std.testing.expectEqual(error.SharedTransportLost, probe.failure.?);
}

test "history SSH applied resize is ordered with output and keeps original geometry" {
    const a = std.testing.allocator;
    var worker: SshWorker = undefined;
    worker.execution = null;
    worker.shell_execution = null;
    worker.shell_initializer_chunks = &.{};
    worker.shell_initializer_index = 0;
    worker.shell_initializer_expected = null;
    worker.shell_initializer_deadline = 0;
    worker.shell_initializer_started = 0;
    worker.shell_initializer_failed = false;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    worker.timeline = try Timeline.init(a, 16, 4096);
    defer worker.timeline.deinit();
    worker.recording_initial_cols = 80;
    worker.recording_initial_rows = 24;
    worker.io.timeline = &worker.timeline;
    worker.io.stream_offset = 6;
    try worker.timeline.append(0, 0, "before");
    worker.recordAppliedResize(120, 30);
    try worker.timeline.append(worker.timeline.events.items[1].timestamp_ms + 1, 6, "after");
    try std.testing.expectEqual(@as(usize, 3), worker.timeline.eventCount());
    try std.testing.expectEqualStrings("120x30", worker.timeline.events.items[1].payload);
    try std.testing.expectEqual(@as(u64, 6), worker.timeline.events.items[1].stream_offset);
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try worker.timeline.exportCast(&writer, worker.recording_initial_cols, worker.recording_initial_rows);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "{\"version\":2,\"width\":80,\"height\":24}"));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"r\",\"120x30\"") != null);
    var decoded = try @import("../ui/history_cast.zig").load(a, writer.buffered());
    defer decoded.deinit();
    const frame = @import("text_frame.zig");
    try std.testing.expectEqual(@as(u16, 80), frame.decode(decoded.frames.items[0].wire).?.cols);
    try std.testing.expectEqual(@as(u16, 120), frame.decode(decoded.frames.items[1].wire).?.cols);
    try std.testing.expect(std.mem.indexOf(u8, frame.decode(decoded.latest().?.wire).?.text, "beforeafter") != null);
}

fn executionNow() i64 {
    return @intCast(@divTrunc(realtime.monotonicNs(), std.time.ns_per_ms));
}

test {
    _ = ShellExecution;
}

test "readonly verification SSH terminal exact lookup never substitutes the current execution or advances its lease" {
    const a = std.testing.allocator;
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(7), .generation = 3 };
    const current = identity.ExecutionId.generate();
    const original = identity.ExecutionId.generate();
    // This isolated observation uses only the mutex and the two bridge slots.
    var worker: SshWorker = undefined;
    worker.execution_mutex = .unlocked;
    worker.execution = null;
    worker.shell_execution = ShellExecution.Bridge.init(a, owner);
    defer worker.shell_execution.?.deinit();
    const shell = &worker.shell_execution.?;
    shell.snapshot.execution_id = current;
    shell.snapshot.state = .running;
    shell.snapshot.remote_effect_unknown = true;
    shell.snapshot.revision = 12;
    shell.active = true;
    shell.start_pending = true;
    shell.lease.expires_at = 0;
    const before = shell.snapshot;
    const old_lease = shell.lease;
    try std.testing.expectError(error.ExecutionNotFound, worker.observeExecution(original));
    const seen = try worker.observeExecution(current);
    try std.testing.expect(std.meta.eql(before, seen));
    try std.testing.expect(std.meta.eql(before, shell.snapshot));
    try std.testing.expect(std.meta.eql(old_lease, shell.lease));
    try std.testing.expect(shell.active and shell.start_pending);
    const retained = try a.create(ShellExecution.Bridge);
    retained.* = ShellExecution.Bridge.init(a, owner);
    retained.snapshot.execution_id = original;
    retained.snapshot.state = .outcome_unknown;
    retained.snapshot.remote_effect_unknown = true;
    try shell.contexts.append(a, retained);
    const historical = try worker.observeExecution(original);
    try std.testing.expect(historical.execution_id.?.eql(original));
    try std.testing.expect(historical.state == .outcome_unknown and historical.remote_effect_unknown);
    try std.testing.expect(worker.execution_mutex.tryLock());
    defer worker.execution_mutex.unlock();
    try std.testing.expectError(error.WorkerBusy, worker.observeExecution(original));
}
