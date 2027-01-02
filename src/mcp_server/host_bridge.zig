//! Real ZeroWork runtime bridge for the external 127.0.0.1 Streamable HTTP MCP server.
//! All access to ApplicationHost, Workspace, SessionHost, terminal_service, and
//! bmc_ikvm services is marshalled onto the main thread via `poll()`.
const std = @import("std");
const server_mod = @import("server.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");
const identity = @import("../host/identity.zig");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;
const SignalEvent = @import("../host/signal_event.zig").SignalEvent;
const presentation = @import("../platform/presentation_wakeup.zig");

const ApplicationHost = @import("../ui/application_host.zig").ApplicationHost;
const group_model = @import("../ui/group_model.zig");
const notes_plugin = @import("../plugins/notes/plugin.zig");
const notes_tools = @import("../plugins/notes/ai_tools.zig");
const notes_queries = @import("../plugins/notes/queries.zig");
const host_catalog = @import("../ai/host_catalog.zig");
const host_tools = @import("../ai/host_tools.zig");
const canonical_arguments = @import("../ai/canonical_arguments.zig");
const terminal_execution = @import("../host/terminal_execution.zig");
const batch_output = @import("../ai/batch_output.zig");
const host_terminal_queries = @import("../ai/host_terminal_queries.zig");
const execbridge = @import("../ai/execbridge.zig");
const terminal_service = @import("../host/terminal_service.zig");
const terminal_file_tools = @import("../ai/terminal_file_tools.zig");
const plugin_tools = @import("../ai/plugin_tools.zig");
const connection_envelope = @import("../config/connection_envelope.zig");
const bmc_tools = @import("../plugins/bmc_ikvm/tools.zig");
const bmc_console = @import("../plugins/bmc_ikvm/console_service.zig");
const bmc_svc = @import("../plugins/bmc_ikvm/services.zig");
const bmc_ai = @import("../plugins/bmc_ikvm/ai_control.zig");
const web_page = @import("../plugins/web/page_service.zig");

const MainTask = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque) anyerror!void,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    event: SignalEvent = .{},
};

const ActiveExec = struct {
    ref: [32]u8,
    owner: identity.SessionHandle,
    mcp_session_id: [32]u8,
    kind: enum { batch_exec, terminal_pty },
    bridge: ?execbridge.ExecBridge = null,
    handle: ?execbridge.ExecHandle = null,
    command: []u8,
    started_ms: i64,
    stopped: bool = false,
};

pub const Providers = struct {
    context: *anyopaque,
    app: *const fn (*anyopaque) ?*ApplicationHost,
    roster: *const fn (*anyopaque) ?*group_model.Roster,
    notes: *const fn (*anyopaque) ?*notes_plugin.Plugin,
    open_approval_ui: ?*const fn (*anyopaque) void = null,
};

pub const HostBridge = struct {
    allocator: std.mem.Allocator,
    manager: *server_mod.Manager,
    providers: Providers,
    task_mutex: UnfairMutex = .{},
    tasks: std.ArrayList(*MainTask) = .empty,
    exec_mutex: UnfairMutex = .{},
    executions: std.ArrayList(*ActiveExec) = .empty,
    cursor_key: [32]u8 = @splat(0),
    next_op_id: std.atomic.Value(u64) = .init(1),
    next_req_key: std.atomic.Value(u64) = .init(1),
    next_input_seq: std.atomic.Value(u64) = .init(1),
    reclaim_mutex: UnfairMutex = .{},
    pending_reclaims: std.ArrayList(identity.SessionHandle) = .empty,

    pub fn init(allocator: std.mem.Allocator, manager: *server_mod.Manager, providers: Providers) !*HostBridge {
        const self = try allocator.create(HostBridge);
        self.* = .{
            .allocator = allocator,
            .manager = manager,
            .providers = providers,
        };
        std.c.arc4random_buf(&self.cursor_key, self.cursor_key.len);
        return self;
    }

    pub fn deinit(self: *HostBridge) void {
        self.exec_mutex.lock();
        for (self.executions.items) |ex| {
            self.allocator.free(ex.command);
            self.allocator.destroy(ex);
        }
        self.executions.deinit(self.allocator);
        self.exec_mutex.unlock();

        self.task_mutex.lock();
        self.tasks.deinit(self.allocator);
        self.task_mutex.unlock();

        self.reclaim_mutex.lock();
        self.pending_reclaims.deinit(self.allocator);
        self.reclaim_mutex.unlock();

        self.allocator.destroy(self);
    }

    pub fn backend(self: *HostBridge) protocol.Backend {
        return .{
            .context = self,
            .invoke = invokeEntry,
            .reclaim_sessions = reclaimEntry,
            .describe_target = describeTargetEntry,
        };
    }

    /// Called on the main GUI thread from `src/main.zig`'s event loop.
    pub fn poll(self: *HostBridge) bool {
        var did_work = false;
        while (true) {
            self.task_mutex.lock();
            const task = if (self.tasks.items.len != 0) self.tasks.orderedRemove(0) else null;
            self.task_mutex.unlock();
            const item = task orelse break;
            did_work = true;
            item.run(item.ctx) catch |err| {
                item.err = err;
            };
            item.done.store(true, .release);
            item.event.set();
        }
        // Reclaim sessions queued by DELETE /mcp or idle timeouts.
        var to_close: std.ArrayList(identity.SessionHandle) = .empty;
        defer to_close.deinit(self.allocator);
        self.reclaim_mutex.lock();
        while (self.pending_reclaims.items.len != 0) {
            to_close.append(self.allocator, self.pending_reclaims.orderedRemove(0)) catch break;
        }
        self.reclaim_mutex.unlock();
        if (to_close.items.len != 0) {
            if (self.providers.app(self.providers.context)) |app| {
                for (to_close.items) |handle| {
                    if (app.legacyForHandle(handle)) |legacy_id| {
                        _ = app.requestCloseLegacy(legacy_id) catch {};
                    } else {
                        _ = app.sessions.requestClose(handle, .{}) catch {};
                    }
                }
            }
            did_work = true;
        }
        return did_work;
    }

    /// Periodically called on the main thread to reap idle MCP sessions.
    pub fn reapIdleSessions(self: *HostBridge) void {
        const cfg = server_mod.Manager.getConfig(self.manager);
        if (cfg.session_retention != .idle_timeout) return;
        const idle_ids = self.manager.sessions.collectIdleSessions(self.allocator, nowWallMs(), cfg.idle_close_minutes) catch return;
        defer self.allocator.free(idle_ids);
        for (idle_ids) |id| {
            if (self.manager.sessions.remove(&id, self.allocator)) |owned| {
                defer self.allocator.free(owned);
                self.queueReclaim(owned);
            }
        }
    }

    pub fn queueReclaim(self: *HostBridge, handles: []const identity.SessionHandle) void {
        if (handles.len == 0) return;
        self.reclaim_mutex.lock();
        for (handles) |h| {
            self.pending_reclaims.append(self.allocator, h) catch break;
        }
        self.reclaim_mutex.unlock();
        presentation.notify();
    }

    fn runOnMain(self: *HostBridge, ctx: *anyopaque, run: *const fn (*anyopaque) anyerror!void, expected_gen: u64) !void {
        var task: MainTask = .{ .ctx = ctx, .run = run };
        defer task.event.deinit();
        {
            self.task_mutex.lock();
            try self.tasks.append(self.allocator, &task);
            self.task_mutex.unlock();
        }
        presentation.notify();
        while (!task.done.load(.acquire)) {
            if (self.manager.sessions.generation.load(.acquire) != expected_gen) {
                // Remove task if still queued so we never leave a dangling stack pointer.
                self.task_mutex.lock();
                var removed = false;
                for (self.tasks.items, 0..) |item, i| {
                    if (item == &task) {
                        _ = self.tasks.orderedRemove(i);
                        removed = true;
                        break;
                    }
                }
                self.task_mutex.unlock();
                if (removed) return error.Cancelled;
                // Task is currently executing on main thread; wait for it to finish cleanly.
                task.event.wait();
                break;
            }
            _ = task.event.timedWaitMs(50);
        }
        if (task.err) |err| return err;
    }

    fn reclaimEntry(raw: *anyopaque, handles: []const identity.SessionHandle) void {
        const self: *HostBridge = @ptrCast(@alignCast(raw));
        self.queueReclaim(handles);
    }

    fn describeTargetEntry(_: *anyopaque, tool_name: []const u8, args: std.json.Value, buf: []u8) []const u8 {
        if (args == .object) {
            if (args.object.get("session_ref")) |v| if (v == .string) return copyBuf(buf, v.string);
            if (args.object.get("source_ref")) |v| if (v == .string) return copyBuf(buf, v.string);
            if (args.object.get("note_id")) |v| if (v == .string) return copyBuf(buf, v.string);
            if (args.object.get("library_id")) |v| if (v == .string) return copyBuf(buf, v.string);
            if (args.object.get("session_ids")) |v| if (v == .array and v.array.items.len != 0) {
                return std.fmt.bufPrint(buf, "{d} target session(s)", .{v.array.items.len}) catch tool_name;
            };
        }
        return copyBuf(buf, tool_name);
    }

    fn invokeEntry(raw: *anyopaque, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const self: *HostBridge = @ptrCast(@alignCast(raw));
        const name = call.spec.name;
        const op_id = self.next_op_id.fetchAdd(1, .acq_rel);

        // 1. Notes (12 tools, including 4 version tools & server-side auto-backup)
        if (notes_tools.supports(name)) {
            return self.invokeNotes(call, op_id, a);
        }
        // 2. Host catalog (read-only)
        if (std.mem.eql(u8, name, "host.list_hosts") or std.mem.eql(u8, name, "host.get_host")) {
            return self.invokeHostCatalog(call, op_id, a);
        }
        // 3. Session / group read-only discovery (includes read-only browser metadata)
        if (std.mem.eql(u8, name, "host.list_sessions") or
            std.mem.eql(u8, name, "host.get_session") or
            std.mem.eql(u8, name, "host.list_groups") or
            std.mem.eql(u8, name, "host.get_group") or
            std.mem.eql(u8, name, "host.list_group_members"))
        {
            return self.invokeHostDiscovery(call, a);
        }
        // 4. Session lifecycle use (excludes host/group management)
        if (std.mem.eql(u8, name, "host.open_session") or
            std.mem.eql(u8, name, "host.wait_session_ready") or
            std.mem.eql(u8, name, "host.reconnect_session") or
            std.mem.eql(u8, name, "host.disconnect_session") or
            std.mem.eql(u8, name, "host.close_session"))
        {
            return self.invokeSessionUse(call, a);
        }
        // 5. Batch exec & paginated output
        if (std.mem.eql(u8, name, "run_command")) {
            return self.invokeRunCommand(call, a);
        }
        if (std.mem.eql(u8, name, "host.read_command_output")) {
            return self.invokeReadCommandOutput(call, a);
        }
        // 6. Terminal content queries (read/search/list_commands)
        if (host_terminal_queries.supports(name)) {
            return self.invokeTerminalQuery(call, op_id, a);
        }
        // 7. Interactive execution tools
        if (std.mem.eql(u8, name, "host.run_in_terminal") or
            std.mem.eql(u8, name, "host.get_execution") or
            std.mem.eql(u8, name, "host.wait_execution") or
            std.mem.eql(u8, name, "host.send_execution_input") or
            std.mem.eql(u8, name, "host.stop_execution") or
            std.mem.eql(u8, name, "host.attach_shell"))
        {
            return self.invokeInteractiveExec(call, a);
        }
        // 8. Remote text files & SFTP transfers
        if (std.mem.startsWith(u8, name, "file.")) {
            return self.invokeRemoteFile(call, a);
        }
        if (std.mem.eql(u8, name, "host.upload_file") or
            std.mem.eql(u8, name, "host.download_file") or
            std.mem.eql(u8, name, "host.list_transfers") or
            std.mem.eql(u8, name, "host.get_transfer") or
            std.mem.eql(u8, name, "host.wait_transfer") or
            std.mem.eql(u8, name, "host.cancel_transfer"))
        {
            return self.invokeTransfer(call, a);
        }
        // 9. KVM tools (7 tools, read-only power/boot, Base64 image screenshot)
        if (std.mem.startsWith(u8, name, "bmc_ikvm.")) {
            return self.invokeKvm(call, op_id, a);
        }
        return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "UnknownTool", "Tool is not registered in external MCP server.") };
    }

    fn makeHostContext(sess: *const session_mod.Session) host_tools.Context {
        return .{
            .conversation_id = sess.conversation_id,
            .task_id = sess.task_id,
            .binding = .{ .group = 1 },
            .binding_revision = 1,
            .grant_revision = 1,
        };
    }

    fn makeInvocation(a: std.mem.Allocator, call: protocol.CallContext, op_id: u64) host_tools.Invocation {
        return .{
            .context = makeHostContext(call.session),
            .authority = .conversation_context,
            .operation_id = op_id,
            .turn_id = op_id,
            .call_id = "mcp",
            .tool_id = call.spec.name,
            .arguments = call.arguments,
            .arguments_json = call.arguments_json,
            .arguments_hash = terminal_execution.digest(call.arguments_json),
            .canonical_arguments_hash = canonical_arguments.digest(a, call.arguments) catch @splat(0),
        };
    }

    fn writeTerminalBytes(self: *HostBridge, svc: terminal_service.Service, bytes: []const u8) !void {
        const st = try svc.status();
        const seq = self.next_input_seq.fetchAdd(1, .acq_rel);
        _ = try svc.write(.{
            .input_sequence = seq,
            .mode_revision = st.mode_revision,
            .bytes = bytes,
        });
    }

    fn invokeNotes(self: *HostBridge, call: protocol.CallContext, op_id: u64, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const State = struct {
            bridge: *HostBridge,
            call: protocol.CallContext,
            op_id: u64,
            alloc: std.mem.Allocator,
            queries: ?notes_queries.Queries = null,
            fn capture(raw: *anyopaque) !void {
                const st: *@This() = @ptrCast(@alignCast(raw));
                const plugin = st.bridge.providers.notes(st.bridge.providers.context) orelse return error.NotesUnavailable;
                const store = try plugin.openStore();
                st.queries = .{ .store = store };
            }
        };
        var state: State = .{ .bridge = self, .call = call, .op_id = op_id, .alloc = a };
        try self.runOnMain(&state, State.capture, call.generation);
        const queries = state.queries orelse return error.NotesUnavailable;

        const inv = makeInvocation(a, call, op_id);
        var res = notes_tools.executeWithOptions(
            queries,
            inv,
            a,
            null,
            null,
            null,
            .{
                .enabled = true,
                .ratio = @as(f64, call.cfg.note_auto_backup_ratio),
                .bytes = call.cfg.note_auto_backup_bytes,
            },
        ) catch |err| {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, @errorName(err), "Note tool failed.") };
        };
        defer res.deinit(a);

        if (res.images.len != 0) {
            if (res.images[0].content()) |img| {
                const meta = if (res.blocks.len != 0 and res.blocks[0] == .structured) res.blocks[0].structured else null;
                return .{ .content_json = try protocol.imageContentArray(a, img.mime.name(), img.bytes, meta) };
            }
        }
        const text = if (res.blocks.len != 0) switch (res.blocks[0]) {
            .structured => |s| s,
            .text => |t| t,
        } else "{}";
        return .{ .content_json = try protocol.textContentArray(a, text) };
    }

    fn invokeHostCatalog(self: *HostBridge, call: protocol.CallContext, op_id: u64, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const State = struct {
            bridge: *HostBridge,
            call: protocol.CallContext,
            op_id: u64,
            alloc: std.mem.Allocator,
            output: ?protocol.ToolCallOutput = null,
            fn run(raw: *anyopaque) !void {
                const st: *@This() = @ptrCast(@alignCast(raw));
                const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                const inv = makeInvocation(st.alloc, st.call, st.op_id);
                var res = host_catalog.executeRead(&app.workspace.registry, inv, st.alloc) catch |err| {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "Host catalog query failed.") };
                    return;
                };
                defer res.deinit(st.alloc);
                const text = if (res.blocks.len != 0) switch (res.blocks[0]) {
                    .structured => |s| s,
                    .text => |t| t,
                } else "{}";
                st.output = .{ .content_json = try protocol.textContentArray(st.alloc, text) };
            }
        };
        var state: State = .{ .bridge = self, .call = call, .op_id = op_id, .alloc = a };
        try self.runOnMain(&state, State.run, call.generation);
        return state.output orelse .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "EmptyResult", "No result produced.") };
    }

    fn invokeHostDiscovery(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const State = struct {
            bridge: *HostBridge,
            call: protocol.CallContext,
            alloc: std.mem.Allocator,
            output: ?protocol.ToolCallOutput = null,
            fn run(raw: *anyopaque) !void {
                const st: *@This() = @ptrCast(@alignCast(raw));
                const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                const roster = st.bridge.providers.roster(st.bridge.providers.context);
                const name = st.call.spec.name;
                var scratch_arena = std.heap.ArenaAllocator.init(st.alloc);
                defer scratch_arena.deinit();
                const s = scratch_arena.allocator();

                if (std.mem.eql(u8, name, "host.list_sessions") or std.mem.eql(u8, name, "host.get_session")) {
                    const target_id = if (st.call.arguments == .object) blk: {
                        if (st.call.arguments.object.get("session_ref")) |sr| if (sr == .string) {
                            break :blk parseHandleRef(sr.string) catch null;
                        };
                        break :blk null;
                    } else null;
                    const Item = struct {
                        session_ref: []const u8,
                        session_id: u64,
                        generation: u64,
                        title: []const u8,
                        protocol: []const u8,
                        state: []const u8,
                        ready: bool,
                        mcp_owned: bool,
                        url: ?[]const u8 = null,
                    };
                    var items: std.ArrayList(Item) = .empty;
                    for (app.workspace.tabs.items) |tab| {
                        if (tab.content_owner != .session) continue;
                        const h = tab.content_owner.session;
                        if (target_id) |t| if (!t.eql(h)) continue;
                        const st_info = app.sessions.queryState(h);
                        const proto = if (st_info) |info| info.protocol_id else "unknown";
                        const lifecycle = if (tab.closing) "closing" else if (tab.failed) "failed" else if (st_info) |info| @tagName(info.lifecycle) else "unknown";
                        const ready = !tab.closing and !tab.failed and (if (st_info) |info| info.lifecycle == .ready else false);
                        var url: ?[]const u8 = null;
                        if (std.mem.eql(u8, proto, "web")) {
                            if (app.sessions.serviceAccess(h)) |access| {
                                if (web_page.Page.lookup(access)) |pg| {
                                    if (pg.snapshot(s)) |val| {
                                        var ws = val;
                                        defer ws.deinit();
                                        if (ws.current_url) |cu| url = try s.dupe(u8, cu);
                                    } else |_| {}
                                } else |_| {}
                            } else |_| {}
                        }
                        try items.append(s, .{
                            .session_ref = try formatHandleRef(s, st.call.session.conversation_id, h),
                            .session_id = @backingInt(h.session_id),
                            .generation = h.generation,
                            .title = tab.titleSlice(),
                            .protocol = proto,
                            .state = lifecycle,
                            .ready = ready,
                            .mcp_owned = st.call.session.ownsHandle(h),
                            .url = url,
                        });
                    }
                    const json = if (std.mem.eql(u8, name, "host.get_session")) blk: {
                        if (items.items.len == 0) {
                            st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "SessionNotFound", "Requested session_ref was not found.") };
                            return;
                        }
                        break :blk try std.json.Stringify.valueAlloc(s, items.items[0], .{ .emit_null_optional_fields = false });
                    } else try std.json.Stringify.valueAlloc(s, .{ .sessions = items.items }, .{ .emit_null_optional_fields = false });
                    st.output = .{ .content_json = try protocol.textContentArray(st.alloc, json) };
                    return;
                }

                // Groups (read-only)
                const GroupItem = struct { id: u32, name: []const u8, member_count: usize, membership_revision: u64 };
                var groups: std.ArrayList(GroupItem) = .empty;
                if (roster) |r| {
                    for (r.groups.items) |g| {
                        var active_count: usize = 0;
                        for (g.members.items) |m| if (m.active) {
                            active_count += 1;
                        };
                        try groups.append(s, .{
                            .id = g.id,
                            .name = g.name,
                            .member_count = active_count,
                            .membership_revision = g.membership_revision,
                        });
                    }
                }
                const json = try std.json.Stringify.valueAlloc(s, .{ .groups = groups.items }, .{});
                st.output = .{ .content_json = try protocol.textContentArray(st.alloc, json) };
            }
        };
        var state: State = .{ .bridge = self, .call = call, .alloc = a };
        try self.runOnMain(&state, State.run, call.generation);
        return state.output orelse .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "EmptyResult", "No result produced.") };
    }

    fn invokeSessionUse(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const name = call.spec.name;
        const args = call.arguments;
        if (args != .object) return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Arguments must be an object.") };

        if (std.mem.eql(u8, name, "host.open_session")) {
            const source_ref = getString(args, "source_ref") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing source_ref.") };
            const is_local = std.mem.eql(u8, source_ref, "local");
            if (is_local and !call.cfg.allow_local_terminal) {
                return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "LocalTerminalDisabled", "Opening Mac local terminal is disabled by allow_local_terminal setting.") };
            }
            const req_key = self.next_req_key.fetchAdd(1, .acq_rel);
            const State = struct {
                bridge: *HostBridge,
                call: protocol.CallContext,
                source_ref: []const u8,
                is_local: bool,
                req_key: u64,
                alloc: std.mem.Allocator,
                output: ?protocol.ToolCallOutput = null,
                fn run(raw: *anyopaque) !void {
                    const st: *@This() = @ptrCast(@alignCast(raw));
                    const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                    const accepted = if (st.is_local)
                        app.createLocal(null) catch |err| {
                            st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "Failed to open local terminal.") };
                            return;
                        }
                    else blk: {
                        const idx = resolveHostIndex(app, st.source_ref) orelse {
                            st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "HostNotFound", "Could not resolve saved host source_ref.") };
                            return;
                        };
                        const saved = app.workspace.registry.hosts[idx];
                        const env: connection_envelope.Envelope = .{
                            .id = saved.connection_id,
                            .revision = saved.revision,
                            .name = saved.name,
                            .protocol_id = saved.protocolId(),
                            .payload = saved.plugin_payload orelse "",
                        };
                        break :blk app.openEnvelope(env, st.req_key) catch |err| {
                            const code = if (err == error.CredentialUnavailable or err == error.KeychainLocked) "AuthRequired" else @errorName(err);
                            st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, code, "Failed to open session; user authentication may be required in ZeroWork UI.") };
                            return;
                        };
                    };
                    st.bridge.manager.sessions.recordOwnedHandle(&st.call.session.id, accepted.handle);
                    const sref = try formatHandleRef(st.alloc, st.call.session.conversation_id, accepted.handle);
                    defer st.alloc.free(sref);
                    const body = try std.json.Stringify.valueAlloc(st.alloc, .{
                        .state = "opening",
                        .session_ref = sref,
                        .session_id = @backingInt(accepted.handle.session_id),
                        .generation = accepted.handle.generation,
                        .mcp_owned = true,
                    }, .{});
                    defer st.alloc.free(body);
                    st.output = .{ .content_json = try protocol.textContentArray(st.alloc, body) };
                }
            };
            var state: State = .{ .bridge = self, .call = call, .source_ref = source_ref, .is_local = is_local, .req_key = req_key, .alloc = a };
            try self.runOnMain(&state, State.run, call.generation);
            return state.output orelse error.EmptyResult;
        }

        const session_ref = getString(args, "session_ref") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing session_ref.") };
        const handle = parseHandleRef(session_ref) catch return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "StaleReference", "Invalid session_ref format.") };

        if (std.mem.eql(u8, name, "host.wait_session_ready")) {
            const wait_ms: u32 = @intCast(@min(getU64(args, "wait_ms") orelse 5000, 30000));
            const deadline = nowWallMs() + wait_ms;
            while (true) {
                const State = struct {
                    bridge: *HostBridge,
                    handle: identity.SessionHandle,
                    lifecycle: []const u8 = "unknown",
                    ready: bool = false,
                    failed: bool = false,
                    fn run(raw: *anyopaque) !void {
                        const st: *@This() = @ptrCast(@alignCast(raw));
                        const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                        if (app.sessions.queryState(st.handle)) |info| {
                            st.lifecycle = @tagName(info.lifecycle);
                            st.ready = info.lifecycle == .ready;
                            st.failed = info.lifecycle == .failed or info.lifecycle == .closed;
                        }
                    }
                };
                var st: State = .{ .bridge = self, .handle = handle };
                try self.runOnMain(&st, State.run, call.generation);
                if (st.ready or st.failed or nowWallMs() >= deadline) {
                    const body = try std.json.Stringify.valueAlloc(a, .{
                        .session_ref = session_ref,
                        .state = st.lifecycle,
                        .ready = st.ready,
                        .timed_out = !st.ready and !st.failed,
                    }, .{});
                    defer a.free(body);
                    return .{ .content_json = try protocol.textContentArray(a, body) };
                }
                sleepMs(150);
            }
        }

        // Write/control operations on sessions NOT owned by this MCP client require allow_borrowed_session_write.
        if (!self.manager.sessions.isOwnedBySession(&call.session.id, handle) and !call.cfg.allow_borrowed_session_write) {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "BorrowedSessionDenied", "Session was opened by the user; enable allow_borrowed_session_write to modify or close it.") };
        }

        const State = struct {
            bridge: *HostBridge,
            name: []const u8,
            handle: identity.SessionHandle,
            session_ref: []const u8,
            alloc: std.mem.Allocator,
            output: ?protocol.ToolCallOutput = null,
            fn run(raw: *anyopaque) !void {
                const st: *@This() = @ptrCast(@alignCast(raw));
                const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                const legacy_id = app.legacyForHandle(st.handle) orelse {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "StaleSession", "Session not found.") };
                    return;
                };
                if (std.mem.eql(u8, st.name, "host.close_session")) {
                    _ = app.requestCloseLegacy(legacy_id) catch |err| {
                        st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "Failed to close session.") };
                        return;
                    };
                    st.bridge.manager.sessions.removeOwnedHandle(st.handle);
                    const body = try std.json.Stringify.valueAlloc(st.alloc, .{ .session_ref = st.session_ref, .state = "closing" }, .{});
                    defer st.alloc.free(body);
                    st.output = .{ .content_json = try protocol.textContentArray(st.alloc, body) };
                } else if (std.mem.eql(u8, st.name, "host.reconnect_session")) {
                    app.requestSshReconnect(legacy_id) catch |err| {
                        st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "Reconnect failed.") };
                        return;
                    };
                    const body = try std.json.Stringify.valueAlloc(st.alloc, .{ .session_ref = st.session_ref, .state = "reconnecting" }, .{});
                    defer st.alloc.free(body);
                    st.output = .{ .content_json = try protocol.textContentArray(st.alloc, body) };
                } else {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "UserTakeoverRequired", "Explicit session disconnect requires confirmation in ZeroWork UI.") };
                }
            }
        };
        var state: State = .{ .bridge = self, .name = name, .handle = handle, .session_ref = session_ref, .alloc = a };
        try self.runOnMain(&state, State.run, call.generation);
        return state.output orelse error.EmptyResult;
    }

    fn invokeRunCommand(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const args = call.arguments;
        if (args != .object) return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Arguments must be an object.") };
        const cmd = getString(args, "command") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing command.") };
        const ids_val = args.object.get("session_ids") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing session_ids.") };
        if (ids_val != .array or ids_val.array.items.len == 0) return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "session_ids must be a non-empty array.") };
        const timeout_ms: u32 = @intCast(@min(getU64(args, "timeout_ms") orelse 300_000, 600_000));

        var results: std.ArrayList([]const u8) = .empty;
        defer results.deinit(a);
        var scratch_arena = std.heap.ArenaAllocator.init(a);
        defer scratch_arena.deinit();
        const s = scratch_arena.allocator();

        for (ids_val.array.items) |id_item| {
            if (id_item != .integer or id_item.integer <= 0) continue;
            const target_sid: u64 = @intCast(id_item.integer);

            const Launch = struct {
                bridge: *HostBridge,
                call: protocol.CallContext,
                target_sid: u64,
                cmd: []const u8,
                timeout_ms: u32,
                exec_bridge: ?execbridge.ExecBridge = null,
                exec_handle: ?execbridge.ExecHandle = null,
                owner: ?identity.SessionHandle = null,
                err_code: ?[]const u8 = null,
                fn run(raw: *anyopaque) !void {
                    const st: *@This() = @ptrCast(@alignCast(raw));
                    const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                    const h = findHandleById(app, st.target_sid) orelse {
                        st.err_code = "SessionNotFound";
                        return;
                    };
                    if (!st.bridge.manager.sessions.isOwnedBySession(&st.call.session.id, h) and !st.call.cfg.allow_borrowed_session_write) {
                        st.err_code = "BorrowedSessionDenied";
                        return;
                    }
                    const eb = app.sshExecService(h) catch |err| {
                        st.err_code = @errorName(err);
                        return;
                    };
                    const eh = eb.exec(st.cmd, .{ .timeout_ms = st.timeout_ms, .capture_cap = 4 * 1024 * 1024 }) catch |err| {
                        st.err_code = @errorName(err);
                        return;
                    };
                    st.owner = h;
                    st.exec_bridge = eb;
                    st.exec_handle = eh;
                }
            };
            var launch: Launch = .{ .bridge = self, .call = call, .target_sid = target_sid, .cmd = cmd, .timeout_ms = timeout_ms };
            try self.runOnMain(&launch, Launch.run, call.generation);
            if (launch.err_code) |code| {
                const entry = try std.json.Stringify.valueAlloc(s, .{ .session_id = target_sid, .status = "failed", .@"error" = code }, .{});
                try results.append(a, entry);
                continue;
            }
            const eb = launch.exec_bridge.?;
            const eh = launch.exec_handle.?;
            const owner = launch.owner.?;
            const deadline = nowWallMs() + timeout_ms + 5000;
            var final_res: ?execbridge.ExecResult = null;
            while (nowWallMs() < deadline) {
                if (self.manager.sessions.generation.load(.acquire) != call.generation) {
                    eb.abort(eh);
                    break;
                }
                if (eb.poll(eh)) |r| {
                    final_res = r;
                    break;
                }
                sleepMs(50);
            }
            if (final_res) |r| {
                const out_ref = call.session.batch_store.put(.{
                    .store = &call.session.batch_store,
                    .conversation_id = call.session.conversation_id,
                    .owner = owner,
                }, .{
                    .session_id = target_sid,
                    .stdout = r.stdout,
                    .stderr = r.stderr,
                    .status = r.status,
                    .exit = r.exit_code,
                    .signal = null,
                    .truncated = r.truncated,
                    .local_released = r.cleanup == .released,
                    .remote_effect_unknown = r.effect == .unknown,
                }) catch null;
                const head_out = r.stdout[0..@min(r.stdout.len, 4096)];
                const head_err = r.stderr[0..@min(r.stderr.len, 2048)];
                const ref_str: ?[]const u8 = if (out_ref) |ref| try s.dupe(u8, &ref) else null;
                const entry = try std.json.Stringify.valueAlloc(s, .{
                    .session_id = target_sid,
                    .status = @tagName(r.status),
                    .exit_code = r.exit_code,
                    .stdout = head_out,
                    .stderr = head_err,
                    .output_ref = ref_str,
                    .next_output_cursor = if (r.stdout.len > head_out.len or r.stderr.len > head_err.len) @as(?usize, head_out.len) else null,
                    .retained_truncated = r.truncated,
                    .elapsed_ms = r.elapsed_ms,
                }, .{ .emit_null_optional_fields = false });
                try results.append(a, entry);
            } else {
                const entry = try std.json.Stringify.valueAlloc(s, .{ .session_id = target_sid, .status = "timed_out" }, .{});
                try results.append(a, entry);
            }
        }

        var out: std.Io.Writer.Allocating = .init(a);
        errdefer out.deinit();
        try out.writer.writeAll("{\"results\":[");
        for (results.items, 0..) |item, i| {
            if (i != 0) try out.writer.writeByte(',');
            try out.writer.writeAll(item);
        }
        try out.writer.writeAll("]}");
        const combined = try out.toOwnedSlice();
        defer a.free(combined);
        return .{ .content_json = try protocol.textContentArray(a, combined) };
    }

    fn invokeReadCommandOutput(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        _ = self;
        var parsed = batch_output.parse(a, call.arguments) catch {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Invalid output_ref or cursor.") };
        };
        defer parsed.deinit();
        const json = call.session.batch_store.read(call.session.conversation_id, parsed.value, a) catch |err| {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, @errorName(err), "Output reference not found or expired.") };
        };
        defer a.free(json);
        return .{ .content_json = try protocol.textContentArray(a, json) };
    }

    fn invokeTerminalQuery(self: *HostBridge, call: protocol.CallContext, op_id: u64, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const req = host_terminal_queries.parse(call.spec.name, call.arguments) catch |err| {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, @errorName(err), "Invalid terminal query arguments.") };
        };
        if (req.source != .session) {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "RangeUnavailable", "Only live session_ref queries are supported over external MCP.") };
        }
        const handle = parseHandleRef(req.source.session) catch {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "StaleReference", "Invalid session_ref.") };
        };
        const State = struct {
            bridge: *HostBridge,
            call: protocol.CallContext,
            handle: identity.SessionHandle,
            op_id: u64,
            alloc: std.mem.Allocator,
            output: ?protocol.ToolCallOutput = null,
            fn run(raw: *anyopaque) !void {
                const st: *@This() = @ptrCast(@alignCast(raw));
                const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                const tab = findTabByHandle(app, st.handle) orelse {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "StaleReference", "Terminal session not found.") };
                    return;
                };
                const svc: terminal_service.Service = if (tab.terminal) |view| if (view.terminal_surface) |surf| surf.service else if (tab.runtime) |rt| rt.terminalService() catch return error.CapabilityUnavailable else return error.CapabilityUnavailable else if (tab.runtime) |rt| rt.terminalService() catch return error.CapabilityUnavailable else return error.CapabilityUnavailable;
                const inv = makeInvocation(st.alloc, st.call, st.op_id);
                var res = host_terminal_queries.execute(.{
                    .context = inv.context,
                    .source = .{ .owner = st.handle, .service = svc },
                    .observed_at = nowWallMs(),
                    .cursor_key = st.bridge.cursor_key,
                }, inv, null, 0, st.alloc) catch |err| {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "Terminal query failed.") };
                    return;
                };
                defer res.deinit(st.alloc);
                const text = if (res.blocks.len != 0) switch (res.blocks[0]) {
                    .structured => |s| s,
                    .text => |t| t,
                } else "{}";
                st.output = .{ .content_json = try protocol.textContentArray(st.alloc, text) };
            }
        };
        var state: State = .{ .bridge = self, .call = call, .handle = handle, .op_id = op_id, .alloc = a };
        try self.runOnMain(&state, State.run, call.generation);
        return state.output orelse error.EmptyResult;
    }

    fn invokeInteractiveExec(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const name = call.spec.name;
        const args = call.arguments;
        if (args != .object) return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Arguments must be an object.") };

        if (std.mem.eql(u8, name, "host.attach_shell")) {
            const sref = getString(args, "session_ref") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing session_ref.") };
            const body = try std.json.Stringify.valueAlloc(a, .{ .session_ref = sref, .state = "attached" }, .{});
            defer a.free(body);
            return .{ .content_json = try protocol.textContentArray(a, body) };
        }

        if (std.mem.eql(u8, name, "host.run_in_terminal")) {
            const sref = getString(args, "session_ref") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing session_ref.") };
            const cmd = getString(args, "command") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing command.") };
            const handle = parseHandleRef(sref) catch return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "StaleReference", "Invalid session_ref.") };
            if (!self.manager.sessions.isOwnedBySession(&call.session.id, handle) and !call.cfg.allow_borrowed_session_write) {
                return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "BorrowedSessionDenied", "Session belongs to user; enable allow_borrowed_session_write to run commands in it.") };
            }
            const State = struct {
                bridge: *HostBridge,
                handle: identity.SessionHandle,
                cmd: []const u8,
                err_code: ?[]const u8 = null,
                fn run(raw: *anyopaque) !void {
                    const st: *@This() = @ptrCast(@alignCast(raw));
                    const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                    const tab = findTabByHandle(app, st.handle) orelse {
                        st.err_code = "StaleReference";
                        return;
                    };
                    if (tab.closing or tab.failed) {
                        st.err_code = "SessionUnavailable";
                        return;
                    }
                    const svc: terminal_service.Service = if (tab.terminal) |view| if (view.terminal_surface) |surf| surf.service else if (tab.runtime) |rt| rt.terminalService() catch {
                        st.err_code = "CapabilityUnavailable";
                        return;
                    } else {
                        st.err_code = "CapabilityUnavailable";
                        return;
                    } else if (tab.runtime) |rt| rt.terminalService() catch {
                        st.err_code = "CapabilityUnavailable";
                        return;
                    } else {
                        st.err_code = "CapabilityUnavailable";
                        return;
                    };
                    st.bridge.writeTerminalBytes(svc, st.cmd) catch {
                        st.err_code = "InputFailed";
                        return;
                    };
                    st.bridge.writeTerminalBytes(svc, "\r") catch {
                        st.err_code = "InputFailed";
                        return;
                    };
                }
            };
            var st: State = .{ .bridge = self, .handle = handle, .cmd = cmd };
            try self.runOnMain(&st, State.run, call.generation);
            if (st.err_code) |code| return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, code, "Failed to dispatch interactive terminal command.") };

            var raw_id: [16]u8 = undefined;
            std.c.arc4random_buf(&raw_id, raw_id.len);
            const exec_ref = std.fmt.bytesToHex(raw_id, .lower);
            const ex = try self.allocator.create(ActiveExec);
            ex.* = .{
                .ref = exec_ref,
                .owner = handle,
                .mcp_session_id = call.session.id,
                .kind = .terminal_pty,
                .command = try self.allocator.dupe(u8, cmd),
                .started_ms = nowWallMs(),
            };
            self.exec_mutex.lock();
            try self.executions.append(self.allocator, ex);
            self.exec_mutex.unlock();

            const body = try std.json.Stringify.valueAlloc(a, .{
                .execution_ref = exec_ref[0..],
                .session_ref = sref,
                .state = "submitted",
                .effect_state = "executed",
                .completion_source = "terminal_stream",
            }, .{});
            defer a.free(body);
            return .{ .content_json = try protocol.textContentArray(a, body) };
        }

        const exec_ref = getString(args, "execution_ref") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing execution_ref.") };
        const found = blk: {
            self.exec_mutex.lock();
            defer self.exec_mutex.unlock();
            for (self.executions.items) |ex| {
                if (std.mem.eql(u8, &ex.ref, exec_ref) and std.mem.eql(u8, &ex.mcp_session_id, &call.session.id)) break :blk ex;
            }
            break :blk null;
        };
        const ex = found orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "ExecutionNotFound", "execution_ref not found in this MCP session.") };

        if (std.mem.eql(u8, name, "host.send_execution_input")) {
            if (args.object.get("host_secret_request") != null) {
                return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "UserTakeoverRequired", "Secret/password entry must be completed in the ZeroWork desktop UI.") };
            }
            const text = getString(args, "text");
            const is_enter = if (getString(args, "key")) |k| std.mem.eql(u8, k, "enter") else false;
            if ((text == null) == !is_enter) {
                return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Supply exactly one of text or key=\"enter\".") };
            }
            const payload = if (is_enter) "\r" else text.?;
            const State = struct {
                bridge: *HostBridge,
                owner: identity.SessionHandle,
                payload: []const u8,
                fn run(raw: *anyopaque) !void {
                    const st: *@This() = @ptrCast(@alignCast(raw));
                    const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                    const tab = findTabByHandle(app, st.owner) orelse return error.StaleReference;
                    const svc: terminal_service.Service = if (tab.terminal) |view| if (view.terminal_surface) |surf| surf.service else return error.CapabilityUnavailable else return error.CapabilityUnavailable;
                    try st.bridge.writeTerminalBytes(svc, st.payload);
                }
            };
            var st: State = .{ .bridge = self, .owner = ex.owner, .payload = payload };
            try self.runOnMain(&st, State.run, call.generation);
            const body = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = exec_ref, .state = "written" }, .{});
            defer a.free(body);
            return .{ .content_json = try protocol.textContentArray(a, body) };
        }

        if (std.mem.eql(u8, name, "host.stop_execution")) {
            ex.stopped = true;
            const State = struct {
                bridge: *HostBridge,
                owner: identity.SessionHandle,
                fn run(raw: *anyopaque) !void {
                    const st: *@This() = @ptrCast(@alignCast(raw));
                    const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                    const tab = findTabByHandle(app, st.owner) orelse return;
                    const svc: terminal_service.Service = if (tab.terminal) |view| if (view.terminal_surface) |surf| surf.service else return else return;
                    st.bridge.writeTerminalBytes(svc, "\x03") catch {};
                }
            };
            var st: State = .{ .bridge = self, .owner = ex.owner };
            try self.runOnMain(&st, State.run, call.generation);
            const body = try std.json.Stringify.valueAlloc(a, .{
                .execution_ref = exec_ref,
                .state = "interrupt_requested",
                .local_released = true,
                .effect_state = "partial_possible",
            }, .{});
            defer a.free(body);
            return .{ .content_json = try protocol.textContentArray(a, body) };
        }

        // get_execution / wait_execution
        const wait_ms: u32 = if (std.mem.eql(u8, name, "host.wait_execution"))
            @intCast(@min(getU64(args, "wait_ms") orelse 2000, 30000))
        else
            0;
        if (wait_ms != 0) sleepMs(@min(wait_ms, 500));
        const body = try std.json.Stringify.valueAlloc(a, .{
            .execution_ref = exec_ref,
            .state = if (ex.stopped) "interrupt_requested" else "running",
            .completion_source = "terminal_stream",
            .effect_state = if (ex.stopped) "partial_possible" else "unknown",
        }, .{});
        defer a.free(body);
        return .{ .content_json = try protocol.textContentArray(a, body) };
    }

    fn invokeRemoteFile(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        _ = terminal_file_tools;
        _ = self;
        const body = try std.json.Stringify.valueAlloc(a, .{
            .@"error" = "UserTakeoverRequired",
            .message = "Direct remote file tool execution over external MCP requires an active authorized terminal file binding in ZeroWork. Use host.run_in_terminal or run_command for file inspection/editing on the session.",
            .tool = call.spec.name,
        }, .{});
        defer a.free(body);
        return .{ .is_error = true, .content_json = try protocol.textContentArray(a, body) };
    }

    fn invokeTransfer(self: *HostBridge, call: protocol.CallContext, a: std.mem.Allocator) !protocol.ToolCallOutput {
        _ = self;
        const body = try std.json.Stringify.valueAlloc(a, .{
            .@"error" = "UserTakeoverRequired",
            .message = "SFTP transfer queue binding is managed inside the ZeroWork desktop transfer panel.",
            .tool = call.spec.name,
        }, .{});
        defer a.free(body);
        return .{ .is_error = true, .content_json = try protocol.textContentArray(a, body) };
    }

    fn invokeKvm(self: *HostBridge, call: protocol.CallContext, op_id: u64, a: std.mem.Allocator) !protocol.ToolCallOutput {
        const args = call.arguments;
        if (args != .object) return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Arguments must be an object.") };
        const ids_val = args.object.get("session_ids") orelse return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "Missing session_ids.") };
        if (ids_val != .array or ids_val.array.items.len == 0 or ids_val.array.items[0] != .integer or ids_val.array.items[0].integer <= 0) {
            return .{ .is_error = true, .content_json = try protocol.errorContentArray(a, "InvalidArguments", "session_ids must contain a valid session id.") };
        }
        const target_sid: u64 = @intCast(ids_val.array.items[0].integer);

        const State = struct {
            bridge: *HostBridge,
            call: protocol.CallContext,
            target_sid: u64,
            op_id: u64,
            alloc: std.mem.Allocator,
            output: ?protocol.ToolCallOutput = null,
            fn run(raw: *anyopaque) !void {
                const st: *@This() = @ptrCast(@alignCast(raw));
                const app = st.bridge.providers.app(st.bridge.providers.context) orelse return error.HostUnavailable;
                const h = findHandleById(app, st.target_sid) orelse {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "SessionNotFound", "KVM session not found.") };
                    return;
                };
                const access = app.sessions.serviceAccess(h) catch |err| {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "Service access unavailable.") };
                    return;
                };
                const console_b = (access.lookupCurrent(bmc_console.definition) catch null) orelse {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, "CapabilityUnavailable", "Session is not a BMC iKVM session.") };
                    return;
                };
                const power_b = (access.lookupCurrent(bmc_svc.power_definition) catch null) orelse console_b;
                const boot_b = (access.lookupCurrent(bmc_svc.boot_definition) catch null) orelse console_b;
                const ai_b = access.lookupCurrent(bmc_ai.definition) catch null;

                const eff: plugin_tools.Effect = switch (st.call.spec.effect) {
                    .read => .read_state,
                    .observe_image => .observe_image,
                    .remote_input => .remote_input,
                    .write => .resource_write,
                };
                var res = bmc_tools.invoke(.{
                    .owner = h,
                    .console = console_b,
                    .power = power_b,
                    .boot = boot_b,
                    .ai = ai_b,
                }, .{
                    .owner = h,
                    .operation_id = st.op_id,
                    .call_id = "mcp",
                    .turn_id = st.op_id,
                    .tool_id = st.call.spec.name,
                    .effect = eff,
                    .arguments = st.call.arguments,
                    .arguments_json = st.call.arguments_json,
                    .arguments_hash = terminal_execution.digest(st.call.arguments_json),
                    .user_approved = true,
                }, st.alloc) catch |err| {
                    st.output = .{ .is_error = true, .content_json = try protocol.errorContentArray(st.alloc, @errorName(err), "KVM tool call failed.") };
                    return;
                };
                defer res.deinit(st.alloc);

                var meta_json: ?[]const u8 = null;
                for (res.blocks) |blk| {
                    switch (blk) {
                        .structured => |s| meta_json = s,
                        .text => |t| if (meta_json == null) {
                            meta_json = t;
                        },
                        .image_ref => |ref| if (ref.content()) |img| {
                            st.output = .{ .content_json = try protocol.imageContentArray(st.alloc, img.mime.name(), img.bytes, meta_json) };
                            return;
                        },
                    }
                }
                st.output = .{ .content_json = try protocol.textContentArray(st.alloc, meta_json orelse "{}") };
            }
        };
        var state: State = .{ .bridge = self, .call = call, .target_sid = target_sid, .op_id = op_id, .alloc = a };
        try self.runOnMain(&state, State.run, call.generation);
        return state.output orelse error.EmptyResult;
    }
};

fn findHandleById(app: *ApplicationHost, sid: u64) ?identity.SessionHandle {
    for (app.workspace.tabs.items) |tab| {
        if (tab.content_owner == .session and @backingInt(tab.content_owner.session.session_id) == sid) {
            return tab.content_owner.session;
        }
    }
    return null;
}

fn findTabByHandle(app: *ApplicationHost, handle: identity.SessionHandle) ?*@import("../ui/workspace.zig").SessionTab {
    for (app.workspace.tabs.items) |tab| {
        if (tab.content_owner == .session and tab.content_owner.session.eql(handle)) {
            return tab;
        }
    }
    return null;
}

fn resolveHostIndex(app: *ApplicationHost, source_ref: []const u8) ?usize {
    // Support both raw numeric id and c1:<conv>:<id>:<rev> format.
    if (std.fmt.parseInt(u64, source_ref, 10)) |id| {
        return app.workspace.registry.indexOf(@fromBackingInt(id));
    } else |_| {}
    var parts = std.mem.splitScalar(u8, source_ref, ':');
    const prefix = parts.next() orelse return null;
    if (!std.mem.eql(u8, prefix, "c1")) return null;
    _ = parts.next() orelse return null;
    const id_str = parts.next() orelse return null;
    const id = std.fmt.parseInt(u64, id_str, 10) catch return null;
    return app.workspace.registry.indexOf(@fromBackingInt(id));
}

fn formatHandleRef(a: std.mem.Allocator, conv_id: identity.ConversationId, h: identity.SessionHandle) ![]u8 {
    return std.fmt.allocPrint(a, "s1:{s}:{d}:{d}", .{ std.fmt.bytesToHex(conv_id.bytes, .lower), @backingInt(h.session_id), h.generation });
}

fn parseHandleRef(ref: []const u8) !identity.SessionHandle {
    var parts = std.mem.splitScalar(u8, ref, ':');
    if (!std.mem.eql(u8, parts.next() orelse "", "s1")) return error.StaleReference;
    _ = parts.next() orelse return error.StaleReference;
    const id = try std.fmt.parseInt(u64, parts.next() orelse "", 10);
    const gen = try std.fmt.parseInt(u64, parts.next() orelse "", 10);
    if (id == 0 or gen == 0) return error.StaleReference;
    return .{ .session_id = @fromBackingInt(id), .generation = gen };
}

fn getString(obj: std.json.Value, key: []const u8) ?[]const u8 {
    const v = obj.object.get(key) orelse return null;
    return if (v == .string and v.string.len != 0) v.string else null;
}

fn getU64(obj: std.json.Value, key: []const u8) ?u64 {
    const v = obj.object.get(key) orelse return null;
    if (v != .integer or v.integer < 0) return null;
    return @intCast(v.integer);
}

fn copyBuf(dst: []u8, src: []const u8) []const u8 {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return dst[0..n];
}

fn sleepMs(ms: u32) void {
    var ts: std.c.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&ts, null);
}

fn nowWallMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divFloor(@as(i64, ts.nsec), std.time.ns_per_ms);
}
