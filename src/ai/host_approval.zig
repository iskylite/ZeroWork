//! Independent host approvals. No SessionHandle, UI pointer, borrowed invocation
//! string or Bridge lock crosses this worker/main-thread mailbox.
const std = @import("std");
const host = @import("host_tools.zig");
const provider = @import("provider.zig");
const fetch = @import("fetch_url.zig");
/// User decisions have no clock expiry; live identity and policy gates still apply.
pub const waiting_expiry_ms: i64 = std.math.maxInt(i64);
pub const routing = @import("execution_routing.zig");
pub const RouteSelection = struct {
    proposed: routing.Route,
    choice: routing.Choice,
    target: @import("../host/identity.zig").SessionHandle,
    selectable: bool = false,
    reason: []const u8 = "",
};
pub const SubjectKind = enum { network_url, lifecycle, terminal_command, mcp, local_file, notes };
pub const new_terminal_confirmation = "创建工作终端前会另行确认。";
/// Display data comes from a trusted preflight, never an authorization decision.
/// The owner still checks lifecycle grants, execution modes and live targets.
pub const Subject = struct {
    human_review: bool = false,
    reconfirmation: bool = false,
    kind: SubjectKind,
    target: []const u8,
    detail: []const u8,
    impact: []const u8 = "",
    route: ?RouteSelection = null,
    /// Trusted semantic state bound to approval; never displayed as UI copy.
    evidence_hash: ?[32]u8 = null,
};
fn Fixed(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: usize = 0,
        fn init(value: []const u8) !@This() {
            if (value.len > capacity or !std.unicode.utf8ValidateSlice(value)) return error.InvalidHostApproval;
            var self: @This() = .{ .len = value.len };
            @memcpy(self.bytes[0..value.len], value);
            return self;
        }
        pub fn text(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}
/// A value snapshot owns all its text. Safe to copy while the worker cancels.
pub const Snapshot = struct {
    evidence_hash: ?[32]u8 = null,
    kind: SubjectKind,
    route: ?struct { proposed: routing.Route, choice: routing.Choice, target: @import("../host/identity.zig").SessionHandle, selectable: bool, reason: Fixed(1024) } = null,
    target: Fixed(8192),
    detail: Fixed(65534),
    impact: Fixed(2048),
    context: host.Context,
    authority: provider.ToolAuthority,
    sequence: u64,
    operation_id: u64,
    turn_id: u64,
    arguments_hash: [32]u8,
    canonical_arguments_hash: [32]u8,
    tool: Fixed(provider.max_tool_name_bytes),
    call: Fixed(provider.max_tool_call_id_bytes),
    requested_url: Fixed(8192),
    canonical_url: Fixed(8192),
    network_policy_revision: u64,
    created_at_ms: i64,
    expires_at_ms: i64,
    expired: bool = false,
    requires_user_input: bool = false,
    reconfirmation: bool = false,
};
pub const Permit = struct { sequence: u64, arguments_hash: [32]u8 };
const permission = @import("permission.zig");
const State = enum { pending, approved, rejected };
const Entry = struct { snapshot: Snapshot, state: State = .pending, policy_approved: bool = false };
pub const Broker = struct {
    mutex: std.atomic.Mutex = .unlocked,
    execution_route: routing.State = .{},
    live_context: ?host.Context = null,
    network_policy_revision: u64 = 0,
    sequence: u64 = 0,
    stopped: bool = false,
    entry: ?Entry = null,
    permission_policy: ?permission.Engine = null,
    /// Tests may inject a monotonic clock; production uses the native clock.
    clock_context: ?*anyopaque = null,
    clock: *const fn (?*anyopaque) i64 = monotonicMs,

    fn lock(self: *Broker) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    fn now(self: *Broker) i64 {
        return self.clock(self.clock_context);
    }
    pub fn configure(self: *Broker, context: host.Context, network_policy_revision: u64) !void {
        try context.validate();
        try self.execution_route.configure(context);
        if (network_policy_revision == 0) return error.InvalidHostAuthority;
        self.lock();
        defer self.mutex.unlock();
        if (self.live_context == null or !self.live_context.?.eql(context) or self.network_policy_revision != network_policy_revision) {
            self.entry = null;
            self.permission_policy = null;
        }
        self.live_context = context;
        self.network_policy_revision = network_policy_revision;
        self.stopped = false;
    }
    /// One live permission mode governs command, input, lifecycle and URL
    /// approval. Exact target/argument permits and user decisions are preserved.
    pub fn updatePermissionPolicy(self: *Broker, engine: permission.Engine) void {
        self.lock();
        defer self.mutex.unlock();
        self.permission_policy = engine;
        self.reconsiderLocked();
    }
    fn reconsiderLocked(self: *Broker) void {
        const entry = if (self.entry) |*value| value else return;
        if (entry.state == .rejected or (entry.state == .approved and !entry.policy_approved)) return;
        const policy = self.permission_policy orelse return;
        const saved = &entry.snapshot;
        const route_decided = if (saved.route) |route| !route.selectable and route.choice.route == route.proposed else true;
        const automatic = policy.mode == .auto and route_decided and !saved.requires_user_input and switch (saved.kind) {
            .network_url, .lifecycle, .mcp, .local_file, .notes => true,
            .terminal_command => blk: {
                const tool = saved.tool.text();
                if (!std.mem.eql(u8, tool, "host.run_in_terminal") and !std.mem.eql(u8, tool, "run_command") and !std.mem.eql(u8, tool, "host.send_execution_input") and !std.mem.eql(u8, tool, "host.attach_shell")) break :blk false;
                break :blk true;
            },
        };
        if (automatic) {
            // This exact host-issued permit still passes the normal target,
            // command hash, scope and dispatch checks. It is not a user grant
            // that can be carried into a different execution route.
            entry.state = .approved;
            entry.policy_approved = true;
            saved.created_at_ms = self.now();
            saved.expires_at_ms = waiting_expiry_ms;
        } else if (entry.policy_approved) {
            entry.state = .pending;
            entry.policy_approved = false;
        }
    }
    /// Main thread and Stop/close may call this without joining the worker.
    /// Invalidate granted permits too, so cancellation cannot leave a live grant.
    pub fn stop(self: *Broker) void {
        self.lock();
        defer self.mutex.unlock();
        self.stopped = true;
        self.entry = null;
        self.execution_route.clear();
    }
    /// Publish one precise URL approval. Exposed for cooperative schedulers;
    /// ordinary worker users should call request() below.
    pub fn begin(self: *Broker, invocation: host.Invocation, exact_url: []const u8, network_revision: u64, allocator: std.mem.Allocator) !Permit {
        return self.beginSubject(invocation, .{ .kind = .network_url, .target = exact_url, .detail = exact_url }, network_revision, allocator);
    }
    pub fn beginSubject(self: *Broker, invocation: host.Invocation, subject: Subject, policy_revision: u64, allocator: std.mem.Allocator) !Permit {
        if (subject.target.len == 0 or subject.detail.len == 0 or invocation.tool_id.len == 0 or invocation.call_id.len == 0) return error.InvalidHostApproval;
        switch (subject.kind) {
            .network_url => if (invocation.authority != .local_network_read or !fetch.supports(invocation.tool_id)) return error.InvalidHostApproval,
            .mcp => if (invocation.authority != .conversation_context or (!std.mem.eql(u8, invocation.tool_id, "host.mcp_catalog") and !std.mem.eql(u8, invocation.tool_id, "host.mcp_call") and !std.mem.eql(u8, invocation.tool_id, "host.mcp_request"))) return error.InvalidHostApproval,
            .notes => if (invocation.authority != .conversation_context or (!std.mem.eql(u8, invocation.tool_id, "host.notes_create") and !std.mem.eql(u8, invocation.tool_id, "host.notes_update") and !std.mem.eql(u8, invocation.tool_id, "host.notes_edit") and !std.mem.eql(u8, invocation.tool_id, "host.notes_import_image") and !std.mem.eql(u8, invocation.tool_id, "host.notes_create_version") and !std.mem.eql(u8, invocation.tool_id, "host.notes_restore_version"))) return error.InvalidHostApproval,
            .lifecycle => if (invocation.authority != .lifecycle) return error.InvalidHostApproval,
            .terminal_command => if (invocation.authority != .execution_control) return error.InvalidHostApproval,
            .local_file => if (invocation.authority != .local_files or subject.evidence_hash == null or !std.fs.path.isAbsolute(subject.target) or std.mem.indexOfScalar(u8, subject.target, 0) != null or
                (!std.mem.eql(u8, invocation.tool_id, "host.local_write_text") and !std.mem.eql(u8, invocation.tool_id, "host.local_edit_text") and
                    !std.mem.eql(u8, invocation.tool_id, "host.local_delete") and !std.mem.eql(u8, invocation.tool_id, "host.local_move"))) return error.InvalidHostApproval,
        }
        if (subject.route != null and subject.kind != .terminal_command) return error.InvalidHostApproval;
        const args = invocation.arguments;
        if (args != .object) return error.InvalidHostApproval;
        if (subject.kind == .notes) {
            const library_id = args.object.get("library_id") orelse return error.InvalidHostApproval;
            if (library_id != .string) return error.InvalidHostApproval;
            _ = @import("../host/identity.zig").NoteLibraryId.parse(library_id.string) catch return error.InvalidHostApproval;
            if (std.mem.eql(u8, invocation.tool_id, "host.notes_update") or std.mem.eql(u8, invocation.tool_id, "host.notes_edit") or std.mem.eql(u8, invocation.tool_id, "host.notes_create_version") or std.mem.eql(u8, invocation.tool_id, "host.notes_restore_version")) {
                const note_id = args.object.get("note_id") orelse return error.InvalidHostApproval;
                if (note_id != .string) return error.InvalidHostApproval;
                _ = @import("../host/identity.zig").NoteId.parse(note_id.string) catch return error.InvalidHostApproval;
            } else if (std.mem.eql(u8, invocation.tool_id, "host.notes_import_image")) {
                if (args.object.get("note_id")) |note_id| if (note_id != .null) {
                    if (note_id != .string) return error.InvalidHostApproval;
                    _ = @import("../host/identity.zig").NoteId.parse(note_id.string) catch return error.InvalidHostApproval;
                };
            }
        }
        if (subject.kind == .network_url) {
            if (args.object.count() != 1) return error.InvalidHostApproval;
            const argument = args.object.get("url") orelse return error.InvalidHostApproval;
            if (argument != .string or !std.mem.eql(u8, argument.string, subject.target) or !std.mem.eql(u8, subject.target, subject.detail)) return error.InvalidHostApproval;
        }
        // Verify the parser-produced hashes rather than accepting a caller's
        // assertion that changed arguments belong to an already displayed card.
        const canonical_hash = try @import("canonical_arguments.zig").digest(allocator, args);
        var raw_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(invocation.arguments_json, &raw_hash, .{});
        if (!std.mem.eql(u8, &canonical_hash, &invocation.canonical_arguments_hash) or !std.mem.eql(u8, &raw_hash, &invocation.arguments_hash)) return error.InvalidHostApproval;
        const canonical = if (subject.kind == .network_url) try fetch.normalizeUrl(allocator, subject.target) else try allocator.dupe(u8, "");
        defer allocator.free(canonical);
        var frozen: Snapshot = .{
            .evidence_hash = subject.evidence_hash,
            .kind = subject.kind,
            .requires_user_input = subject.human_review or subject.reconfirmation or (subject.kind == .terminal_command and args.object.get("host_secret_request") != null),
            .reconfirmation = subject.reconfirmation,
            .route = if (subject.route) |route| .{ .proposed = route.proposed, .choice = route.choice, .target = route.target, .selectable = route.selectable, .reason = try Fixed(1024).init(route.reason) } else null,
            .target = try Fixed(8192).init(subject.target),
            .detail = try Fixed(65534).init(subject.detail),
            .impact = try Fixed(2048).init(subject.impact),
            .context = invocation.context,
            .authority = invocation.authority,
            .sequence = 0,
            .operation_id = invocation.operation_id,
            .turn_id = invocation.turn_id,
            .arguments_hash = raw_hash,
            .canonical_arguments_hash = canonical_hash,
            .tool = try Fixed(provider.max_tool_name_bytes).init(invocation.tool_id),
            .call = try Fixed(provider.max_tool_call_id_bytes).init(invocation.call_id),
            .requested_url = try Fixed(8192).init(if (subject.kind == .network_url) subject.target else ""),
            .canonical_url = try Fixed(8192).init(canonical),
            .network_policy_revision = policy_revision,
            .created_at_ms = 0,
            .expires_at_ms = 0,
        };
        self.lock();
        defer self.mutex.unlock();
        if (self.stopped) return error.CancelledBeforeDispatch;
        if (self.live_context == null or !self.live_context.?.eql(invocation.context) or self.network_policy_revision != policy_revision) return error.ScopeChanged;
        if (self.entry != null) return error.HostApprovalBusy;
        self.sequence = std.math.add(u64, self.sequence, 1) catch return error.ApprovalSequenceExhausted;
        frozen.sequence = self.sequence;
        frozen.created_at_ms = self.now();
        frozen.expires_at_ms = waiting_expiry_ms;
        self.entry = .{ .snapshot = frozen };
        self.reconsiderLocked();
        return .{ .sequence = frozen.sequence, .arguments_hash = raw_hash };
    }
    /// Waits outside all mailbox/UI/Bridge locks until a decision, Stop or scope
    /// invalidation. Time alone never removes the pending request.
    pub fn request(self: *Broker, invocation: host.Invocation, exact_url: []const u8, network_revision: u64, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !Permit {
        return self.requestSubject(invocation, .{ .kind = .network_url, .target = exact_url, .detail = exact_url }, network_revision, allocator, cancel);
    }
    pub fn requestSubject(self: *Broker, invocation: host.Invocation, subject: Subject, policy_revision: u64, allocator: std.mem.Allocator, cancel: ?*provider.CancelToken) !Permit {
        if (invocation.dispatch_fence) |fence| try fence.check();
        if (cancel) |token| if (token.isCancelled()) return error.CancelledBeforeDispatch;
        const permit = try self.beginSubject(invocation, subject, policy_revision, allocator);
        errdefer self.finish(permit);
        try self.waitForDecision(permit, cancel);
        if (invocation.dispatch_fence) |fence| try fence.check();
        return permit;
    }
    pub fn supersede(self: *Broker) void {
        self.lock();
        defer self.mutex.unlock();
        self.entry = null;
        self.execution_route.revoke();
    }
    /// A committed lifecycle handoff still invalidates the pending card, but
    /// its exact Task-local route must be transferred by the controller.
    pub fn supersedeForHandoff(self: *Broker) void {
        self.lock();
        defer self.mutex.unlock();
        self.entry = null;
    }
    pub fn waitForDecision(self: *Broker, permit: Permit, cancel: ?*provider.CancelToken) !void {
        const waiting = provider.CancelToken.beginUserWait(cancel);
        defer waiting.end();
        while (true) {
            if (cancel) |token| if (token.isCancelled()) return error.CancelledBeforeDispatch;
            // Keep the same frozen request until the user decides. Scope and
            // cancellation remain effective for the entire wait.
            const polled = self.poll(permit);
            if (cancel) |token| if (token.isCancelled()) return error.CancelledBeforeDispatch;
            const approved = try polled;
            if (approved) return;
            @import("retry.zig").wait(10, cancel) catch return error.CancelledBeforeDispatch;
        }
    }
    /// Returns true after approval, false while pending, or a terminal rejection.
    pub fn poll(self: *Broker, permit: Permit) !bool {
        self.lock();
        defer self.mutex.unlock();
        if (self.stopped) return error.CancelledBeforeDispatch;
        const entry = self.entry orelse return error.ScopeChanged;
        if (!matches(entry.snapshot, permit)) return error.StaleApproval;
        if (entry.state == .rejected) return error.ToolApprovalRejected;
        return switch (entry.state) {
            .pending => false,
            .approved => true,
            .rejected => error.ToolApprovalRejected,
        };
    }
    /// Main-thread value snapshot; no references to worker-owned memory escape.
    pub fn snapshot(self: *Broker) ?Snapshot {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entry orelse return null;
        if (self.stopped or entry.state != .pending) return null;
        var result = entry.snapshot;
        result.expired = false;
        return result;
    }
    pub fn decide(self: *Broker, sequence: u64, hash: [32]u8, approved: bool) !void {
        self.lock();
        defer self.mutex.unlock();
        const entry = if (self.entry) |*item| item else return error.StaleApproval;
        if (self.stopped or entry.state != .pending or entry.snapshot.sequence != sequence or !std.mem.eql(u8, &entry.snapshot.arguments_hash, &hash)) return error.StaleApproval;
        if (approved) {
            if (entry.snapshot.route) |route| try self.execution_route.select(entry.snapshot.context, route.choice, entry.snapshot.detail.text(), true);
        }
        if (!approved and entry.snapshot.route != null) self.execution_route.revoke();
        entry.state = if (approved) .approved else .rejected;
        entry.policy_approved = false;
    }
    /// Selection changes the pending card only. One subsequent approve action
    /// binds it to this command; cancel never mints a selection grant.
    pub fn chooseRoute(self: *Broker, sequence: u64, hash: [32]u8, route: routing.Route) !void {
        self.lock();
        defer self.mutex.unlock();
        const entry = if (self.entry) |*value| value else return error.StaleApproval;
        if (self.stopped or entry.state != .pending or entry.snapshot.sequence != sequence or !std.mem.eql(u8, &entry.snapshot.arguments_hash, &hash)) return error.StaleApproval;
        const selection = if (entry.snapshot.route) |*value| value else return error.RouteSelectionUnavailable;
        if (!selection.selectable) return error.RouteSelectionUnavailable;
        selection.choice.route = route;
    }
    pub fn selectedRoute(self: *Broker, permit: Permit) !routing.Choice {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entry orelse return error.StaleApproval;
        if (self.stopped or !matches(entry.snapshot, permit) or entry.state != .approved) return error.StaleApproval;
        return if (entry.snapshot.route) |route| route.choice else error.RouteSelectionUnavailable;
    }
    /// A later real tool call can reuse a prior exact route+command approval.
    /// All ordinary backend preflights and forbidden rules still run first.
    pub fn beginGrantedSubject(self: *Broker, invocation: host.Invocation, subject: Subject, policy_revision: u64, allocator: std.mem.Allocator) !?Permit {
        if (subject.human_review or subject.reconfirmation) return null;
        const route = subject.route orelse return null;
        const target = route.target;
        const resolution = self.execution_route.resolve(invocation.context, target, subject.detail, route.proposed);
        if (!resolution.trusted or !resolution.approved or resolution.route != route.proposed or resolution.choice == null or !std.meta.eql(resolution.choice.?, route.choice)) return null;
        const permit = try self.beginSubject(invocation, subject, policy_revision, allocator);
        self.lock();
        defer self.mutex.unlock();
        if (self.entry) |*entry| if (matches(entry.snapshot, permit)) {
            entry.state = .approved;
            entry.policy_approved = false;
            return permit;
        };
        return error.ScopeChanged;
    }
    pub fn approvalIsAutomatic(self: *Broker, permit: Permit) !bool {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entry orelse return error.StaleApproval;
        if (self.stopped or !matches(entry.snapshot, permit) or entry.state != .approved) return error.StaleApproval;
        return entry.policy_approved;
    }
    pub fn finish(self: *Broker, permit: Permit) void {
        self.lock();
        defer self.mutex.unlock();
        if (self.entry) |entry| if (matches(entry.snapshot, permit)) {
            self.entry = null;
        };
    }
    /// Read-only dispatch gate. No UI, waits, allocation or grant creation.
    /// A redirect to another URL requires a fresh precise approval.
    pub fn authorize(self: *Broker, permit: Permit, invocation: host.Invocation, url: []const u8, network_revision: u64) fetch.Decision {
        return self.authorizeInner(permit, invocation, .network_url, url, null, null, null, network_revision);
    }
    pub fn authorizeSubject(self: *Broker, permit: Permit, invocation: host.Invocation, subject: Subject, policy_revision: u64) fetch.Decision {
        return self.authorizeInner(permit, invocation, subject.kind, subject.target, subject.detail, subject.impact, subject.evidence_hash, policy_revision);
    }
    fn authorizeInner(self: *Broker, permit: Permit, invocation: host.Invocation, kind: SubjectKind, target: []const u8, detail: ?[]const u8, impact: ?[]const u8, evidence_hash: ?[32]u8, network_revision: u64) fetch.Decision {
        self.lock();
        defer self.mutex.unlock();
        return self.authorizeInnerLocked(permit, invocation, kind, target, detail, impact, evidence_hash, network_revision);
    }
    fn authorizeInnerLocked(self: *Broker, permit: Permit, invocation: host.Invocation, kind: SubjectKind, target: []const u8, detail: ?[]const u8, impact: ?[]const u8, evidence_hash: ?[32]u8, network_revision: u64) fetch.Decision {
        if (self.stopped or self.live_context == null or !self.live_context.?.eql(invocation.context) or self.network_policy_revision != network_revision) return .scope_changed;
        const entry = self.entry orelse return .approval_required;
        const saved = entry.snapshot;
        if (saved.kind != kind) return .scope_changed;
        if (!std.meta.eql(saved.evidence_hash, evidence_hash)) return .scope_changed;
        if (saved.route) |route| if (route.choice.route != route.proposed) return .scope_changed;
        if (!matches(saved, permit) or !saved.context.eql(invocation.context) or saved.authority != invocation.authority or saved.operation_id != invocation.operation_id or saved.turn_id != invocation.turn_id or saved.network_policy_revision != network_revision or !std.mem.eql(u8, saved.tool.text(), invocation.tool_id) or !std.mem.eql(u8, saved.call.text(), invocation.call_id) or !std.mem.eql(u8, &saved.arguments_hash, &invocation.arguments_hash) or !std.mem.eql(u8, &saved.canonical_arguments_hash, &invocation.canonical_arguments_hash)) return .scope_changed;
        var raw_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(invocation.arguments_json, &raw_hash, .{});
        if (!std.mem.eql(u8, &saved.arguments_hash, &raw_hash)) return .scope_changed;
        if (kind == .network_url and detail == null) {
            if (!std.mem.eql(u8, saved.canonical_url.text(), target)) {
                if (entry.state != .approved or self.permission_policy == null or self.permission_policy.?.mode != .auto) return .approval_required;
                // Redirects share this exact live call's automatic permission.
                // Keep the transport's scheme, credential and public-address
                // restrictions, using bounded stack storage without network IO.
                var scratch: [16384]u8 = undefined;
                var fixed = std.heap.FixedBufferAllocator.init(&scratch);
                const normalized = fetch.normalizeUrl(fixed.allocator(), target) catch return .denied;
                if (!std.mem.eql(u8, normalized, target)) return .denied;
            }
        } else if (!std.mem.eql(u8, saved.target.text(), target)) return .approval_required;
        if (detail) |text| if (!std.mem.eql(u8, saved.detail.text(), text)) return .scope_changed;
        if (impact) |text| if (!std.mem.eql(u8, saved.impact.text(), text)) return .scope_changed;
        return switch (entry.state) {
            .approved => .allow,
            .pending => .approval_required,
            .rejected => .denied,
        };
    }
};
fn matches(snapshot: Snapshot, permit: Permit) bool {
    return snapshot.sequence == permit.sequence and std.mem.eql(u8, &snapshot.arguments_hash, &permit.arguments_hash);
}
fn monotonicMs(_: ?*anyopaque) i64 {
    return @intCast(@divTrunc(@import("../platform/realtime.zig").monotonicNs(), std.time.ns_per_ms));
}
test {
    _ = routing;
    _ = @import("host_approval_tests.zig");
}
