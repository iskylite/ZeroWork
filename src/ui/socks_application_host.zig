//! Main-window SOCKS presentation. Native Session/Listener pointers never leave
//! SocksRouteHost; this controller reads value snapshots and preserves owners.
const std = @import("std");
const ui = @import("ui");
const ws = @import("workspace.zig");
const Application = @import("application_host.zig").ApplicationHost;
const routes = @import("../host/socks_route_host.zig");
const sessions = @import("../host/session_host.zig");
const identity = @import("../host/identity.zig");
const operations = @import("../host/operation.zig");
const ssh = @import("../proto/ssh/session.zig");
const hosts = @import("../config/hosts.zig");
const Info = @import("socks_info_view.zig");
const Config = @import("socks_config_view.zig");
const Exposure = @import("socks_exposure_confirm.zig");
const Probe = @import("../proto/ssh/socks_proxy_probe.zig");
const applog = @import("../platform/applog.zig");
const Desired = struct { legacy: ws.SessionId, mode: routes.listener.ForwardMode, target: routes.listener.Target };
const Binding = struct { legacy: ws.SessionId, owner: identity.SessionHandle };

pub const Host = struct {
    allocator: std.mem.Allocator,
    cx: *ui.Cx,
    workspace: *ws.Workspace,
    application: *Application,
    backend: *routes.Host,
    previous_auth: ?ws.ExternalAuthentication = null,
    bindings: std.ArrayList(Binding) = .empty,
    auto_attempted: std.ArrayList(identity.SessionHandle) = .empty,
    desired_forwards: std.ArrayList(Desired) = .empty,
    chip_label: ?*ui.Node = null,
    chip: ?*ui.Node = null,
    info: ?*Info.View = null,
    info_owner: ?identity.SessionHandle = null,
    /// Only the unified workspace popover observes these app-owned rows.
    /// Its session controls never receive a background owner's handle.
    background_model: ?*@import("socks_background_model.zig").Model = null,
    config: ?*Config.View = null,
    config_host_id: ?ws.HostId = null,
    config_session_id: ?ws.SessionId = null,
    config_owner: ?identity.SessionHandle = null,
    exposure_approval: ?Exposure.ApprovalScope = null,
    exposure_request: ?Exposure.ApprovalScope = null,
    exposure: ?*@import("socks_exposure_confirm.zig").View = null,
    exposure_for_start: bool = false,
    pending_start: ?ws.SessionId = null,
    pending_port: ?u16 = null,
    pending_restart: ?ws.SessionId = null,
    proxy_probe: ?*Probe.Job = null,
    probe_owner: ?identity.SessionHandle = null,
    probe_key: ?operations.OperationKey = null,
    probe_message: [160]u8 = undefined,
    probe_message_len: usize = 0,
    probe_success_expires_ns: ?i128 = null,
    last_key: ?operations.OperationKey = null,
    last_phase: ?routes.Phase = null,

    /// Independent Library lifetime is pinned by the backend's real receipt.
    pub fn init(allocator: std.mem.Allocator, cx: *ui.Cx, workspace: *ws.Workspace, application: *Application, known_hosts_path: []const u8) !Host {
        _ = known_hosts_path;
        const tasks = application.domain.tasks orelse return error.TaskDomainUnavailable;
        return .{ .allocator = allocator, .cx = cx, .workspace = workspace, .application = application, .backend = &tasks.socks };
    }

    fn sharedForward(raw: *anyopaque, binding: sessions.ServiceHandle, exit_index: ?usize) !*@import("../proto/ssh/forward_service.zig").Service {
        const application: *Application = @ptrCast(@alignCast(raw));
        return application.sshForwardService(binding, exit_index);
    }
    pub fn bindAuthentication(self: *Host) void {
        self.previous_auth = self.workspace.external_auth;
        self.workspace.external_auth = .{ .context = self, .pending = pendingAuth, .pending_for = pendingAuthFor, .submit = submitAuth, .cancel = cancelAuth, .host = authHost, .parent = authParent, .host_key = authHostKey, .totp = authTotp };
    }
    fn pendingAuth(raw: *anyopaque) ?routes.auth.Snapshot {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.previous_auth) |previous| if (previous.pending(previous.context)) |value| return value;
        return self.backend.pendingAuthenticationFor(self, ownsAuth);
    }
    fn ownsAuth(raw: *const anyopaque, owner: identity.SessionHandle) bool {
        const self: *const Host = @ptrCast(@alignCast(raw));
        return self.application.domain.ownerForHandle(owner) == self.application;
    }
    fn pendingAuthFor(raw: *anyopaque, owner: identity.SessionHandle) ?routes.auth.Snapshot {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.previous_auth) |previous| {
            if (previous.pending_for) |pending| {
                if (pending(previous.context, owner)) |value| return value;
            } else if (previous.pending(previous.context)) |value| {
                if (value.identity.key.owner.eql(.{ .session = owner })) return value;
            }
        }
        if (!ownsAuth(raw, owner)) return null;
        return self.backend.pendingAuthenticationFor(&owner, struct {
            fn accepts(context: *const anyopaque, candidate: identity.SessionHandle) bool {
                const requested: *const identity.SessionHandle = @ptrCast(@alignCast(context));
                return candidate.eql(requested.*);
            }
        }.accepts);
    }
    fn submitAuth(raw: *anyopaque, request: routes.auth.RequestIdentity, reply: routes.auth.Reply) !void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.backend.authenticationHostFor(request) != null) return self.backend.submitAuthentication(request, reply);
        if (self.previous_auth) |previous| return previous.submit(previous.context, request, reply);
        return error.StaleAuthentication;
    }
    fn cancelAuth(raw: *anyopaque, request: routes.auth.RequestIdentity) bool {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.backend.cancelAuthentication(request)) return true;
        return if (self.previous_auth) |previous| previous.cancel(previous.context, request) else false;
    }
    fn authHost(raw: *anyopaque, request: routes.auth.RequestIdentity) ?hosts.HostConfig {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.backend.authenticationHostFor(request)) |value| return value;
        return if (self.previous_auth) |previous| previous.host(previous.context, request) else null;
    }
    fn authParent(raw: *anyopaque, request: routes.auth.RequestIdentity) ?*ui.Node {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.backend.authenticationHostFor(request) != null) {
            const owner = switch (request.key.owner) {
                .session => |value| value,
                else => return null,
            };
            if (!ownsAuth(raw, owner)) return null;
            if (self.application.domain.backgrounds) |background| if (background.owns(owner)) return self.cx.root;
            return self.workspace.overlayOwner(owner);
        }
        return if (self.previous_auth) |previous| previous.parent(previous.context, request) else null;
    }
    fn authHostKey(raw: *anyopaque, request: routes.auth.RequestIdentity) ?routes.host_key.Request {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.backend.authenticationHostKey(request)) |value| return value;
        return if (self.previous_auth) |previous| previous.host_key(previous.context, request) else null;
    }
    fn authTotp(raw: *anyopaque, request: routes.auth.RequestIdentity, now: @import("../proto/ssh/totp_prefill.zig").Time) !?@import("../proto/ssh/totp_prefill.zig").Suggestion {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.previous_auth) |previous| if (previous.totp) |suggest| if (try suggest(previous.context, request, now)) |value| return value;
        return self.backend.authenticationTotp(request, now);
    }
    fn activeSession(self: *Host) ?ws.SessionId {
        if (self.workspace.active_group_view) |group| {
            for (self.workspace.group_views.items) |view| if (view.id == group) return view.focused;
            return null;
        }
        const active = self.workspace.active_tab orelse return null;
        if (active >= self.workspace.tabs.items.len) return null;
        return self.workspace.tabs.items[active].id;
    }
    fn activeOwner(self: *Host) ?identity.SessionHandle {
        return self.application.ownerForLegacy(self.activeSession() orelse return null);
    }
    fn activeSnapshot(self: *Host) ?routes.Snapshot {
        return self.backend.snapshot(self.activeOwner() orelse return null);
    }
    fn configured(self: *Host, legacy: ws.SessionId) ?hosts.HostConfig {
        const tab = self.workspace.sessionTab(legacy) orelse return null;
        var host = (tab.host_snapshot orelse return null).value;
        if (!host.socks_enabled) {
            host.socks_port = self.workspace.app_config.ssh.socks_port;
            host.socks_bind = self.workspace.app_config.ssh.socks_bind;
        }
        return host;
    }
    pub fn hasLive(self: *Host, legacy: ws.SessionId) bool {
        for (self.bindings.items) |binding| if (binding.legacy == legacy) if (self.backend.snapshot(binding.owner)) |value| {
            if (value.cleanup != .released) return true;
        };
        return false;
    }
    /// Freeze the actual owner, physical binding, listener operation and
    /// effective configuration for close approvals. Traffic counters are not
    /// part of the approval identity: new relay bytes do not change intent.
    pub fn closeImpact(self: *Host, legacy: ws.SessionId) @import("group_close_controller.zig").Impact {
        var result: @import("group_close_controller.zig").Impact = .{};
        const owner = self.application.ownerForLegacy(legacy) orelse return result;
        const value = self.backend.snapshot(owner) orelse return result;
        if (value.cleanup == .released) return result;
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.asBytes(&owner.session_id));
        hash.update(std.mem.asBytes(&owner.generation));
        hash.update(std.mem.asBytes(&value.binding.binding_id));
        hash.update(std.mem.asBytes(&value.binding.binding_generation));
        hash.update(std.mem.asBytes(&value.key.operation_id));
        hash.update(std.mem.asBytes(&value.key.attempt_id));
        hash.update(std.mem.asBytes(&value.requested_port));
        hash.update(std.mem.asBytes(&value.local_port));
        hash.update(std.mem.asBytes(&value.bind127));
        hash.update(std.mem.asBytes(&value.max_connections));
        const selected = value.exit_index orelse std.math.maxInt(usize);
        hash.update(std.mem.asBytes(&selected));
        result.socks = hash.final();
        if (result.socks == 0) result.socks = 1;
        if (value.cleanup == .unknown) result.unknown = result.socks;
        var writer = std.Io.Writer.fixed(&result.detail);
        writer.print("SOCKS #{d} · {s}:{d} · {s} · 操作 {d}", .{ @backingInt(owner.session_id), if (value.bind127) "127.0.0.1" else "0.0.0.0", value.local_port, @tagName(value.phase), value.key.operation_id }) catch {};
        result.detail_len = writer.buffered().len;
        return result;
    }
    pub fn stopForSession(self: *Host, legacy: ws.SessionId) sessions.CloseReceipt {
        self.cancelProbeFor(legacy);
        var receipt: sessions.CloseReceipt = .released;
        for (self.bindings.items) |binding| if (binding.legacy == legacy) {
            const value = self.backend.requestStop(binding.owner);
            if (value == .unknown) receipt = .unknown else if (value == .awaiting and receipt == .released) receipt = .awaiting;
        };
        self.cx.scheduleRedrawAfterNs(20 * std.time.ns_per_ms);
        return receipt;
    }
    pub fn closeForSession(self: *Host, legacy: ws.SessionId) sessions.CloseReceipt {
        self.cancelProbeFor(legacy);
        var receipt: sessions.CloseReceipt = .released;
        if (self.application.ownerForLegacy(legacy)) |owner| receipt = self.backend.requestSessionClose(owner);
        for (self.bindings.items) |binding| if (binding.legacy == legacy) {
            const value = self.backend.requestSessionClose(binding.owner);
            if (value == .unknown) receipt = .unknown else if (value == .awaiting and receipt == .released) receipt = .awaiting;
        };
        self.cx.scheduleRedrawAfterNs(20 * std.time.ns_per_ms);
        return receipt;
    }
    fn cancelProbeFor(self: *Host, legacy: ws.SessionId) void {
        const owner = self.probe_owner orelse return;
        for (self.bindings.items) |binding| if (binding.legacy == legacy and binding.owner.eql(owner)) {
            if (self.proxy_probe) |probe| probe.cancel();
            self.probe_owner = null;
            self.probe_key = null;
            self.probe_message_len = 0;
            self.probe_success_expires_ns = null;
            return;
        };
    }
    fn testProxy(self: *Host, legacy: ws.SessionId, owner: identity.SessionHandle) void {
        if (self.desiredForward(legacy)) |desired| if (desired.mode != .socks5) {
            if (self.config) |view| view.setError("固定转发请连接监听端口验证目标服务");
            self.workspace.status("固定转发请连接监听端口验证目标服务");
            return;
        };
        const value = self.backend.snapshot(owner) orelse {
            if (self.config) |view| view.setError("请先开启当前会话的转发");
            return;
        };
        if (value.phase != .ready or self.proxy_probe != null) return;
        const target = self.backend.exitHost(value.owner) orelse return;
        self.proxy_probe = Probe.Job.start(self.allocator, .{ .local_port = value.local_port, .target_host = target.host, .target_port = target.port }) catch |err| {
            self.workspace.statusFailure(@errorName(err));
            return;
        };
        self.probe_owner = value.owner;
        self.probe_key = value.key;
        self.probe_message_len = 0;
        self.probe_success_expires_ns = null;
        self.cx.scheduleRedrawAfterNs(25 * std.time.ns_per_ms);
    }
    fn desiredForward(self: *Host, legacy: ws.SessionId) ?Desired {
        for (self.desired_forwards.items) |item| if (item.legacy == legacy) return item;
        return null;
    }
    fn modeName(mode: routes.listener.ForwardMode) []const u8 {
        return switch (mode) {
            .socks5 => "SOCKS5",
            .local => "本地转发",
            .remote => "远端转发",
        };
    }
    fn showConfig(self: *Host) void {
        const view = self.config orelse return;
        if (view.visible) {
            if (configOverlayOwner(self) == null) self.workspace.status("请返回原会话完成端口转发配置");
            return;
        }
        const legacy = self.activeSession() orelse return;
        const host = self.configured(legacy) orelse return;
        const owner = self.application.ownerForLegacy(legacy) orelse return;
        const tab = self.workspace.sessionTab(legacy) orelse return;
        const hops = self.backend.sourceRoute(owner) catch return;
        self.config_host_id = tab.host_id;
        self.config_session_id = legacy;
        self.config_owner = owner;
        var choices: [9]Config.Route = undefined;
        choices[0] = .{ .label = "链路末端", .index = null };
        for (hops, 0..) |hop, index| choices[index + 1] = .{ .label = if (hop.display_name.len == 0) hop.endpoint.host else hop.display_name, .index = index };
        view.setOwner(host.name, legacy);
        const desired = self.desiredForward(legacy);
        if (self.info) |info| info.hide();
        self.info_owner = null;
        view.show(.{ .mode = if (desired) |d| d.mode else .socks5, .target_host = if (desired) |*d| if (d.target.len > 0) d.target.name() else "127.0.0.1" else "127.0.0.1", .target_port = if (desired) |d| if (d.target.port != 0) d.target.port else 8080 else 8080, .port = host.socks_port, .bind = host.socks_bind, .exit = host.socks_exit, .auto_start = host.socks_auto_start, .max_connections = host.socks_max_connections }, choices[0 .. hops.len + 1]) catch |err| view.setError(@errorName(err));
    }
    fn currentConfigOwner(self: *Host) ?identity.SessionHandle {
        const original = self.config_owner orelse return null;
        const current = self.application.ownerForLegacy(self.config_session_id orelse return null) orelse return null;
        return if (original.eql(current)) original else null;
    }
    pub fn configOverlayOwner(raw: *anyopaque) ?*ui.Node {
        const self: *Host = @ptrCast(@alignCast(raw));
        return self.workspace.overlayOwner(self.currentConfigOwner() orelse return null);
    }
    pub fn exposureOverlayOwner(raw: *anyopaque) ?*ui.Node {
        const self: *Host = @ptrCast(@alignCast(raw));
        const request = self.exposure_request orelse return null;
        if (self.exposure_for_start) return self.workspace.overlayOwner(request.owner);
        const owner = self.currentConfigOwner() orelse return null;
        if (!request.owner.eql(owner) or self.workspace.overlayOwner(owner) == null) return null;
        const view = self.config orelse return null;
        return if (view.visible) view.card else null;
    }
    pub fn saveConfig(raw: *anyopaque, draft: Config.Draft) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        const view = self.config orelse return;
        const legacy = self.config_session_id orelse return;
        _ = self.currentConfigOwner() orelse return;
        const tab = self.workspace.sessionTab(legacy) orelse {
            view.setError("会话已关闭");
            return;
        };
        const fixed_target: routes.listener.Target = if (draft.mode == .socks5) .{} else routes.listener.Target.init(draft.target_host, draft.target_port) catch {
            view.setError("目标地址或端口无效");
            return;
        };
        var desired_index: ?usize = null;
        for (self.desired_forwards.items, 0..) |entry, index| if (entry.legacy == legacy) {
            desired_index = index;
            break;
        };
        if (desired_index == null) self.desired_forwards.ensureUnusedCapacity(self.allocator, 1) catch {
            view.setError("内存不足");
            return;
        };
        var host = self.configured(legacy) orelse return;
        host.socks_enabled = true;
        host.socks_port = draft.port;
        host.socks_bind = draft.bind;
        host.socks_exit = draft.exit;
        host.socks_auto_start = draft.auto_start;
        host.socks_max_connections = draft.max_connections;
        var next = @import("session_lifecycle.zig").Snapshot(hosts.HostConfig).init(self.allocator, host) catch {
            view.setError("内存不足");
            return;
        };
        if (draft.persist) {
            const index = self.workspace.hostIndex(self.config_host_id orelse {
                next.deinit();
                return;
            }) orelse {
                next.deinit();
                view.setError("主机配置已移除");
                return;
            };
            if (self.workspace.registry.hosts[index].connection_id != host.connection_id) {
                next.deinit();
                view.setError("主机配置已变更，请重新打开转发设置");
                return;
            }
            self.workspace.saveSocksConfiguration(host) catch |err| {
                next.deinit();
                view.setError(@errorName(err));
                return;
            };
        }
        const desired: Desired = .{ .legacy = legacy, .mode = draft.mode, .target = fixed_target };
        if (desired_index) |index| self.desired_forwards.items[index] = desired else self.desired_forwards.appendAssumeCapacity(desired);
        if (tab.host_snapshot) |*previous| previous.deinit();
        tab.host_snapshot = next;
        if (self.hasLive(legacy)) {
            self.pending_restart = legacy;
            _ = self.stopForSession(legacy);
        }
        view.hide();
        self.workspace.status(if (draft.persist) "转发配置已保存" else "转发配置已应用到当前会话");
    }
    pub fn testConfig(raw: *anyopaque, draft: Config.Draft) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        const legacy = self.config_session_id orelse return;
        const owner = self.currentConfigOwner() orelse return;
        if (draft.mode != .socks5) {
            if (self.config) |view| view.setError("固定转发请应用配置后连接监听端口验证目标服务");
            return;
        }
        const value = self.backend.snapshot(owner) orelse {
            if (self.config) |view| view.setError("请先开启当前会话的转发");
            return;
        };
        if (value.phase != .ready or value.requested_port != draft.port or value.bind127 != std.mem.eql(u8, draft.bind, "127.0.0.1") or value.exit_index != draft.exit) {
            if (self.config) |view| view.setError("请先应用这组参数，再测试当前代理");
            return;
        }
        self.testProxy(legacy, owner);
    }
    pub fn cancelConfig(raw: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (!self.exposure_for_start and self.exposure_request != null) {
            if (self.exposure) |view| view.hide();
            exposureCancelled(self);
        }
        if (self.config) |view| view.hide();
    }
    pub fn confirmExposure(raw: *anyopaque, bind: []const u8) bool {
        const self: *Host = @ptrCast(@alignCast(raw));
        const owner = self.currentConfigOwner() orelse return false;
        const draft = (self.config orelse return false).draft;
        const request: Exposure.ApprovalScope = .{ .owner = owner, .mode = draft.mode, .exit_index = draft.exit, .port = draft.port, .target = if (draft.mode == .socks5) .{} else routes.listener.Target.init(draft.target_host, draft.target_port) catch return false };
        if (self.exposure_approval) |approved| if (approved.eql(request)) return true;
        if (self.exposure_request != null) return false;
        self.exposure_request = request;
        self.exposure_for_start = false;
        if (self.exposure) |view| view.showScoped(bind, request, self.exposureExitName(request)) catch {};
        return false;
    }
    pub fn exposureConfirmed(raw: *anyopaque, _: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        const requested = self.exposure_request orelse return;
        const current = if (self.exposure_for_start) self.application.ownerForLegacy(self.pending_start orelse return) orelse return else self.currentConfigOwner() orelse return;
        if (!requested.owner.eql(current)) return;
        self.exposure_approval = requested;
        self.exposure_request = null;
        if (self.exposure_for_start) {
            self.exposure_for_start = false;
            const legacy = self.pending_start orelse return;
            const port = self.pending_port;
            self.pending_start = null;
            self.pending_port = null;
            self.startLegacy(legacy, port);
        } else if (self.config) |view| view.act(view.pending_action);
    }
    pub fn exposureCancelled(raw: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        self.pending_start = null;
        self.pending_port = null;
        self.exposure_for_start = false;
        self.exposure_request = null;
    }
    fn exposureExitName(self: *Host, request: Exposure.ApprovalScope) []const u8 {
        const spec = self.application.sessions.engineSpec(request.owner) orelse return "—";
        const selected = routes.selectExit(spec, request.exit_index) catch return "—";
        return switch (selected) {
            .saved => |saved| saved.immutable_config.endpoint.host,
            .temporary_ssh => |temporary| temporary.structured_endpoint.host,
            else => "—",
        };
    }
    fn rendererForwarding(tab: *const ws.SessionTab) ?@import("../host/plugin_ui_contract.zig").ForwardingStatus {
        if (tab.closing) return null;
        const renderer = tab.plugin_renderer orelse return null;
        const project = renderer.vtable.forwarding_status orelse return null;
        return project(renderer.context);
    }

    pub fn hasRendererForwarding(self: *Host) bool {
        const tab = self.workspace.sessionTab(self.activeSession() orelse return false) orelse return false;
        return rendererForwarding(tab) != null;
    }

    fn automaticForwardingData(tab: *const ws.SessionTab, forwarding: @import("../host/plugin_ui_contract.zig").ForwardingStatus) Info.Data {
        return .{
            .read_only = true,
            .configured = forwarding.state != .direct,
            .state = switch (forwarding.state) {
                .direct, .idle => .off,
                .connecting => .connecting,
                .listening => .running,
                .stopping => .stopping,
                .disconnected => .paused,
            },
            .status_label = if (forwarding.state == .direct) "直接连接" else null,
            .intro_label = switch (forwarding.state) {
                .idle => "打开网页时自动启动转发",
                .listening => "网页会话正在使用此代理",
                .disconnected => "可在网页内重新连接",
                else => null,
            },
            .connections = forwarding.connections,
            .uploaded = forwarding.uploaded,
            .downloaded = forwarding.downloaded,
            .error_text = forwarding.error_text,
            .logs = forwarding.logs,
            .port = if (forwarding.state == .listening) forwarding.state.listening else 0,
            .host = tab.titleSlice(),
            .exit = forwarding.exit,
        };
    }

    fn snapshotState(value: ?routes.Snapshot) Info.State {
        return if (value) |snapshot| switch (snapshot.phase) {
            .ready => .running,
            .connecting => .connecting,
            .paused => .paused,
            .closing => .stopping,
            .failed, .cleanup_unknown => .failed,
            .closed => if (snapshot.failure != null) .failed else .off,
        } else .off;
    }

    pub const Summary = struct { label: []const u8, active: bool };
    // Read the same current owner as the details window without opening it or
    // consulting UI state left behind by a previously viewed session.
    pub fn currentForwarding(self: *Host) ?Summary {
        const legacy = self.activeSession() orelse return null;
        const tab = self.workspace.sessionTab(legacy) orelse return null;
        const current = self.activeOwner() orelse return null;
        if (tab.closing or tab.archived or tab.owned_pending or !tab.content_owner.eql(.{ .session = current })) return null;
        if (rendererForwarding(tab)) |forwarding| {
            const data = automaticForwardingData(tab, forwarding);
            return forwardingSummary(data.state, data.configured, data.status_label);
        }
        const host = self.configured(legacy) orelse return null;
        if (host.protocol != .ssh) return null;
        return forwardingSummary(snapshotState(self.activeSnapshot()), host.socks_enabled or self.desiredForward(legacy) != null, null);
    }

    fn forwardingSummary(state: Info.State, configured_: bool, label: ?[]const u8) Summary {
        return .{ .label = label orelse switch (state) {
            .running => "运行中",
            .connecting => "启动中",
            .paused => "连接已断开",
            .stopping => "停止中",
            .failed => "启动失败",
            .off => if (configured_) "配置已就绪" else "未配置",
        }, .active = state == .running };
    }

    pub fn hasBackgroundRows(self: *const Host) bool {
        return if (self.background_model) |model| model.rows.items.len != 0 else false;
    }
    pub fn backgroundIsListening(self: *const Host) bool {
        const model = self.background_model orelse return false;
        for (model.rows.items) |row| if (row.phase == .listening) return true;
        return false;
    }
    pub fn showInfo(self: *Host) void {
        const info = self.info orelse return;
        const owner = if (self.currentForwarding() != null) self.activeOwner() else null;
        if (owner == null and !self.hasBackgroundRows()) return;
        self.info_owner = owner;
        self.updateInfo();
        if (self.chip) |chip| info.showNode(chip);
    }
    fn infoOwnerIsCurrent(self: *Host) bool {
        const opened = self.info_owner orelse return false;
        const current = self.activeOwner() orelse return false;
        return opened.eql(current);
    }
    fn updateInfo(self: *Host) void {
        const info = self.info orelse return;
        if (!self.infoOwnerIsCurrent() or self.currentForwarding() == null) {
            self.info_owner = null;
            // On tab change or reconnect, never retarget an open current rule.
            // Independent background rows can still be inspected and controlled.
            if (self.hasBackgroundRows() and !info.logs_visible) {
                info.withoutCurrent();
            } else {
                info.hide();
            }
            return;
        }
        const legacy = self.activeSession() orelse return;
        const tab = self.workspace.sessionTab(legacy) orelse return;
        if (rendererForwarding(tab)) |forwarding| {
            info.update(automaticForwardingData(tab, forwarding)) catch {};
            return;
        }
        const host = self.configured(legacy) orelse return;
        const value = self.activeSnapshot();
        const stats: ?routes.listener.Stats = if (value) |snapshot| snapshot.stats else null;
        const exit = if (value) |snapshot| self.backend.exitHost(snapshot.owner) else null;
        const state = snapshotState(value);
        const desired = self.desiredForward(self.activeSession() orelse return);
        const mode = if (desired) |d| d.mode else .socks5;
        var log_buffer: [4096]u8 = undefined;
        info.update(.{
            .mode = mode,
            .configured = host.socks_enabled or desired != null,
            .target_host = if (desired) |*d| if (d.target.len > 0) d.target.name() else "" else "",
            .target_port = if (desired) |d| d.target.port else 0,
            .state = state,
            .session_id = self.activeSession(),
            .port = if (value) |snapshot| if (snapshot.local_port != 0) snapshot.local_port else if (state == .running) null else host.socks_port else host.socks_port,
            .host = tab.titleSlice(),
            .exit = if (exit) |target| target.name else host.name,
            .bind = if (value) |snapshot| if (snapshot.bind127) "127.0.0.1" else "0.0.0.0" else host.socks_bind,
            .connections = if (stats) |v| v.connections_active else null,
            .uploaded = if (stats) |v| v.bytes_up else null,
            .downloaded = if (stats) |v| v.bytes_down else null,
            .error_text = if (value) |snapshot| if (snapshot.failure) |err| @errorName(err) else "" else "",
            .logs = if (value) |snapshot| snapshot.diagnostics.format(&log_buffer) else "",
            .test_result = if (value != null and self.probe_key != null and value.?.key.eql(self.probe_key.?)) self.probe_message[0..self.probe_message_len] else "",
        }) catch {};
    }
    pub fn infoAction(raw: *anyopaque, action: Info.Action) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        // A retained card must never retarget its controls after a tab switch
        // or a reconnect changes the session generation.
        if (!self.infoOwnerIsCurrent() or self.currentForwarding() == null) {
            if (self.info) |info| info.hide();
            self.info_owner = null;
            return;
        }
        const tab = self.workspace.sessionTab(self.activeSession() orelse return) orelse return;
        if (rendererForwarding(tab)) |forwarding| {
            if (action == .copy_export and forwarding.state == .listening) {
                var buffer: [32]u8 = undefined;
                const address = std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{forwarding.state.listening}) catch return;
                if (self.info) |info| info.copy_feedback.copy(address);
            }
            return;
        }
        switch (action) {
            .logs, .logs_back => {},
            .start => self.commandToggle(null),
            .stop => _ = self.stopForSession(self.activeSession() orelse return),
            .config => self.showConfig(),
            .test_proxy => self.testProxy(self.activeSession() orelse return, self.info_owner orelse return),
            .copy_export => {
                const value = self.activeSnapshot() orelse return;
                if (value.phase != .ready or value.local_port == 0) return;
                var buffer: [128]u8 = undefined;
                const command = std.fmt.bufPrint(&buffer, "export ALL_PROXY=socks5://127.0.0.1:{d}", .{value.local_port}) catch return;
                const success = ui.platform_services.clipboardSetText(self.cx.system_sdk, command);
                if (self.info) |info| info.copy_feedback.report(success);
            },
        }
        self.updateInfo();
    }
    pub fn commandToggle(self: *Host, requested_port: ?u16) void {
        const legacy = self.activeSession() orelse return;
        if (self.activeSnapshot()) |value| if (value.cleanup != .released) {
            _ = self.stopForSession(legacy);
            if (value.cleanup == .unknown) _ = self.backend.retryCleanup(value.owner) catch {};
            return;
        };
        self.startLegacy(legacy, requested_port);
    }
    fn startLegacy(self: *Host, legacy: ws.SessionId, requested_port: ?u16) void {
        var host = self.configured(legacy) orelse {
            self.workspace.status("当前会话不支持网络转发");
            return;
        };
        const owner = self.application.ownerForLegacy(legacy) orelse return;
        if (requested_port) |port| host.socks_port = port;
        if (!std.mem.eql(u8, host.socks_bind, "127.0.0.1") and !std.mem.eql(u8, host.socks_bind, "0.0.0.0")) {
            self.workspace.status("转发绑定地址无效");
            return;
        }
        const desired = self.desiredForward(legacy);
        const request: Exposure.ApprovalScope = .{ .owner = owner, .mode = if (desired) |d| d.mode else .socks5, .exit_index = host.socks_exit, .port = host.socks_port, .target = if (desired) |d| d.target else .{} };
        const exposed = if (self.exposure_approval) |approved| approved.eql(request) else false;
        if (!std.mem.eql(u8, host.socks_bind, "127.0.0.1") and !exposed) {
            if (self.exposure_request != null) return;
            self.pending_start = legacy;
            self.pending_port = requested_port;
            self.exposure_request = request;
            self.exposure_for_start = true;
            if (self.exposure) |view| view.showScoped(host.socks_bind, request, self.exposureExitName(request)) catch {};
            return;
        }
        self.backend.options.presentation = if (self.workspace.app_config.ssh.otp_modal) .otp_modal else .protected_form;
        self.backend.options.presentation_config_revision = self.workspace.app_config.config_revision;
        self.backend.options.totp_autofill = self.workspace.app_config.ssh.totp_autofill;
        self.backend.options.timeout_ms = @as(u32, self.workspace.app_config.ssh.connect_timeout_sec) * 1000;
        self.bindings.ensureUnusedCapacity(self.allocator, 1) catch return;
        _ = self.backend.start(owner, .{ .exit_index = host.socks_exit, .listener = .{ .mode = if (desired) |d| d.mode else .socks5, .target = if (desired) |d| d.target else .{}, .requested_port = host.socks_port, .bind127 = std.mem.eql(u8, host.socks_bind, "127.0.0.1"), .exposure_confirmed = exposed, .max_connections = host.socks_max_connections } }) catch |err| {
            self.workspace.statusFailure(@errorName(err));
            return;
        };
        var recorded = false;
        for (self.bindings.items) |binding| if (binding.owner.eql(owner)) {
            recorded = true;
            break;
        };
        if (!recorded) self.bindings.appendAssumeCapacity(.{ .legacy = legacy, .owner = owner });
        var attempted = false;
        for (self.auto_attempted.items) |previous| if (previous.eql(owner)) {
            attempted = true;
            break;
        };
        if (!attempted) self.auto_attempted.append(self.allocator, owner) catch {};
        self.workspace.status(if (desired) |d| switch (d.mode) {
            .socks5 => "正在开启 SOCKS5 转发…",
            .local => "正在开启本地转发…",
            .remote => "正在申请远端监听…",
        } else "正在开启 SOCKS5 转发…");
        self.cx.scheduleRedrawAfterNs(20 * std.time.ns_per_ms);
    }
    pub fn refreshChip(self: *Host) void {
        const label = self.chip_label orelse return;
        const tab = if (self.activeSession()) |legacy| self.workspace.sessionTab(legacy) else null;
        const automatic = if (tab) |session_tab| rendererForwarding(session_tab) else null;
        const snapshot = self.activeSnapshot();
        const state_description: []const u8 = if (automatic) |forwarding| switch (forwarding.state) {
            .direct => "直接连接",
            .idle => "未启动",
            .connecting => "启动中",
            .listening => "运行中",
            .stopping => "停止中",
            .disconnected => "已断开",
        } else if (snapshot) |value| switch (value.phase) {
            .ready => "运行中",
            .connecting => "启动中",
            .paused => "已暂停",
            .failed => "启动失败",
            .cleanup_unknown => "清理异常",
            .closing => "停止中",
            .closed => if (value.failure != null) "失败" else "已停止",
        } else "未启动";
        label.setTextContent(self.allocator, "端口转发") catch return;
        if (self.chip) |chip| if (chip.behavior.interaction.a11y) |*props| {
            props.label = "端口转发";
            props.description = state_description;
        };
        const colors = @import("app_theme.zig").current();
        const ForwardColors = @import("socks_info_styles.zig");
        const state_color = if (automatic) |forwarding| switch (forwarding.state) {
            .listening => ForwardColors.text(.success),
            .connecting, .stopping => ForwardColors.text(.warning),
            .disconnected => ForwardColors.text(.danger),
            .direct, .idle => colors.fg_2,
        } else if (snapshot) |value| switch (value.phase) {
            .ready => ForwardColors.text(.success),
            .connecting, .paused, .closing => ForwardColors.text(.warning),
            .failed, .cleanup_unknown => ForwardColors.text(.danger),
            .closed => if (value.failure != null) ForwardColors.text(.danger) else colors.fg_2,
        } else colors.fg_2;
        const state_ink = ForwardColors.statusBarInk(state_color);
        label.setTextColor(colors.fg_1);
        if (self.chip) |chip| for (chip.children.items) |child| {
            if (child.getIcon() != null) _ = child.setTint(state_ink);
        };
        label.markRenderDirty();
    }
    fn poll(self: *Host) void {
        if (self.config) |view| if (view.visible and self.currentConfigOwner() == null) cancelConfig(self);
        if (self.exposure_request) |request| if (self.exposure_for_start) {
            const current = if (self.pending_start) |legacy| self.application.ownerForLegacy(legacy) else null;
            if (current == null or !request.owner.eql(current.?)) {
                if (self.exposure) |view| view.hide();
                exposureCancelled(self);
            }
        };
        if (self.probe_success_expires_ns) |deadline| {
            if (@import("../platform/realtime.zig").monotonicNs() >= deadline) {
                self.probe_message_len = 0;
                self.probe_success_expires_ns = null;
            }
        }
        _ = self.backend.safeTick() catch |err| {
            applog.warn(.ui, "SOCKS5 owner tick: {s}", .{@errorName(err)});
        };
        // Reconnect advances the domain generation while the native facade
        // and local port persist. Close gestures bind to the new real owner.
        for (self.workspace.tabs.items) |tab| if (self.application.ownerForLegacy(tab.id)) |owner| if (self.backend.snapshot(owner)) |value| {
            var recorded = false;
            for (self.bindings.items) |binding| if (binding.owner.eql(value.owner)) {
                recorded = true;
                break;
            };
            if (!recorded) self.bindings.append(self.allocator, .{ .legacy = tab.id, .owner = value.owner }) catch {};
        };
        if (self.pending_restart) |legacy| if (!self.hasLive(legacy)) {
            self.pending_restart = null;
            self.startLegacy(legacy, null);
        };
        if (self.proxy_probe) |probe| {
            if (probe.poll()) |result| {
                const value = if (self.probe_owner) |owner| self.backend.snapshot(owner) else null;
                const current = value != null and self.probe_key != null and value.?.key.eql(self.probe_key.?) and value.?.phase == .ready;
                if (current) {
                    const succeeded = result.status == .succeeded;
                    var timestamp_buffer: [32]u8 = undefined;
                    const timestamp = @import("../proto/ssh/forward_diagnostics.zig").formatTimestamp(&timestamp_buffer, @import("../platform/realtime.zig").milliseconds(undefined));
                    const text = std.fmt.bufPrint(&self.probe_message, "{s} - {s} - {d} ms", .{ timestamp, if (succeeded) "SOCKS CONNECT 成功" else if (result.failure) |err| @errorName(err) else "SOCKS CONNECT 失败", result.elapsed_ms }) catch "";
                    self.probe_message_len = text.len;
                    self.probe_success_expires_ns = if (succeeded) @import("../platform/realtime.zig").monotonicNs() + 5 * std.time.ns_per_s else null;
                    if (succeeded) self.cx.scheduleRedrawAfterNs(5 * std.time.ns_per_s);
                    if (self.config) |view| if (view.visible) if (self.currentConfigOwner()) |owner| if (owner.eql(value.?.owner)) {
                        if (succeeded) view.setSuccess(text) else view.setError(text);
                    };
                }
                probe.deinit();
                self.proxy_probe = null;
            } else self.cx.scheduleRedrawAfterNs(25 * std.time.ns_per_ms);
        }
        if (!self.backend.shutting_down) for (self.workspace.tabs.items) |tab| {
            const host = self.configured(tab.id) orelse continue;
            if (!host.socks_auto_start) continue;
            const owner = self.application.ownerForLegacy(tab.id) orelse continue;
            var attempted = false;
            for (self.auto_attempted.items) |previous| if (previous.eql(owner)) {
                attempted = true;
                break;
            };
            if (attempted) continue;
            if (self.application.sessions.queryService(owner, .forward) != .available) continue;
            self.auto_attempted.append(self.allocator, owner) catch continue;
            self.startLegacy(tab.id, null);
        };
        if (self.activeSnapshot()) |value| {
            if (self.last_key == null or !self.last_key.?.eql(value.key) or self.last_phase == null or self.last_phase.? != value.phase) {
                if (value.phase == .ready) self.workspace.status("端口转发已开启") else if (value.phase == .closed) self.workspace.status(if (value.failure) |err| @errorName(err) else "端口转发已停止");
                self.last_key = value.key;
                self.last_phase = value.phase;
            }
        }
        if (self.info) |view| if (view.root.style.display != .none or view.logs_visible) self.updateInfo();
        var transitional = self.pending_restart != null;
        if (!transitional) {
            for (self.bindings.items) |binding| {
                const value = self.backend.snapshot(binding.owner) orelse continue;
                if (value.phase == .connecting or value.phase == .closing or value.phase == .cleanup_unknown or value.cleanup == .awaiting) {
                    transitional = true;
                    break;
                }
            }
        }
        if (transitional) {
            self.cx.scheduleRedrawAfterNs(40 * std.time.ns_per_ms);
        }
    }
    pub fn hookRun(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Host = @ptrCast(@alignCast(raw));
        self.poll();
        return .done;
    }
    pub fn cleanup(self: *Host) void {
        self.cx.removeAfterLayoutHook(self);
        if (self.workspace.external_auth) |external| {
            if (external.context == @as(*anyopaque, self)) self.workspace.external_auth = self.previous_auth;
        }
        if (self.proxy_probe) |probe| probe.deinit();
        self.proxy_probe = null;
        // The process domain owns listeners, authentication bridges and SSH
        // Library. A window only releases its presentation and local probe.
        self.bindings.deinit(self.allocator);
        self.auto_attempted.deinit(self.allocator);
        self.desired_forwards.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};
