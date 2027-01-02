//! Window adapter for the public plugin facades. Only this host retains the
//! native App. Controller contexts carry owner IDs and restricted interfaces.
const std = @import("std");
const ui = @import("ui");
const application = @import("application_host.zig");
const identity = @import("../host/identity.zig");
const contexts = @import("../host/host_context.zig");
const operations = @import("../host/operation_store.zig");
const challenges = @import("../host/challenge_host.zig");
const content = @import("../host/content_context.zig");
const frame = @import("../host/frame_texture_sink.zig");
const contents = @import("plugin_content_host.zig");
const notify = @import("../host/notification_host.zig");
const presenter = @import("notification_presenter.zig");
const NotificationPosition = @import("../config/config.zig").NotificationPosition;
const challenge_presenter = @import("plugin_challenge_presenter.zig");
const resolver = @import("../host/connection_config_resolver.zig");
const transports = @import("../host/transport_factory.zig");
const hosts = @import("../config/hosts.zig");
const ssh = @import("../proto/ssh/session.zig");
const trust = @import("../proto/ssh/host_key_store.zig");
const operation = @import("../host/operation.zig");
const contract = @import("../host/plugin_ui_contract.zig");
const web_surface = @import("../host/web_surface.zig");
const notes_web_surface = @import("../plugins/notes/web_surface.zig");
const overlay_bounds = @import("overlay_bounds.zig");
const web_config = @import("../plugins/web/config.zig");
const bookmark_store = @import("../plugins/web/bookmark_store.zig");
const Workspace = @import("workspace.zig").Workspace;
const WebMutation = @import("../plugins/web/bookmarks.zig").Mutation;
const NativeApp = @import("zenit_app").App;
const Entry = struct { owner: identity.SessionHandle, cancel: std.atomic.Value(bool) = .init(false), ended: bool = false, released: bool = false, donor: *Retainer, probe_only: bool = false };
var windows: [32]?*Host = @splat(null);
pub const TransferReceipt = struct {
    session: u64,
    generation: u64,
    operation: u64,
    attempt: ?u64,
    source: u64,
    destination: u64,
    old_context_instance: u64,
    new_context_instance: u64,
    old_lease_rejected: bool,
    source_input_closed: bool,
    source_frame_closed: bool,
    old_texture: ?u32,
    new_texture: ?u32,
    new_frame_revision: u64,
};
pub var transfer_receipts: [64]TransferReceipt = undefined;
pub var transfer_receipt_count: usize = 0;

pub const CleanupCounts = struct { reservations: usize = 0, retained: usize = 0, pending_owners: usize = 0 };

pub const NotesPrefUpdate = union(enum) {
    page_width: @import("../config/config.zig").NotesPageWidth,
    heading_numbering: bool,
    toc_mode: @import("../config/config.zig").NotesTocMode,
};

pub const Host = struct {
    cx: *ui.Cx,
    application: *application.ApplicationHost,
    content_host: *contents.Host = undefined,
    notification_host: ?*notify.Host,
    notification_window: ?notify.WindowId,
    notification_presenter: ?*presenter.Presenter = null,
    notification_position_preview: ?NotificationPosition = null,
    challenge_presenter: ?*challenge_presenter.Presenter = null,
    retainer: ?*Retainer = null,
    challenge_host: *challenges.Host = undefined,
    pending_transfers: std.ArrayList(struct { owner: identity.SessionHandle, destination: identity.WindowId }) = .empty,
    native_context: *anyopaque = undefined,
    native_web_surface: bool = false,
    native_fullscreen: *const fn (*anyopaque, bool) anyerror!void = undefined,
    native_fullscreen_state: *const fn (*anyopaque) bool = undefined,
    entries: std.ArrayList(*Entry) = .empty,
    last_error: ?anyerror = null,
    shutdown_prepared: bool = false,
    closed: bool = false,
    probes: ?*@import("../host/probe_host.zig").Host = null,
    notes_pref_context: ?*anyopaque = null,
    on_update_notes_pref: ?*const fn (?*anyopaque, NotesPrefUpdate) void = null,
    on_open_notes_settings: ?*const fn (?*anyopaque) void = null,
    on_notes_backup_export: ?*const fn (?*anyopaque) void = null,
    on_notes_backup_import: ?*const fn (?*anyopaque) void = null,

    pub fn updateNotesPref(self: *Host, update: NotesPrefUpdate) void {
        if (self.closed) return;
        if (self.on_update_notes_pref) |cb| cb(self.notes_pref_context, update);
    }

    pub fn openNotesSettings(self: *Host) void {
        if (self.closed) return;
        if (self.on_open_notes_settings) |cb| cb(self.notes_pref_context);
    }

    pub fn notesBackupExport(self: *Host) void {
        if (self.closed) return;
        if (self.on_notes_backup_export) |cb| cb(self.notes_pref_context);
    }

    pub fn notesBackupImport(self: *Host) void {
        if (self.closed) return;
        if (self.on_notes_backup_import) |cb| cb(self.notes_pref_context);
    }
    /// Call after App.mount, once the primary/application window is ready.
    /// The generic App type is bound only here, never part of HostContext.
    pub fn mount(app: anytype, app_host: *application.ApplicationHost, notification_host: ?*notify.Host, notification_window: ?notify.WindowId) !*Host {
        const cx: *ui.Cx = app.cx;
        for (windows) |window| if (window) |existing| if (existing.cx == cx) return existing;
        var slot: ?usize = null;
        for (windows, 0..) |window, i| if (window == null) {
            slot = i;
            break;
        };
        const index = slot orelse return error.PluginWindowLimit;
        const self = try cx.bindState(Host, .{ .cx = cx, .application = app_host, .notification_host = notification_host, .notification_window = notification_window });
        const Native = @typeInfo(@TypeOf(app)).pointer.child;
        const Adapter = struct {
            fn request(raw: *anyopaque, enabled: bool) !void {
                const native: *Native = @ptrCast(@alignCast(raw));
                try native.setFullscreen(enabled);
            }
            fn state(raw: *anyopaque) bool {
                const native: *Native = @ptrCast(@alignCast(raw));
                return native.chromeState().fullscreen;
            }
        };
        const store = app.sharedImageStore() orelse return error.SharedImageStoreUnavailable;
        self.native_context = app;
        self.native_fullscreen = Adapter.request;
        self.native_fullscreen_state = Adapter.state;
        self.content_host = try contents.Host.init(cx, app_host.window_id, .{ .context = self, .request_fullscreen = requestFullscreen, .fullscreen_state = fullscreenState, .transfer = enqueueTransfer, .destinations = destinations }, frame.backendFor(store));
        self.content_host.setSessionHost(app_host.sessions);
        if (Native == NativeApp) {
            self.native_web_surface = true;
            self.content_host.web_services = .{ .context = self, .create = webContent };
        }
        if (app_host.domain.frame_budget) |budget| self.content_host.setFrameBudget(budget);
        var data_paths = try @import("../config/paths.zig").Paths.forApplication(cx.allocator);
        defer data_paths.deinit();
        const pin_directory = try std.fs.path.join(cx.allocator, &.{ data_paths.directory, "tls-trust" });
        defer cx.allocator.free(pin_directory);
        try app_host.domain.plugin_security.configurePins(pin_directory);
        app_host.workspace.content_services = self.content_host.factory();
        self.retainer = try Retainer.init();
        if (app_host.domain.tasks) |tasks| self.retainer.?.host_keys = try trust.HostKeyStore.load(cx.io, .cwd(), std.heap.c_allocator, tasks.authentication.options.known_hosts_path);
        if (notification_host) |host| {
            if (notification_window) |id| {
                self.notification_presenter = try presenter.Presenter.mount(cx, app_host.workspace.scope, host, id);
            }
        }
        const shared_challenges = try @import("challenge_window_host.zig").Services.mount(cx, app_host.workspace.scope);
        shared_challenges.bindSessionOwner(app_host.workspace);
        self.challenge_host = &shared_challenges.host;
        self.challenge_presenter = shared_challenges.view;
        try app_host.domain.probe_hosts.ensureUnusedCapacity(app_host.domain.allocator, 1);
        const probe_host = try app_host.domain.allocator.create(@import("../host/probe_host.zig").Host);
        probe_host.* = @import("../host/probe_host.zig").Host.init(app_host.domain.allocator, app_host.sessions);
        app_host.domain.probe_hosts.appendAssumeCapacity(probe_host);
        self.probes = probe_host;
        self.probes.?.context_factory = .{ .context = self, .create = probeContext };
        self.probes.?.credential_host = if (app_host.domain.editor_credentials) |*credentials_host| credentials_host else null;
        app_host.window_auxiliary = .{ .context = self, .cancel = cancelProbes, .released = probesReleased };
        const root_scope = cx.root_scope orelse return error.PluginRootScopeUnavailable;
        try root_scope.onCleanup(Host, self, prepareWindowShutdown);
        windows[index] = self;
        try cx.addAfterLayoutHook(self, afterLayout);
        installDomain(app_host.domain);
        return self;
    }
    pub fn installDomain(domain: *application.Domain) void {
        domain.sessions.setContextFactory(.{ .context = domain, .create = contextFor });
    }
    /// Called after the native tick returns, never from before-render/layout.
    /// GPU submission is evidence of presentation intent, not physical scanout.
    pub fn observePresentedFrame(app: anytype) void {
        for (windows) |maybe| if (maybe) |host| {
            if (host.cx != app.cx or host.closed or host.shutdown_prepared) continue;
            const now: u64 = @intCast(@max(0, @import("../platform/realtime.zig").monotonicNs()) / std.time.ns_per_ms);
            for (host.content_host.entries.items) |entry| {
                if (entry.retired) continue;
                entry.frames.presentation.finish(app.cx.frame_count, app.renderer.frame_count, app.renderer.last_frame_presented, now);
            }
        };
    }
    /// Invoke before native windows/Cx teardown on ordinary or exceptional
    /// process exit. Only owners using this domain's contexts are affected.
    pub fn prepareShutdown(domain: *application.Domain) void {
        for (windows) |window| if (window) |self| if (self.application.domain == domain) self.prepareWindowShutdown();
    }
    fn prepareWindowShutdown(self: *Host) void {
        if (self.shutdown_prepared or self.closed) return;
        self.shutdown_prepared = true;
        cancelProbes(self);
        for (self.entries.items) |entry| {
            entry.cancel.store(true, .release);
            for (self.content_host.entries.items) |content_entry| if (content_entry.input.owner.eql(entry.owner)) content_entry.input.close();
            self.challenge_host.ownerClosed(entry.owner);
        }
        for (self.entries.items) |entry| {
            if (entry.probe_only) continue;
            var receipt = self.application.sessions.shutdownOwner(entry.owner) catch unreachable;
            // Awaiting is a live controller, never a resource-retention receipt.
            // Keep the Cx/facades alive while that original factory joins. An
            // unknown native outcome is returned only after local shutdown.
            while (receipt == .awaiting) {
                _ = self.application.sessions.pollControllers() catch |err| failed: {
                    self.last_error = err;
                    std.log.err("plugin controller shutdown polling: {s}", .{@errorName(err)});
                    break :failed false;
                };
                const duration: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
                _ = std.c.nanosleep(&duration, null);
                receipt = self.application.sessions.shutdownOwner(entry.owner) catch unreachable;
            }
            self.application.domain.operation_history.ownerClosed(entry.owner) catch |err| {
                self.last_error = err;
            };
            if (receipt != .released) std.log.warn("plugin owner native cleanup remains {s} after controller shutdown", .{@tagName(receipt)});
            if (self.notification_host) |host| host.ownerEnded(.{ .session = entry.owner });
            self.application.domain.plugin_security.revokeOwner(entry.owner);
        }
    }
    pub fn deinit(self: *Host) void {
        if (self.closed) return;
        self.closed = true;
        if (self.application.window_auxiliary) |tasks| {
            if (tasks.context == @as(*anyopaque, self)) self.application.window_auxiliary = null;
        }
        if (self.probes) |host| {
            // Facade backing storage outlives all Cx/editor cleanup hooks.
            // The application domain retires it after window attachments end.
            host.context_factory = null;
        }
        self.cx.removeAfterLayoutHook(self);
        for (&windows) |*slot| if (slot.* == self) {
            slot.* = null;
        };
        // SessionHost shutdown joins controller/IO workers before Cx teardown.
        for (self.entries.items) |entry| {
            entry.cancel.store(true, .release);
            if (self.notification_host) |host| host.ownerEnded(.{ .session = entry.owner });
        }
        for (self.entries.items) |entry| if (entry.donor != self.retainer.?) {
            std.debug.assert(entry.donor.foreign_owners > 0);
            entry.donor.foreign_owners -= 1;
        };
        self.entries.deinit(self.cx.allocator);
        self.pending_transfers.deinit(self.cx.allocator);
        if (self.retainer) |retainer| retainer.finishOrRetain();
        self.retainer = null;
        sweepOrphans();
    }
    /// Called by the host after current capability/approval validation, never
    /// by a renderer. Changing policy revision revokes existing input leases.
    pub fn authorizeInput(app_host: *application.ApplicationHost, owner: identity.SessionHandle, allowed: bool, policy_revision: u64) !void {
        for (windows) |window| if (window) |self| if (self.application == app_host) {
            if (self.closed or self.shutdown_prepared or self.application.sessions.queryState(owner) == null) return error.StaleHostContext;
            try self.content_host.authorize(owner, allowed, policy_revision);
            return;
        };
        return error.PluginWindowUnavailable;
    }
    pub fn acquireAutomation(app_host: *application.ApplicationHost, owner: identity.SessionHandle, policy_revision: u64, cancel: ?*const std.atomic.Value(bool), stopped: ?*const std.atomic.Value(bool), expires_at_ms: u64) !content.AutomationGrant {
        for (windows) |window| if (window) |self| if (self.application == app_host) {
            if (self.closed or self.shutdown_prepared or self.application.sessions.queryState(owner) == null) return error.StaleHostContext;
            // AI's after-layout pump runs before this host's frame hook. Native
            // activation or a tab switch may therefore precede the cached
            // ContentContext focus. Check the current state in both directions.
            const focus = self.currentInputFocus();
            self.content_host.syncFocus(self.cx.window_active, focus.owner, focus.content_focused);
            return self.content_host.acquireAutomation(owner, policy_revision, cancel, stopped, expires_at_ms);
        };
        return error.PluginWindowUnavailable;
    }
    /// Built-in content receives the same restricted feedback route as plugins.
    pub fn publishFeedback(cx: *ui.Cx, owner: identity.SessionHandle, summary: []const u8) !void {
        for (windows) |window| if (window) |self| if (self.cx == cx) {
            if (self.closed or self.shutdown_prepared or self.application.sessions.queryState(owner) == null) return error.StaleHostContext;
            const host = self.notification_host orelse return error.NotificationHostUnavailable;
            const window_id = self.notification_window orelse return error.NotificationWindowUnavailable;
            try host.publishFeedback(window_id, .{ .session = owner }, summary);
            self.cx.requestRedraw();
            return;
        };
        return error.PluginWindowUnavailable;
    }
    pub fn publishFailure(cx: *ui.Cx, owner: identity.SessionHandle, summary: []const u8) !void {
        for (windows) |window| if (window) |self| if (self.cx == cx) {
            if (self.closed or self.shutdown_prepared or self.application.sessions.queryState(owner) == null) return error.StaleHostContext;
            const host = self.notification_host orelse return error.NotificationHostUnavailable;
            const window_id = self.notification_window orelse return error.NotificationWindowUnavailable;
            try host.publishFeedbackSeverity(window_id, .{ .session = owner }, summary, .failure);
            self.cx.requestRedraw();
            return;
        };
        return error.PluginWindowUnavailable;
    }
    pub fn publishNotice(cx: *ui.Cx, owner: identity.SessionHandle, title: []const u8, object_name: []const u8, severity: notify.notifications.Severity) !void {
        for (windows) |window| if (window) |self| if (self.cx == cx) {
            if (self.closed or self.shutdown_prepared or self.application.sessions.queryState(owner) == null) return error.StaleHostContext;
            const host = self.notification_host orelse return error.NotificationHostUnavailable;
            const window_id = self.notification_window orelse return error.NotificationWindowUnavailable;
            try host.publishAdvisory(window_id, .{ .session = owner }, title, object_name, severity);
            self.cx.requestRedraw();
            return;
        };
        return error.PluginWindowUnavailable;
    }
    fn contextFor(raw: *anyopaque, owner: identity.SessionHandle, key: operation.OperationKey, target: contexts.Target) !contexts.HostContext {
        const domain: *application.Domain = @ptrCast(@alignCast(raw));
        for (windows) |maybe| if (maybe) |window| if (window.application.domain == domain and window.application.window_id == target.window_id) return window.createContext(owner, key, target);
        // Initial built-in Local may start while its native window mounts.
        // It needs no remote capabilities. External interaction occurs only
        // after window registration, when the complete context is available.
        return .{ .owner = owner, .operation = key, .target = target };
    }
    fn cancelProbes(raw: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.probes) |host| for (host.editors.items) |editor| host.cancelParent(editor.id) catch {};
        self.cx.requestRedraw();
    }
    fn probesReleased(raw: *anyopaque) bool {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.probes) |host| for (host.entries.items) |entry| if (!entry.complete) return false;
        return true;
    }
    fn probeContext(raw: *anyopaque, token: @import("../host/probe_contract.zig").ProbeToken, cancel: *const std.atomic.Value(bool)) !@import("../host/probe_contract.zig").ProbeContext {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.closed or self.shutdown_prepared or self.application.windowClosePending()) return error.PluginWindowClosed;
        try self.retireReleasedOwners();
        const spec = for (self.application.sessions.sessions.items) |entry| {
            if (entry.handle.eql(token.handle) and entry.probe_token != null and entry.probe_token.?.eql(token)) break entry.spec.value;
        } else return error.StaleProbeContext;
        if (spec != .plugin) return error.InvalidProbeConfiguration;
        const envelope = spec.plugin;
        const security = &self.application.domain.plugin_security;
        const manifest = self.application.sessions.registry.find(envelope.protocol_id) orelse return error.PluginNotFound;
        if (manifest.connection) |connection| if (connection.credential_references) |enumerate| {
            const refs = try enumerate(self.cx.allocator, envelope.payload);
            defer {
                for (refs) |reference| self.cx.allocator.free(reference);
                self.cx.allocator.free(refs);
            }
            try security.authorizeReferences(token.handle, token.operation, refs);
        };
        var found = false;
        for (self.entries.items) |entry| if (entry.owner.eql(token.handle)) {
            found = true;
            break;
        };
        if (!found) for (self.entries.items) |entry| if (entry.probe_only and entry.released and entry.donor == self.retainer.?) {
            try self.ensureOwnerCapacity();
            // No renderer can retain a probe context. A released provider has
            // retired its workers and transport before this token is reused.
            entry.* = .{ .owner = token.handle, .donor = self.retainer.?, .probe_only = true };
            found = true;
            break;
        };
        if (!found) {
            _ = try self.allocateOwner(token.handle, true);
        }
        const credentials: transports.Credentials = .{ .context = self, .resolve = credential, .resolve_reference = credentialReference };
        var factory: transports.Factory = .{ .allocator = std.heap.c_allocator, .library = &self.retainer.?.library, .credentials = credentials, .operation_key = token.operation, .failed_open_owner = self.retainer.?.facade() };
        if (self.retainer.?.host_keys) |*keys| factory.host_key_store = keys;
        return .{ .owner = token.handle, .operation = token.operation, .connection_configs = resolver.Resolver.init(&self.application.workspace.registry), .transports = factory, .credentials = credentials, .secrets = security.secret_store.facade(token.handle), .trust = .{ .ssh_host_keys = if (self.retainer.?.host_keys) |*keys| keys else null, .tls = security.tls_store.facade(token.handle) }, .challenges = self.challenge_host, .cancel = cancel };
    }
    fn createContext(self: *Host, owner: identity.SessionHandle, key: operation.OperationKey, target: contexts.Target) !contexts.HostContext {
        if (self.closed or self.shutdown_prepared) return error.PluginWindowClosed;
        try self.retireReleasedOwners();
        var current: ?*Entry = null;
        for (self.entries.items) |entry| if (entry.owner.eql(owner)) {
            current = entry;
            break;
        };
        if (current == null) for (self.entries.items) |entry| if (entry.probe_only and entry.released and entry.donor == self.retainer.?) {
            try self.ensureOwnerCapacity();
            entry.* = .{ .owner = owner, .donor = self.retainer.? };
            current = entry;
            break;
        };
        if (current == null) {
            current = try self.allocateOwner(owner, false);
        }
        if (current.?.ended) return error.OwnerClosed;
        const security = &self.application.domain.plugin_security;
        if (self.application.pending_editor_handoff) |handoff| {
            const credentials_host = if (self.application.domain.editor_credentials) |*host| host else return error.CredentialHostUnavailable;
            try credentials_host.authorizeHandoff(handoff, owner, key);
        }
        for (self.application.sessions.sessions.items) |entry| if (entry.handle.eql(owner)) {
            if (entry.spec.value == .plugin) {
                const envelope = entry.spec.value.plugin;
                const manifest = self.application.sessions.registry.find(envelope.protocol_id) orelse return error.PluginNotFound;
                if (manifest.connection) |connection| if (connection.credential_references) |enumerate| {
                    const refs = try enumerate(self.cx.allocator, envelope.payload);
                    defer {
                        for (refs) |reference| self.cx.allocator.free(reference);
                        self.cx.allocator.free(refs);
                    }
                    try security.authorizeReferences(owner, key, refs);
                };
            }
            break;
        };
        const services = try self.content_host.factory().create(self.content_host, owner);
        const credentials: transports.Credentials = .{ .context = self, .resolve = credential, .resolve_reference = credentialReference };
        var factory: transports.Factory = .{ .allocator = std.heap.c_allocator, .library = &self.retainer.?.library, .credentials = credentials, .operation_key = key, .failed_open_owner = self.retainer.?.facade() };
        if (self.retainer.?.host_keys) |*keys| factory.host_key_store = keys;
        var notification_facade: ?notify.Facade = null;
        if (self.notification_host) |host| if (self.notification_window) |window_id| {
            const notification_owner: notify.notifications.NotificationOwner = .{ .window_id = @backingInt(window_id), .content = .{ .session = owner } };
            // Transfer stages a new facade before committing the existing owner binding.
            const state = self.application.sessions.queryState(owner) orelse return error.StaleHostContext;
            if (state.target.window_id == self.application.window_id) try host.bindOwner(notification_owner);
            notification_facade = host.facade(notification_owner);
        };
        return .{ .owner = owner, .operation = key, .target = target, .connection_configs = resolver.Resolver.init(&self.application.workspace.registry), .transports = factory, .credentials = credentials, .secrets = security.secret_store.facade(owner), .resource_actions = security.action_store.facade(owner), .trust = .{ .ssh_host_keys = if (self.retainer.?.host_keys) |*keys| keys else null, .tls = security.tls_store.facade(owner) }, .tasks = .{ .cancel = &current.?.cancel, .operations = &self.application.domain.operation_history }, .notifications = notification_facade, .challenges = self.challenge_host, .preferences = .{ .context = self, .plugin_id = (self.application.sessions.queryState(owner) orelse return error.StaleHostContext).protocol_id, .read_value = preference }, .presentation = .{ .input = services.content_context, .frame_sink = services.frame_sink } };
    }
    fn requestFullscreen(raw: *anyopaque, enabled: bool) !void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.closed or self.shutdown_prepared) return error.PluginWindowClosed;
        try self.native_fullscreen(self.native_context, enabled);
    }
    fn fullscreenState(raw: *anyopaque) bool {
        const self: *Host = @ptrCast(@alignCast(raw));
        return !self.closed and !self.shutdown_prepared and self.native_fullscreen_state(self.native_context);
    }
    fn destinations(raw: *anyopaque, _: identity.SessionHandle, output: []identity.WindowId) usize {
        const self: *Host = @ptrCast(@alignCast(raw));
        var count: usize = 0;
        for (windows) |maybe| if (maybe) |target| {
            if (target == self or target.closed or target.shutdown_prepared or target.application.domain != self.application.domain or target.application.windowClosePending()) continue;
            if (count == output.len) break;
            output[count] = target.application.window_id;
            count += 1;
        };
        return count;
    }
    fn destination(self: *Host, id: identity.WindowId) !*Host {
        for (windows) |maybe| if (maybe) |target| if (target.application.window_id == id and target.application.domain == self.application.domain) {
            if (target == self) return error.SameWindow;
            if (target.closed or target.shutdown_prepared or target.application.windowClosePending() or target.application.workspace.shutting_down) return error.WindowClosing;
            return target;
        };
        return error.PluginWindowUnavailable;
    }
    fn enqueueTransfer(raw: *anyopaque, owner: identity.SessionHandle, id: identity.WindowId) !void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.closed or self.shutdown_prepared or self.application.windowClosePending()) return error.WindowClosing;
        _ = try self.destination(id);
        if (self.application.domain.operation_history.hasPending(owner)) return error.OwnerOperationPending;
        const manifest = self.application.sessions.manifestFor(owner) orelse return error.UnknownSession;
        const renderer = self.application.sessions.registry.renderer(manifest.content_renderer) orelse return error.ContentRendererUnavailable;
        if (!renderer.supports_window_transfer) return error.WindowTransferUnsupported;
        if (self.pending_transfers.items.len >= 128) return error.TransferQueueFull;
        for (self.pending_transfers.items) |pending| if (pending.owner.eql(owner)) return error.WindowTransferPending;
        try self.pending_transfers.append(self.cx.allocator, .{ .owner = owner, .destination = id });
        self.cx.requestRedraw();
    }
    fn drainTransfers(self: *Host) void {
        while (self.pending_transfers.items.len != 0) {
            const request = self.pending_transfers.orderedRemove(0);
            _ = self.transferNowAt(request.owner, request.destination, null) catch |err| {
                self.last_error = err;
                for (self.content_host.entries.items) |entry| if (!entry.retired and entry.input.owner.eql(request.owner)) {
                    entry.input.transfer_state = .{ .failed = err };
                };
            };
        }
    }
    pub fn transferNowAt(self: *Host, owner: identity.SessionHandle, id: identity.WindowId, insert_index: ?usize) !identity.TabId {
        const target = try self.destination(id);
        if (self.application.domain.operation_history.hasPending(owner)) return error.OwnerOperationPending;
        const state = self.application.sessions.queryState(owner) orelse return error.UnknownSession;
        if (state.target.window_id != self.application.window_id or state.lifecycle != .attached) return error.ContentNotAttached;
        for (self.challenge_host.records.items) |record| if (record.view.owner.belongsTo(challenges.Owner.from(owner)) and record.view.state == .pending) return error.OwnerChallengePending;
        const entry = for (self.entries.items) |candidate| {
            if (candidate.owner.eql(owner)) break candidate;
        } else return error.StaleHostContext;
        if (entry.ended or entry.cancel.load(.acquire)) return error.OwnerClosed;
        for (target.entries.items) |candidate| if (candidate.owner.eql(owner)) return error.ContentAlreadyAttached;
        try target.retireReleasedOwners();
        try target.ensureOwnerCapacity();
        try target.entries.ensureUnusedCapacity(target.cx.allocator, 1);
        target.entries.appendAssumeCapacity(entry);
        errdefer {
            _ = target.entries.pop();
            target.content_host.release(owner) catch {};
        }
        const old_input = self.inputFor(owner) orelse return error.ContentContextUnavailable;
        const old_frames = for (self.content_host.entries.items) |item| {
            if (!item.retired and item.input.owner.eql(owner)) break &item.frames;
        } else unreachable;
        const old_texture = old_frames.texture;
        const context = try target.createContext(owner, state.create_operation, .{ .window_id = target.application.window_id, .workspace_id = target.application.workspace_id });
        try context.presentation.input.?.setAuthorization(old_input.authorized, old_input.authorization_revision);
        const new_tab_id = try self.application.transferPluginToAt(target.application, owner, context, insert_index);
        // Commit contains no fallible operations after the provider rebind.
        if (self.retainer.? != entry.donor) entry.donor.foreign_owners -= 1;
        if (target.retainer.? != entry.donor) entry.donor.foreign_owners += 1;
        for (self.entries.items, 0..) |candidate, index| if (candidate == entry) {
            _ = self.entries.orderedRemove(index);
            break;
        };
        for (self.content_host.entries.items) |old| if (!old.retired and old.input.owner.eql(owner)) {
            old.input.transfer_state = .{ .completed = id };
        };
        self.content_host.release(owner) catch unreachable;
        context.presentation.input.?.transfer_state = .{ .completed = id };
        var rejected = false;
        if (old_input.last_transfer_lease) |lease| {
            _ = old_input.route(lease, std.math.maxInt(u64), .release_all, false) catch |err| result: {
                rejected = err == error.StaleInputLease;
                break :result false;
            };
        }
        if (transfer_receipt_count == transfer_receipts.len) {
            std.mem.copyForwards(TransferReceipt, transfer_receipts[0 .. transfer_receipts.len - 1], transfer_receipts[1..]);
            transfer_receipt_count -= 1;
        }
        transfer_receipts[transfer_receipt_count] = .{
            .session = @backingInt(owner.session_id),
            .generation = owner.generation,
            .operation = state.create_operation.operation_id,
            .attempt = state.create_operation.attempt_id,
            .source = @backingInt(self.application.window_id),
            .destination = @backingInt(id),
            .old_context_instance = old_input.context_instance,
            .new_context_instance = context.presentation.input.?.context_instance,
            .old_lease_rejected = rejected,
            .source_input_closed = old_input.closed,
            .source_frame_closed = !old_frames.accepting.load(.acquire) and old_frames.texture == null,
            .old_texture = old_texture,
            .new_texture = context.presentation.frame_sink.?.texture,
            .new_frame_revision = context.presentation.frame_sink.?.revision,
        };
        transfer_receipt_count += 1;
        if (self.notification_host) |host| if (target.notification_window) |window_id| {
            host.revokeActions(.{ .session = owner });
            host.moveOwner(.{ .session = owner }, window_id);
        };
        self.challenge_host.retireOwner(owner);
        target.cx.requestRedraw();
        return new_tab_id;
    }
    pub fn forApplication(app_host: *application.ApplicationHost) ?*Host {
        for (windows) |maybe| if (maybe) |self| if (self.application == app_host and !self.closed) return self;
        return null;
    }
    pub fn forCx(cx: *const ui.Cx) ?*Host {
        for (windows) |maybe| if (maybe) |self| if (self.cx == cx and !self.closed) return self;
        return null;
    }
    pub fn acceptanceCleanupCounts(self: *const Host) CleanupCounts {
        const retainer = self.retainer orelse return .{};
        retainer.lock();
        defer retainer.unlock();
        var counts: CleanupCounts = .{ .reservations = retainer.reserved, .retained = retainer.retained_count };
        for (self.entries.items) |entry| if (entry.ended and !entry.released) {
            counts.pending_owners += 1;
        };
        return counts;
    }
    pub fn limitAcceptanceCleanupCapacity(self: *Host) void {
        const retainer = self.retainer orelse return;
        retainer.lock();
        defer retainer.unlock();
        retainer.acceptance_cleanup_capacity = 1;
    }
    pub fn inputFor(self: *Host, owner: identity.SessionHandle) ?*content.Context {
        for (self.content_host.entries.items) |entry| if (!entry.retired and entry.input.owner.eql(owner)) return &entry.input;
        return null;
    }
    pub fn framesFor(self: *Host, owner: identity.SessionHandle) ?*frame.Sink {
        for (self.content_host.entries.items) |entry| if (!entry.retired and entry.input.owner.eql(owner)) return &entry.frames;
        return null;
    }
    fn preference(raw: *anyopaque, plugin_id: []const u8, key: []const u8) ?[]const u8 {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.closed) return null;
        return self.application.workspace.app_config.pluginPreference(plugin_id, key);
    }
    fn validateCredentialAccess(self: *Host, resource_owner: identity.ResourceOwner, asset_owner: identity.AssetOwner) !hosts.HostConfig {
        if (self.closed) return error.PluginWindowClosed;
        const owner = switch (resource_owner) {
            .session => |owner| owner,
            else => return error.CredentialOwnerDenied,
        };
        var allowed = false;
        for (self.entries.items) |entry| if (entry.owner.eql(owner) and !entry.cancel.load(.acquire)) {
            allowed = true;
            break;
        };
        if (!allowed) return error.CredentialOwnerDenied;
        // get() checks the asset revision. No active Session or password/token
        // from any other owner is queried, and no secret enters a snapshot.
        return try self.application.workspace.registry.get(asset_owner);
    }
    fn credential(raw: *anyopaque, resource_owner: identity.ResourceOwner, asset_owner: identity.AssetOwner, allocator: std.mem.Allocator) !ssh.Auth {
        const self: *Host = @ptrCast(@alignCast(raw));
        const saved = try self.validateCredentialAccess(resource_owner, asset_owner);
        return switch (saved.auth_mode) {
            .agent => .agent,
            .password => if (saved.password) |password|
                .{ .password = try allocator.dupeSentinel(u8, password, 0) }
            else if (saved.password_ref != null)
                .password_prompt
            else
                error.AuthenticationInteractionRequired,
            .private_key => .{ .private_key = .{ .path = try allocator.dupeSentinel(u8, saved.identity_file orelse return error.MissingIdentityFile, 0), .passphrase = if (saved.key_passphrase) |passphrase| try allocator.dupeSentinel(u8, passphrase, 0) else null } },
        };
    }
    fn credentialReference(raw: *anyopaque, resource_owner: identity.ResourceOwner, asset_owner: identity.AssetOwner, allocator: std.mem.Allocator) !?[]const u8 {
        const self: *Host = @ptrCast(@alignCast(raw));
        const saved = try self.validateCredentialAccess(resource_owner, asset_owner);
        return switch (saved.auth_mode) {
            .agent => null,
            .password => if (saved.password == null) if (saved.password_ref) |ref| try allocator.dupe(u8, ref) else null else null,
            .private_key => if (saved.key_passphrase == null) if (saved.key_passphrase_ref) |ref| try allocator.dupe(u8, ref) else null else null,
        };
    }
    fn webContent(raw: *anyopaque, owner: identity.SessionHandle) !contract.ContentServices {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (self.closed or self.shutdown_prepared or !self.native_web_surface) return .{};
        const value = self.application.sessions.connectionEnvelope(owner) orelse return .{};
        if (!std.mem.eql(u8, value.protocol_id, web_config.protocol_id)) return .{};
        return .{
            .web_surface = .{ .context = self, .owner = owner, .sync_slot = syncWebSurface },
            .web_bookmarks = if (@backingInt(value.id) == 0) null else .{ .context = self, .owner = owner, .read = readWebBookmarks, .write = writeWebBookmarks },
        };
    }

    fn syncWebSurface(raw: *anyopaque, owner: identity.SessionHandle, surface: *web_surface.Surface, binding: *?web_surface.Mount, slot: *ui.Node, visible: bool) !void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (!surface.owner.eql(owner)) return error.StaleWebSurfaceMount;
        const workspace = self.application.workspace;
        const tab = if (workspace.active_tab) |index| if (index < workspace.tabs.items.len) workspace.tabs.items[index] else null else null;
        const admitted = if (tab) |active| !active.closing and active.content_owner.eql(.{ .session = owner }) and slot.isDescendantOf(active.root) else false;
        if (!admitted or self.closed or self.shutdown_prepared or !self.application.sessions.allowsContent(owner)) {
            if (binding.*) |token| try surface.unbind(token);
            binding.* = null;
            return;
        }
        const app: *NativeApp = @ptrCast(@alignCast(self.native_context));
        const rect = slot.globalRect();
        // The window-wide preferences backdrop blocks both painting and input.
        // Read its display state even before the retained panel is laid out.
        const settings_visible = if (workspace.settings_backdrop) |backdrop| backdrop.isDisplayedInTree() else false;
        const show = visible and !settings_visible and slot.isDisplayedInTree() and rect.w > 0 and rect.h > 0;
        if (!show and binding.* == null) return;
        if (binding.* == null) binding.* = try surface.bind(owner, app.windowId());
        const notes_floating_open = (if (workspace.notes_float_surface) |n| n.isDisplayedInTree() else false) or
            (if (workspace.notes_float_sidebar) |n| n.isDisplayedInTree() else false);
        var covers: [self.cx.overlay_stack.layers.len * 2 + 16]web_surface.Occlusion = undefined;
        const cover_count = if (show) collectWebOcclusions(self.cx, workspace.notes_float_surface, workspace.notes_float_sidebar, null, null, workspace.mascot_occlusion, self.notification_presenter, rect, &covers) else 0;
        // Entering native focus clears Zenit focus. A subsequent explicit
        // focus change to Zenit or opening the floating notes drawer yields
        // Zenit's single embedded input view slot and AppKit first responder.
        if (self.cx.focus_manager.getFocused() != null or notes_floating_open) try surface.releaseFocus(binding.*.?);
        try surface.setInputYielded(binding.*.?, notes_floating_open);
        try surface.sync(binding.*.?, app, .{
            .slot = rect,
            .clip = workspace.terminal_area.globalRect(),
            .occlusions = covers[0..cover_count],
            .visible = show,
            .host_key = webHostKey,
            .input = .{ .focus_entered = webFocusEntered, .left_press = webLeftPress, .context = self },
        });
    }

    pub const NotesWebSync = struct {
        owner: identity.SessionHandle,
        surface: *notes_web_surface.Surface,
        slot: *ui.Node,
        floating_root: ?*ui.Node = null,
        extra_occlusions: []const ?*const ui.Node = &.{},
        motion: notes_web_surface.Motion = .{},
        visible: bool,
        input_enabled: ?bool = null,
        z_rank: u8 = 0,
        focus_entered: ?notes_web_surface.InputCallback = null,
        focus_exited: ?notes_web_surface.InputCallback = null,
        left_press: ?notes_web_surface.InputCallback = null,
        input_context: ?*anyopaque = null,
    };

    pub fn syncNotesWebSurface(self: *Host, req: NotesWebSync) bool {
        if (self.closed or self.shutdown_prepared or !self.native_web_surface or !self.application.sessions.allowsContent(req.owner)) {
            req.surface.detach();
            return false;
        }
        const workspace = self.application.workspace;
        const floating_open = if (workspace.notes_float_surface) |n| n.isDisplayedInTree() else false;
        const admitted = if (req.floating_root) |froot|
            floating_open and froot.isDisplayedInTree() and req.slot.isDescendantOf(froot)
        else blk: {
            const tab = if (workspace.active_tab) |index| if (index < workspace.tabs.items.len) workspace.tabs.items[index] else null else null;
            break :blk if (tab) |active| !active.closing and active.content_owner.eql(.{ .session = req.owner }) and req.slot.isDescendantOf(active.root) else false;
        };
        if (!admitted) {
            req.surface.hide();
            return false;
        }
        const app: *NativeApp = @ptrCast(@alignCast(self.native_context));
        const rect = req.slot.globalRect();
        const settings_backdrop = workspace.settings_backdrop;
        const settings_card = workspace.settings_card;
        const settings_visible = if (settings_backdrop) |backdrop| backdrop.isDisplayedInTree() else false;
        const settings_card_ready = if (!settings_visible) true else if (settings_card) |card| blk: {
            if (!card.isDisplayedInTree()) break :blk false;
            const cr = card.globalRect();
            break :blk cr.w > 0 and cr.h > 0;
        } else false;
        const show = req.visible and settings_card_ready and req.slot.isDisplayedInTree() and rect.w > 0 and rect.h > 0;
        const clip_rect = if (req.floating_root) |froot| froot.globalRect() else workspace.terminal_area.globalRect();
        var motion = req.motion;
        if (req.floating_root) |froot| {
            const fr = froot.globalRect();
            motion.anchor_center_x = fr.x + fr.w * 0.5;
            motion.anchor_center_y = fr.y + fr.h * 0.5;
            if (motion.corner_radius <= 0) motion.corner_radius = occlusionRadius(froot);
        } else if (motion.corner_radius <= 0) {
            const radius = occlusionRadius(workspace.terminal_area);
            motion.corner_radius = if (radius > 0) radius else @import("shell_styles.zig").layoutMetrics().card_radius;
        }
        var covers: [self.cx.overlay_stack.layers.len * 2 + 28]web_surface.Occlusion = undefined;
        const cover_count = if (show) collectNotesWebOcclusions(
            self.cx,
            req.floating_root,
            workspace.notes_float_surface,
            workspace.notes_float_sidebar,
            settings_backdrop,
            settings_card,
            workspace.mascot_occlusion,
            self.notification_presenter,
            req.extra_occlusions,
            rect,
            &covers,
        ) else 0;
        if (settings_visible) {
            req.surface.releaseFocus();
        } else if (self.cx.focus_manager.getFocused()) |focused| {
            if (focused == req.slot and show) {
                self.cx.clearFocus();
            } else {
                req.surface.releaseFocus();
            }
        }
        const default_input = show and !settings_visible and (req.floating_root != null or !floating_open);
        const input_enabled = if (req.input_enabled) |explicit| (show and !settings_visible and explicit) else default_input;
        const scrim = if (settings_visible) settings_backdrop.?.getBackground() else ui.Color.TRANSPARENT;
        const z_rank: u8 = if (req.z_rank != 0) req.z_rank else if (req.floating_root != null) 1 else 0;
        return req.surface.sync(.{
            .zenit_window_ptr = app.win.window_ptr,
            .slot = rect,
            .clip = clip_rect,
            .occlusions = covers[0..cover_count],
            .motion = motion,
            .scrim = scrim,
            .visible = show,
            .input_enabled = input_enabled,
            .z_rank = z_rank,
            .host_key = notesHostKey,
            .host_key_context = self,
            .focus_entered = req.focus_entered,
            .focus_exited = req.focus_exited,
            .left_press = req.left_press,
            .input_context = req.input_context,
        });
    }

    fn webLeftPress(context: ?*anyopaque) callconv(.c) void {
        const self: *Host = @ptrCast(@alignCast(context orelse return));
        if (self.closed or self.shutdown_prepared) return;
        if (self.application.workspace.dismiss_notes_float) |dismiss| dismiss.invoke();
    }

    fn webFocusEntered(context: ?*anyopaque) callconv(.c) void {
        const self: *Host = @ptrCast(@alignCast(context orelse return));
        if (self.closed or self.shutdown_prepared) return;
        self.cx.clearFocus();
        self.cx.requestRedraw();
    }

    fn webHostKey(context: ?*anyopaque, key: u16, modifiers: u32) callconv(.c) c_int {
        const self: *Host = @ptrCast(@alignCast(context orelse return 0));
        if (self.closed or self.shutdown_prepared) return 0;
        const workspace = self.application.workspace;
        const code = ui.events.KeyCode.fromRawKeycode(key);
        // AppKit can still be focused in WebKit when the notes key is released.
        if (workspace.notes_float_key == code) return 1;
        const mods = ui.events.Modifiers{
            .shift = modifiers & (1 << 17) != 0,
            .ctrl = modifiers & (1 << 18) != 0,
            .alt = modifiers & (1 << 19) != 0,
            .super = modifiers & (1 << 20) != 0,
        };
        return @intFromBool(@import("../config/web_host_keys.zig").isHostKey(
            workspace.app_config.keys,
            code,
            mods,
        ));
    }

    fn notesHostKey(context: ?*anyopaque, key: u16, modifiers: u32) callconv(.c) c_int {
        const self: *Host = @ptrCast(@alignCast(context orelse return 0));
        if (self.closed or self.shutdown_prepared) return 0;
        const workspace = self.application.workspace;
        const code = ui.events.KeyCode.fromRawKeycode(key);
        if (workspace.notes_float_key == code) return 1;
        const mods = ui.events.Modifiers{
            .shift = modifiers & (1 << 17) != 0,
            .ctrl = modifiers & (1 << 18) != 0,
            .alt = modifiers & (1 << 19) != 0,
            .super = modifiers & (1 << 20) != 0,
        };
        const map = workspace.app_config.keys;
        const configured = map.match(code, mods);
        if (configured == .notes_float or configured == .notes_directory) return 1;
        if (mods.super and !mods.ctrl and !mods.alt) {
            switch (code) {
                .a, .b, .c, .e, .f, .i, .k, .s, .v, .x, .y, .z => return 0,
                .left, .right, .up, .down, .home, .end, .page_up, .page_down, .delete, .forward_delete => return 0,
                else => if (mods.shift) switch (code) {
                    .@"7", .@"8", .@"9", .c, .d, .e, .h, .k, .m, .s, .x => return 0,
                    else => {},
                },
            }
        }
        if (mods.super and mods.alt and !mods.ctrl and !mods.shift) {
            switch (code) {
                .@"0", .@"1", .@"2", .@"3", .@"4", .@"5", .@"6", .c, .m => return 0,
                else => {},
            }
        }
        return @intFromBool(@import("../config/web_host_keys.zig").isHostKey(map, code, mods));
    }

    fn webBookmarkAsset(self: *Host, owner: identity.SessionHandle) !identity.ConnectionId {
        if (self.closed or self.shutdown_prepared or !self.application.sessions.allowsContent(owner)) return error.StaleWebBookmarkOwner;
        const source = self.application.sessions.connectionEnvelope(owner) orelse return error.StaleWebBookmarkOwner;
        if (@backingInt(source.id) == 0 or !std.mem.eql(u8, source.protocol_id, web_config.protocol_id)) return error.StaleWebBookmarkOwner;
        return source.id;
    }

    fn webBookmarkWorkspace(self: *Host) *Workspace {
        var newest = self.application.workspace;
        for (windows) |maybe| if (maybe) |window| {
            if (window.closed or window.shutdown_prepared or window.application.domain != self.application.domain) continue;
            const candidate = window.application.workspace;
            if (candidate.registry.revision > newest.registry.revision and std.mem.eql(u8, candidate.hosts_path, newest.hosts_path)) newest = candidate;
        };
        return newest;
    }

    fn readWebBookmarks(raw: *anyopaque, owner: identity.SessionHandle, arena: std.mem.Allocator) !@import("../config/connection_envelope.zig").Envelope {
        const self: *Host = @ptrCast(@alignCast(raw));
        const asset = try self.webBookmarkAsset(owner);
        const workspace = self.webBookmarkWorkspace();
        const index = workspace.registry.indexOf(asset) orelse return error.ConnectionNotFound;
        const host = workspace.registry.hosts[index];
        if (!std.mem.eql(u8, host.protocolId(), web_config.protocol_id)) return error.UnsupportedProtocol;
        return @import("../config/connection_envelope.zig").fromLegacy(arena, host);
    }

    fn writeWebBookmarks(raw: *anyopaque, owner: identity.SessionHandle, mutation: WebMutation) !void {
        const self: *Host = @ptrCast(@alignCast(raw));
        const asset = try self.webBookmarkAsset(owner);
        const workspace = self.webBookmarkWorkspace();
        const baseline = workspace.registry.source_hash;
        const result = try bookmark_store.apply(workspace.allocator, workspace.io, .cwd(), workspace.hosts_path, &workspace.registry, .{ .provider = workspace.credential_provider }, asset, mutation);
        if (!result.changed) return;
        for (windows) |maybe| if (maybe) |window| {
            if (window.closed or window.shutdown_prepared or window.application.domain != self.application.domain) continue;
            const other = window.application.workspace;
            if (!std.mem.eql(u8, other.hosts_path, workspace.hosts_path)) continue;
            if (other != workspace) other.adoptBookmarkRegistry(baseline, &workspace.registry);
            other.cx.requestRedraw();
        };
    }

    fn ensureOwnerCapacity(self: *Host) !void {
        var active: usize = 0;
        for (self.entries.items) |entry| if (!entry.released) {
            active += 1;
        };
        if (active >= 128) return error.PluginOwnerLimit;
    }

    fn allocateOwner(self: *Host, owner: identity.SessionHandle, probe_only: bool) !*Entry {
        try self.ensureOwnerCapacity();
        const retainer = self.retainer.?;
        try self.entries.ensureUnusedCapacity(self.cx.allocator, 1);
        try retainer.tokens.ensureUnusedCapacity(std.heap.c_allocator, 1);
        const entry = try std.heap.c_allocator.create(Entry);
        entry.* = .{ .owner = owner, .donor = retainer, .probe_only = probe_only };
        self.entries.appendAssumeCapacity(entry);
        retainer.tokens.appendAssumeCapacity(entry);
        return entry;
    }

    /// Run before admitting a successor as well as from the frame hook. A retry
    /// can retire its predecessor before another frame has had time to run.
    fn retireReleasedOwners(self: *Host) !void {
        for (self.entries.items) |entry| {
            const snapshot = self.application.sessions.queryState(entry.owner);
            const ended = if (snapshot) |state| switch (state.lifecycle) {
                .closing, .closed, .failed, .ended, .cleanup_unknown => true,
                else => false,
            } else true;
            if (ended and !entry.ended) {
                entry.cancel.store(true, .release);
                entry.ended = true;
                self.challenge_host.retireOwner(entry.owner);
                self.application.domain.plugin_security.revokeOwner(entry.owner);
                try self.application.domain.operation_history.ownerClosed(entry.owner);
                if (self.notification_host) |host| host.ownerEnded(.{ .session = entry.owner });
                for (self.content_host.entries.items) |content_entry| if (content_entry.input.owner.eql(entry.owner)) content_entry.input.close();
            }
            const released = if (snapshot) |state| state.lifecycle == .closed or (state.lifecycle == .failed and state.create_cleanup == .released) else true;
            if (released and !entry.released) {
                try self.content_host.release(entry.owner);
                entry.released = true;
            }
        }
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Host = @ptrCast(@alignCast(raw));
        const ns = @import("../platform/realtime.zig").monotonicNs();
        self.tick(@intCast(@max(0, ns) / std.time.ns_per_ms)) catch |err| {
            self.last_error = err;
        };
        return .done;
    }
    fn currentInputFocus(self: *Host) struct { owner: ?identity.SessionHandle, content_focused: bool } {
        const workspace = self.application.workspace;
        var active: ?identity.SessionHandle = null;
        var content_focused = false;
        if (workspace.active_tab) |index| if (index < workspace.tabs.items.len) {
            const tab = workspace.tabs.items[index];
            if (tab.content_owner == .session and !tab.closing) active = tab.content_owner.session;
            if (self.cx.focus_manager.getFocused()) |focused| {
                content_focused = (focused == tab.root or focused.isDescendantOf(tab.root)) and !overlay_bounds.blocks(self.cx, focused);
            }
        };
        return .{ .owner = active, .content_focused = content_focused };
    }
    pub fn tick(self: *Host, now_ms: u64) !void {
        if (self.closed or self.shutdown_prepared) return;
        if (self.probes) |host| {
            if (try host.poll()) self.cx.requestRedraw();
            for (host.entries.items) |entry| if (!entry.complete) {
                self.cx.scheduleRedrawAfterNs(10 * std.time.ns_per_ms);
                break;
            };
        }
        self.drainTransfers();
        if (self.notification_host) |host| if (self.notification_window) |window_id| {
            host.setWindowFocus(window_id, self.cx.window_active);
        };
        if (self.retainer) |retainer| retainer.sweep();
        sweepOrphans();
        const focus = self.currentInputFocus();
        const active = focus.owner;
        try self.content_host.tick(self.cx.window_active, active, focus.content_focused);
        if (self.cx.consume(@import("challenge_window_host.zig").Services)) |shared| shared.active_owner = active;
        try self.retireReleasedOwners();
        if (self.notification_presenter) |view| {
            var avoid: [32]ui.ComputedRect = undefined;
            var count: usize = 0;
            const app_root = self.cx.root orelse return;
            // Timer/owner processing still runs below. Geometry is needed only
            // when this window can actually present an admitted banner.
            if (self.cx.window_active and view.host.coordinator.presentation_count != 0 and view.host.coordinator.open_centers == 0) {
                for (self.cx.overlay_stack.layers) |maybe| if (maybe) |layer| {
                    if (count == avoid.len) break;
                    if (layer.state == .exiting or layer.suspended) continue;
                    if (layer.content_node) |node| {
                        avoid[count] = node.globalRect();
                        count += 1;
                    }
                };
                collectNotificationObstacles(self.cx, app_root, &avoid, &count);
            }
            try view.update(now_ms, self.cx.window_active, if (active) |owner| .{ .session = owner } else null, .{
                .content = app_root.globalRect(),
                .position = self.notification_position_preview orelse self.application.workspace.app_config.notify.position,
                .avoid = avoid[0..count],
            });
        }
    }
};

fn appendNotificationOcclusions(view: ?*const presenter.Presenter, slot: ui.ComputedRect, covers: []web_surface.Occlusion, count: *usize) void {
    const p = view orelse return;
    if (!p.root.isDisplayedInTree()) return;
    for (&p.slots) |*s| {
        if (s.fact_id == null or s.obscured or !s.root.isDisplayedInTree()) continue;
        appendWebOcclusion(s.root, slot, covers, count);
    }
}

fn appendPortalTopOcclusions(cx: *const ui.Cx, slot: ui.ComputedRect, covers: []web_surface.Occlusion, count: *usize) void {
    const portal = cx.popover_portal_root orelse return;
    for (portal.children.items) |child| {
        if (!child.isDisplayedInTree()) continue;
        const id = child.meta.ownership.meta.test_id orelse continue;
        if (std.mem.eql(u8, id, "notes.export.bubble") or
            std.mem.eql(u8, id, "app.quit.bubble") or
            std.mem.eql(u8, id, "notifications.local"))
        {
            appendWebOcclusion(child, slot, covers, count);
        }
    }
}

fn collectWebOcclusions(
    cx: *const ui.Cx,
    notes: ?*ui.Node,
    notes_sidebar: ?*ui.Node,
    settings_backdrop: ?*const ui.Node,
    settings_card: ?*const ui.Node,
    mascot: ?@import("workspace.zig").MascotOcclusion,
    notifications_view: ?*const presenter.Presenter,
    slot: ui.ComputedRect,
    covers: []web_surface.Occlusion,
) usize {
    var count: usize = 0;
    var covered_notes = false;
    var covered_sidebar = false;
    var covered_settings_card = false;
    for (&cx.overlay_stack.layers) |*maybe| if (maybe.*) |*layer| {
        if (layer.suspended) continue;
        if (layer.state == .entering and layer.enter_ctrl.delay_remaining_ms > 0) continue;
        const coverage_node = layer.retained_coverage orelse layer.content_node;
        if (settings_backdrop != null and (coverage_node == settings_backdrop or layer.content_node == settings_backdrop)) {
            if (settings_card) |card| if (card.isDisplayedInTree()) {
                appendWebOcclusion(card, slot, covers, &count);
                covered_settings_card = true;
            };
            continue;
        }
        if (layer.barrier_node) |barrier| if (layer.config.barrier != .none and (!layer.config.scoped_dialog or layer.config.scoped_mask)) {
            appendWebOcclusion(barrier, slot, covers, &count);
        };
        if (coverage_node) |node| {
            appendWebOcclusion(node, slot, covers, &count);
            covered_notes = covered_notes or node == notes;
            covered_sidebar = covered_sidebar or node == notes_sidebar;
        }
    };
    if (!covered_settings_card) if (settings_backdrop) |backdrop| if (backdrop.isDisplayedInTree()) {
        if (settings_card) |card| if (card.isDisplayedInTree()) {
            appendWebOcclusion(card, slot, covers, &count);
        };
    };
    if (!covered_notes) if (notes) |node| appendWebOcclusion(node, slot, covers, &count);
    if (!covered_sidebar) if (notes_sidebar) |node| appendWebOcclusion(node, slot, covers, &count);
    if (mascot) |provider| {
        var mascot_covers: [4]web_surface.Occlusion = undefined;
        const n = provider.collect(provider.context, &mascot_covers);
        for (mascot_covers[0..n]) |item| {
            const rect = ui.ComputedRect{ .x = item.x, .y = item.y, .w = item.w, .h = item.h };
            if (overlay_bounds.intersects(slot, rect) and count < covers.len) {
                covers[count] = item;
                count += 1;
            }
        }
    }
    appendNotificationOcclusions(notifications_view, slot, covers, &count);
    appendPortalTopOcclusions(cx, slot, covers, &count);
    return count;
}

fn layerVisualZ(layer: anytype) i16 {
    const node = layer.barrier_node orelse layer.content_node orelse return layer.handle.z_index;
    return node.style.z_index();
}

fn collectNotesWebOcclusions(
    cx: *const ui.Cx,
    floating_root: ?*ui.Node,
    notes_float_surface: ?*ui.Node,
    notes_float_sidebar: ?*ui.Node,
    settings_backdrop: ?*const ui.Node,
    settings_card: ?*const ui.Node,
    mascot: ?@import("workspace.zig").MascotOcclusion,
    notifications_view: ?*const presenter.Presenter,
    extra: []const ?*const ui.Node,
    slot: ui.ComputedRect,
    covers: []web_surface.Occlusion,
) usize {
    var count: usize = 0;
    if (floating_root) |froot| {
        var float_z: ?i16 = null;
        var float_order: u64 = 0;
        var covered_settings_card = false;
        for (&cx.overlay_stack.layers) |*maybe| if (maybe.*) |*layer| {
            if (layer.suspended) continue;
            const node = layer.retained_coverage orelse layer.content_node;
            if (node == froot or layer.content_node == froot) {
                float_z = layerVisualZ(layer);
                float_order = layer.activation_order;
                break;
            }
        };
        for (&cx.overlay_stack.layers) |*maybe| if (maybe.*) |*layer| {
            if (layer.suspended) continue;
            if (layer.state == .entering and layer.enter_ctrl.delay_remaining_ms > 0) continue;
            const node = layer.retained_coverage orelse layer.content_node;
            if (node == froot or layer.content_node == froot) continue;
            if (float_z) |fz| {
                const lz = layerVisualZ(layer);
                if (lz < fz or (lz == fz and layer.activation_order <= float_order)) continue;
            } else {
                if (node == notes_float_surface or node == notes_float_sidebar) continue;
            }
            if (settings_backdrop != null and (node == settings_backdrop or layer.content_node == settings_backdrop)) {
                if (settings_card) |card| if (card.isDisplayedInTree()) {
                    appendWebOcclusion(card, slot, covers, &count);
                    covered_settings_card = true;
                };
                continue;
            }
            if (layer.barrier_node) |barrier| if (layer.config.barrier != .none and (!layer.config.scoped_dialog or layer.config.scoped_mask)) {
                appendWebOcclusion(barrier, slot, covers, &count);
            };
            if (node) |n| appendWebOcclusion(n, slot, covers, &count);
        };
        if (!covered_settings_card) if (settings_backdrop) |backdrop| if (backdrop.isDisplayedInTree()) {
            if (settings_card) |card| if (card.isDisplayedInTree()) {
                appendWebOcclusion(card, slot, covers, &count);
            };
        };
    } else {
        count = collectWebOcclusions(cx, notes_float_surface, notes_float_sidebar, settings_backdrop, settings_card, null, notifications_view, slot, covers);
    }
    for (extra) |maybe_node| {
        if (maybe_node) |node| {
            if (!node.isDisplayedInTree()) continue;
            appendWebOcclusion(node, slot, covers, &count);
        }
    }
    if (mascot) |provider| {
        var mascot_covers: [4]web_surface.Occlusion = undefined;
        const n = provider.collect(provider.context, &mascot_covers);
        for (mascot_covers[0..n]) |item| {
            const rect = ui.ComputedRect{ .x = item.x, .y = item.y, .w = item.w, .h = item.h };
            if (overlay_bounds.intersects(slot, rect) and count < covers.len) {
                covers[count] = item;
                count += 1;
            }
        }
    }
    if (floating_root != null) {
        appendNotificationOcclusions(notifications_view, slot, covers, &count);
        appendPortalTopOcclusions(cx, slot, covers, &count);
    }
    return count;
}

fn occlusionRadius(node: *const ui.Node) f32 {
    if (node.style.border.radius > 0.5) return node.style.border.radius;
    // Popover shells often wrap a rounded content plate inside a transparent container.
    if (node.getBackground().a == 0) {
        for (node.children.items) |child| {
            if (child.style.display != .none and child.style.border.radius > 0.5) return child.style.border.radius;
        }
    }
    return 0;
}

fn appendWebOcclusion(node: *const ui.Node, slot: ui.ComputedRect, covers: []web_surface.Occlusion, count: *usize) void {
    if (node.getOpacity() <= 0.01) return;
    const rect = overlay_bounds.visibleRect(node) orelse return;
    if (!overlay_bounds.intersects(slot, rect) or count.* >= covers.len) return;
    covers[count.*] = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h, .radius = occlusionRadius(node) };
    count.* += 1;
}
// Explicit host-owned floating surfaces only; ordinary workspace panels and
// notification descendants must never become their own avoidance obstacles.
fn collectNotificationObstacles(cx: *ui.Cx, node: *ui.Node, avoid: []ui.ComputedRect, count: *usize) void {
    if (node.style.display == .none or node.isPaintSkipped() or count.* == avoid.len or cx.overlay_stack.isNodeInSuspendedLayer(node)) return;
    if (node.style.overflow_hidden) {
        const bounds = node.globalRect();
        if (bounds.w <= 0.1 or bounds.h <= 0.1) return;
    }
    if (node.meta.ownership.meta.test_id) |id| {
        // Heavy workspace content subtrees never host top-level floating menus;
        // skipping them avoids traversing thousands of terminal/AI leaf nodes.
        if (std.mem.eql(u8, id, "terminal.input") or
            std.mem.eql(u8, id, "terminal.surface") or
            std.mem.eql(u8, id, "tabs.strip") or
            std.mem.eql(u8, id, "ai.response"))
        {
            return;
        }
        // The assistant is workspace content beneath global notifications.
        // Its expanded/maximized bounds must not suppress an admitted banner.
        const floating = [_][]const u8{ "settings.panel", "settings.confirmation", "connection.progress", "wizard.dialog", "transfer.manager", "transfer.session", "transfer.confirmation", "transfer.conflict", "connection.details", "status.connection", "status.detail", "status.theme", "session.menu", "files.context.menu", "files.history.menu", "asset.action", "asset.group.dialog", "tabs.rename" };
        for (floating) |known| if (std.mem.eql(u8, id, known)) {
            const rect = node.globalRect();
            if (rect.w > 0 and rect.h > 0) {
                avoid[count.*] = rect;
                count.* += 1;
            }
            return;
        };
    }
    for (node.children.items) |child| collectNotificationObstacles(cx, child, avoid, count);
}
pub const WindowHost = Host;

// Independent process allocations preserve an incomplete native cleanup graph
// even when the originating Cx is destroyed. No UI pointer is retained here.
var orphans: [32]?*Retainer = @splat(null);
const Retainer = struct {
    library: ssh.Library,
    host_keys: ?trust.HostKeyStore = null,
    held: std.atomic.Value(bool) = .init(false),
    reserved: usize = 0,
    acceptance_cleanup_capacity: ?usize = null,
    retained_count: usize = 0,
    retained: [128]?*transports.OwnedTransport = @splat(null),
    // Old facades borrow Entry.cancel. Keep their small cancelled tombstones
    // stable until the retainer dies; released tokens consume no active quota.
    tokens: std.ArrayList(*Entry) = .empty,
    foreign_owners: usize = 0,
    fn init() !*Retainer {
        sweepOrphans();
        var room = false;
        for (orphans) |slot| if (slot == null) {
            room = true;
            break;
        };
        if (!room) return error.PluginCleanupRetainerLimit;
        const self = try std.heap.c_allocator.create(Retainer);
        errdefer std.heap.c_allocator.destroy(self);
        self.* = .{ .library = try ssh.Library.init() };
        return self;
    }
    fn lock(self: *Retainer) void {
        while (self.held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    fn unlock(self: *Retainer) void {
        self.held.store(false, .release);
    }
    fn facade(self: *Retainer) transports.FailedOpenOwner {
        return .{ .context = self, .reserve = reserve, .release = release, .adopt = adopt };
    }
    fn reserve(raw: *anyopaque) !void {
        const self: *Retainer = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        const capacity = self.acceptance_cleanup_capacity orelse self.retained.len;
        if (self.reserved + self.retained_count >= capacity) return error.PluginCleanupQueueFull;
        self.reserved += 1;
    }
    fn release(raw: *anyopaque) void {
        const self: *Retainer = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        std.debug.assert(self.reserved > 0);
        self.reserved -= 1;
    }
    fn adopt(raw: *anyopaque, transport: *transports.OwnedTransport) void {
        const self: *Retainer = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        std.debug.assert(self.reserved > 0);
        self.reserved -= 1;
        for (&self.retained) |*slot| if (slot.* == null) {
            slot.* = transport;
            self.retained_count += 1;
            return;
        };
        unreachable; // prepareOwned reserved this slot before acquiring anything.
    }
    fn sweep(self: *Retainer) void {
        self.lock();
        defer self.unlock();
        for (&self.retained) |*slot| if (slot.*) |transport| {
            if (transport.close() != .released) continue;
            transport.deinit() catch continue;
            slot.* = null;
            self.retained_count -= 1;
        };
    }
    fn empty(self: *Retainer) bool {
        self.lock();
        defer self.unlock();
        return self.foreign_owners == 0 and self.reserved == 0 and self.retained_count == 0;
    }
    fn destroy(self: *Retainer) void {
        for (self.tokens.items) |entry| std.heap.c_allocator.destroy(entry);
        self.tokens.deinit(std.heap.c_allocator);
        if (self.host_keys) |*keys| keys.deinit();
        self.library.deinit();
        std.heap.c_allocator.destroy(self);
    }
    fn finishOrRetain(self: *Retainer) void {
        self.sweep();
        if (self.empty()) {
            self.destroy();
            return;
        }
        for (&orphans) |*slot| if (slot.* == null) {
            slot.* = self;
            if (self.foreign_owners == 0) std.log.warn("plugin native cleanup remains unknown; preserving its independent library and ownership graph", .{});
            return;
        };
        // A full orphan table is checked before a new window host is created.
        // Retain this allocation even in an invariant failure; never free a
        // library underneath an incomplete native cleanup graph.
        std.log.err("plugin cleanup retention table exhausted; native owner retained until process exit", .{});
    }
};
fn sweepOrphans() void {
    for (&orphans) |*slot| if (slot.*) |retainer| {
        retainer.sweep();
        if (retainer.empty()) {
            slot.* = null;
            retainer.destroy();
        }
    };
}

const TransferTestStore = struct {
    next: u32 = 0,
    releases: usize = 0,
    pub fn createStreamTexture(self: *@This(), _: u32, _: u32) !u32 {
        self.next += 1;
        return self.next;
    }
    pub fn updateStreamTexture(_: *@This(), _: u32, _: []const u8) !void {}
    pub fn unloadTexture(self: *@This(), _: u32) void {
        self.releases += 1;
    }
};
const TransferTestNative = struct {
    cx: *ui.Cx,
    store: *TransferTestStore,
    pub fn setFullscreen(_: *@This(), _: bool) !void {}
    pub fn chromeState(_: *@This()) struct { fullscreen: bool } {
        return .{ .fullscreen = false };
    }
    pub fn sharedImageStore(self: *@This()) ?*TransferTestStore {
        return self.store;
    }
};
const TransferTestWindow = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    workspace: *@import("workspace.zig").Workspace,
    app: *application.ApplicationHost,
    host: *Host,
    native: TransferTestNative,
    config: @import("../config/config.zig").Config = .{},
    tmp: @TypeOf(std.testing.tmpDir(.{})),
    path: [:0]const u8,
    alive: bool = true,
    fn init(self: *@This(), domain: *application.Domain, store: *TransferTestStore) !void {
        const a = std.testing.allocator;
        self.* = .{ .cx = try ui.Cx.init(a, std.testing.io), .scope = undefined, .workspace = undefined, .app = undefined, .host = undefined, .native = undefined, .tmp = std.testing.tmpDir(.{}), .path = undefined };
        self.cx.setViewport(1000, 700);
        self.cx.root = try ui.box(self.cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
        self.scope = try ui.Scope.init(a, null, self.cx.owner);
        var nodes: [4]*ui.Node = undefined;
        for (&nodes) |*node| {
            node.* = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 100 } }, .{});
            try self.cx.root.?.appendChild(a, node.*);
        }
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "hosts.toml", .data = "" });
        self.path = try self.tmp.dir.realPathFileAlloc(std.testing.io, "hosts.toml", a);
        self.workspace = try @import("workspace.zig").Workspace.init(a, self.cx, self.scope, std.testing.io, &self.config, self.path, nodes[0], nodes[1], nodes[2], nodes[3]);
        self.app = try application.ApplicationHost.initInDomain(domain, self.workspace, null);
        try self.scope.onCleanup(application.ApplicationHost, self.app, application.ApplicationHost.deinit);
        self.app.install();
        self.native = .{ .cx = self.cx, .store = store };
        self.host = try Host.mount(&self.native, self.app, null, null);
    }
    fn deinit(self: *@This()) void {
        if (!self.alive) return;
        self.alive = false;
        self.host.prepareWindowShutdown();
        self.host.deinit();
        self.cx.clearFocus();
        self.scope.dispose();
        self.cx.deinit();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
    fn open(self: *@This(), plugin: *@import("../plugins/fixture_probe/plugin.zig").Plugin, request: u64) !@import("../host/session_host.zig").Accepted {
        const accepted = try self.app.openEnvelope(.{ .protocol_id = "fixture_probe", .name = "Transfer canvas", .payload_version = 1, .payload = "{}" }, request);
        _ = try self.app.safeTick();
        const runtime = plugin.runtimeFor(accepted.handle).?;
        try self.host.challenge_host.submitAnswer(accepted.handle, runtime.challenge_id, accepted.handle.generation, .{ .secret_input = "controlled-test-only" }, runtime.challenge_deadline - 1);
        _ = try self.app.safeTick();
        _ = try self.app.safeTick();
        try std.testing.expectEqual(@import("../host/session_host.zig").Lifecycle.attached, self.app.sessions.queryState(accepted.handle).?.lifecycle);
        return accepted;
    }
};

test "automation acquisition synchronizes current activation and owner before the later frame hook" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    const domain = try application.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var window: TransferTestWindow = undefined;
    try window.init(domain, &store);
    defer window.deinit();
    const accepted = try window.open(plugin, 1191);
    const input = window.host.inputFor(accepted.handle).?;
    window.workspace.active_tab = 0;
    const focused = window.cx.focus_manager.getFocused() orelse return error.MissingFixtureFocus;
    focused.setLayoutW(200);
    focused.setLayoutH(100);
    const overlay = try ui.widgets.Modal(.{ .open = true, .managed_focus = false, .enter_transition = .none }).mount(window.scope, window.cx);
    const barrier = overlay.overlay;
    const layer = @constCast(window.cx.overlay_stack.findLayerForNode(barrier).?);
    layer.config.scoped_mask = true;
    barrier.setDisplay(.flex);
    const origin = if (barrier.parent) |parent| parent.globalRect() else ui.ComputedRect.init(0, 0, 0, 0);
    const rect = focused.globalRect();
    barrier.setLayoutRect(ui.ComputedRect.init(rect.x + rect.w - origin.x, rect.y - origin.y, 40, 40));
    try std.testing.expect(window.host.currentInputFocus().content_focused);
    barrier.setLayoutX(rect.x - origin.x);

    // Activation and approval can precede PluginWindowHost's after-layout hook.
    // The focused content is now under its scoped mask.
    input.setFocus(false, false);
    window.cx.window_active = true;
    const grant = try Host.acquireAutomation(window.app, accepted.handle, 1, null, null, std.math.maxInt(u64));
    try std.testing.expect(grant.proof.valid());
    try std.testing.expect(input.focused);
    try std.testing.expect(!input.content_focused);
    try std.testing.expect(input.human == null);

    // Conversely, a stale true must never authorize input after native blur.
    window.cx.window_active = false;
    try std.testing.expectError(error.WindowNotFocused, Host.acquireAutomation(window.app, accepted.handle, 1, null, null, std.math.maxInt(u64)));
    try std.testing.expect(!grant.proof.valid());
    try std.testing.expect(input.automation == null);
    try std.testing.expect(!input.focused);

    // A foreground window still cannot authorize a no-longer-active owner.
    input.setFocus(true, false);
    window.cx.window_active = true;
    window.workspace.active_tab = null;
    try std.testing.expectError(error.WindowNotFocused, Host.acquireAutomation(window.app, accepted.handle, 1, null, null, std.math.maxInt(u64)));
    try std.testing.expect(!input.focused);
}

test "BMC generic released retry remounts the same tab with the new owner" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    var manifest = plugin.manifest();
    manifest.integration.transport_loss = true;
    const domain = try application.Domain.initWithContributions(a, false, &.{manifest}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var window: TransferTestWindow = undefined;
    try window.init(domain, &store);
    defer window.deinit();
    const first = try window.open(plugin, 1101);
    const tab_id = window.workspace.tabs.items[0].tab_id;
    const legacy_id = window.workspace.tabs.items[0].id;
    const old_input = window.host.inputFor(first.handle).?;
    const old_sink = window.host.framesFor(first.handle).?;
    const factory = manifest.session_factory.?;
    try std.testing.expectEqual(@import("../host/session_host.zig").CloseReceipt.released, try factory.vtable.close(factory.context, first.handle, first.operation));
    try std.testing.expect(try domain.sessions.transportLost(first.handle, first.operation, .{ .domain = .transport, .code = "ReadOnlyFixtureClosed", .safe_message = "fixture closed", .cleanup = .released }));
    try window.host.tick(1);
    const next = try domain.sessions.retry(first.handle);
    _ = try window.app.safeTick();
    const runtime = plugin.runtimeFor(next.handle).?;
    try window.host.challenge_host.submitAnswer(next.handle, runtime.challenge_id, next.handle.generation, .{ .secret_input = "controlled-test-only" }, runtime.challenge_deadline - 1);
    _ = try window.app.safeTick();
    _ = try window.app.safeTick();
    try std.testing.expectEqual(@as(usize, 1), window.workspace.tabs.items.len);
    const tab = window.workspace.tabs.items[0];
    try std.testing.expectEqual(tab_id, tab.tab_id);
    try std.testing.expectEqual(legacy_id, tab.id);
    try std.testing.expect(tab.content_owner.eql(.{ .session = next.handle }));
    try std.testing.expectEqual(@import("../host/session_host.zig").Lifecycle.attached, domain.sessions.queryState(next.handle).?.lifecycle);
    try std.testing.expectEqual(@as(usize, 2), plugin.creates);
    try std.testing.expect(old_input.closed and !old_sink.accepting.load(.acquire));
    try std.testing.expect(window.host.inputFor(next.handle).? != old_input);
    try std.testing.expect(window.host.framesFor(next.handle).? != old_sink);
    _ = try window.app.safeTick();
    try std.testing.expectEqual(@as(usize, 1), window.workspace.tabs.items.len);
}

test "fixture production content transfer remounts same owner and preserves donor until destination closes" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    const domain = try application.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var first: TransferTestWindow = undefined;
    try first.init(domain, &store);
    defer first.deinit();
    var second: TransferTestWindow = undefined;
    try second.init(domain, &store);
    defer second.deinit();
    const accepted = try first.open(plugin, 1001);
    const sibling = try second.open(plugin, 1002);
    const source_sibling = try first.open(plugin, 1003);
    const input = first.host.inputFor(accepted.handle).?;
    const old_sink = first.host.framesFor(accepted.handle).?;
    const donor = first.host.retainer.?;
    const source_window = first.app.window_id;
    try input.setAuthorization(true, 7);
    input.setFocus(true, false);
    const lease = try input.acquire(.automation, 7);
    const old_texture = old_sink.texture.?;
    try input.transferWindow(second.app.window_id);
    try std.testing.expectEqual(@as(usize, 2), first.workspace.tabs.items.len);
    try first.host.tick(1);
    if (first.host.last_error) |err| {
        std.debug.print("transfer error {s}\n", .{@errorName(err)});
        return err;
    }
    const next_input = second.host.inputFor(accepted.handle).?;
    const next_sink = second.host.framesFor(accepted.handle).?;
    try std.testing.expect(input.closed and !old_sink.accepting.load(.acquire) and old_sink.texture == null);
    try std.testing.expect(old_texture != next_sink.texture.?);
    try std.testing.expectEqual(@as(usize, 1), first.workspace.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 2), second.workspace.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 3), plugin.creates);
    try std.testing.expectEqual(second.app, domain.ownerForHandle(accepted.handle).?);
    try std.testing.expect(domain.sessions.queryState(accepted.handle).?.create_operation.eql(accepted.operation));
    next_input.setFocus(true, false);
    const next_lease = try next_input.acquire(.automation, 7);
    try std.testing.expectEqual(lease.id, next_lease.id);
    try std.testing.expect(next_lease.context_instance != lease.context_instance);
    try std.testing.expectError(error.StaleInputLease, next_input.route(lease, 1, .{ .text = "stale" }, false));
    try std.testing.expectError(error.StaleInputLease, input.route(lease, 1, .{ .text = "stale" }, false));
    try std.testing.expectEqual(@as(usize, 1), donor.foreign_owners);
    first.deinit();
    try std.testing.expect(domain.ownerForWindow(source_window) == null);
    try std.testing.expectEqual(@as(usize, 1), plugin.releases);
    try std.testing.expectEqual(@import("../host/session_host.zig").Lifecycle.ended, domain.sessions.queryState(source_sibling.handle).?.lifecycle);
    try std.testing.expect(!plugin.runtimeFor(accepted.handle).?.context.?.tasks.?.cancelled());
    try std.testing.expect(try next_input.route(next_lease, 1, .{ .pointer = .{ .x = 12, .y = 8, .buttons = 0 } }, false));
    _ = try next_sink.drain();
    try std.testing.expectEqual(@as(usize, 1), plugin.runtimeFor(accepted.handle).?.input_events);
    try std.testing.expectEqual(@import("../host/session_host.zig").Lifecycle.attached, domain.sessions.queryState(sibling.handle).?.lifecycle);
    second.deinit();
    try std.testing.expectEqual(@as(usize, 3), plugin.releases);
    for (orphans) |orphan| try std.testing.expect(orphan != donor);
    try std.testing.expectEqual(@as(usize, store.next), store.releases);
}

test "fixture production content transfer returns with fresh facade and single donor token" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    const domain = try application.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var first: TransferTestWindow = undefined;
    try first.init(domain, &store);
    defer first.deinit();
    var second: TransferTestWindow = undefined;
    try second.init(domain, &store);
    defer second.deinit();
    const accepted = try first.open(plugin, 1011);
    const original = first.host.inputFor(accepted.handle).?;
    try original.setAuthorization(true, 3);
    original.setFocus(true, false);
    const old = try original.acquire(.automation, 3);
    try original.transferWindow(second.app.window_id);
    try first.host.tick(1);
    const remote = second.host.inputFor(accepted.handle).?;
    remote.setFocus(true, false);
    const middle = try remote.acquire(.automation, 3);
    try remote.transferWindow(first.app.window_id);
    try second.host.tick(2);
    const returned = first.host.inputFor(accepted.handle).?;
    returned.setFocus(true, false);
    const fresh = try returned.acquire(.automation, 3);
    try std.testing.expect(fresh.context_instance != old.context_instance and fresh.context_instance != middle.context_instance);
    try std.testing.expectError(error.StaleInputLease, returned.route(old, 1, .release_all, false));
    try std.testing.expectError(error.StaleInputLease, returned.route(middle, 1, .release_all, false));
    try std.testing.expectEqual(@as(usize, 1), first.host.retainer.?.tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), first.host.retainer.?.foreign_owners);
    try std.testing.expectEqual(@as(usize, 0), second.host.retainer.?.tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), plugin.creates);
    try std.testing.expectEqual(first.app, domain.ownerForHandle(accepted.handle).?);
    second.deinit();
    try std.testing.expect(!plugin.runtimeFor(accepted.handle).?.context.?.tasks.?.cancelled());
    try std.testing.expect(try returned.route(fresh, 1, .{ .text = "after return" }, false));
    first.deinit();
    try std.testing.expectEqual(@as(usize, 1), plugin.releases);
    try std.testing.expectEqual(@as(usize, store.next), store.releases);
}

test "fixture production content transfer rolls back target mount on provider refusal" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    var manifest = plugin.manifest();
    var vtable = manifest.session_factory.?.vtable.*;
    vtable.rebind_context = struct {
        fn reject(_: *anyopaque, _: identity.SessionHandle, _: contexts.HostContext) !void {
            return error.RebindRejected;
        }
    }.reject;
    manifest.session_factory.?.vtable = &vtable;
    const domain = try application.Domain.initWithContributions(a, false, &.{manifest}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var first: TransferTestWindow = undefined;
    try first.init(domain, &store);
    defer first.deinit();
    var second: TransferTestWindow = undefined;
    try second.init(domain, &store);
    defer second.deinit();
    const accepted = try first.open(plugin, 1021);
    const original = first.host.inputFor(accepted.handle).?;
    const original_sink = first.host.framesFor(accepted.handle).?;
    const original_texture = original_sink.texture;
    const original_attachment = domain.sessions.queryState(accepted.handle).?.attachment.?;
    try original.setAuthorization(true, 2);
    original.setFocus(true, false);
    const revoked = try original.acquire(.automation, 2);
    try original.transferWindow(second.app.window_id);
    try first.host.tick(1);
    try std.testing.expectEqual(error.RebindRejected, first.host.last_error.?);
    try std.testing.expectEqualStrings("RebindRejected", @errorName(original.transfer_state.failed));
    try std.testing.expectEqual(@as(usize, 1), first.workspace.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), second.workspace.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), second.host.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), first.host.retainer.?.foreign_owners);
    try std.testing.expect(std.meta.eql(original_attachment, domain.sessions.queryState(accepted.handle).?.attachment.?));
    try std.testing.expect(!original.closed and original_sink.texture == original_texture and original_sink.accepting.load(.acquire));
    try std.testing.expect(plugin.runtimeFor(accepted.handle).?.input == original);
    try std.testing.expect(plugin.runtimeFor(accepted.handle).?.frame_sink == original_sink);
    original.setFocus(true, false);
    const fresh = try original.acquire(.automation, 2);
    try std.testing.expectError(error.StaleInputLease, original.route(revoked, 1, .release_all, false));
    try std.testing.expect(try original.route(fresh, 1, .{ .text = "rollback survived" }, false));
    second.deinit();
    try std.testing.expectEqual(@as(usize, 0), plugin.releases);
    first.deinit();
    try std.testing.expectEqual(@as(usize, 1), plugin.releases);
    try std.testing.expectEqual(@as(usize, store.next), store.releases);
}

test "fixture generic new window freezes its envelope and tracks target renderer once" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    const domain = try application.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var first: TransferTestWindow = undefined;
    try first.init(domain, &store);
    defer first.deinit();
    var second: TransferTestWindow = undefined;
    try second.init(domain, &store);
    defer second.deinit();
    const asset = try first.workspace.registry.add(.{ .name = "Frozen canvas", .host = "", .user = "", .protocol_id = "fixture_probe", .plugin_payload = "{\"show_grid\":false}" });
    try first.workspace.identities.appendHosts(a, first.workspace.registry.hosts.len);
    var frozen = try first.app.freezeWindowConnection(first.workspace.hostId(0).?);
    defer frozen.deinit();
    try std.testing.expect(frozen.remote == null);
    var edited = first.workspace.registry.hosts[0];
    edited.name = "Edited after click";
    edited.plugin_payload = "{\"show_grid\":true}";
    _ = try first.workspace.registry.update(asset, edited);
    const accepted = try second.app.createWindowConnection(&frozen);
    try std.testing.expectEqual(@as(usize, 1), plugin.creates);
    try std.testing.expectEqual(@as(usize, 1), second.app.plugin_attempts.items.len);
    try std.testing.expectEqual(@as(usize, 0), first.app.plugin_attempts.items.len);
    const retained = domain.sessions.connectionEnvelope(accepted.handle).?;
    try std.testing.expectEqual(asset.id, retained.id);
    try std.testing.expectEqual(asset.revision, retained.revision);
    try std.testing.expectEqualStrings("Frozen canvas", retained.name);
    try std.testing.expectEqualStrings("{\"show_grid\":false}", retained.payload);
    try std.testing.expectEqual(second.app.window_id, domain.sessions.queryState(accepted.handle).?.target.window_id);
    _ = try second.app.safeTick();
    const runtime = plugin.runtimeFor(accepted.handle).?;
    try second.host.challenge_host.submitAnswer(accepted.handle, runtime.challenge_id, accepted.handle.generation, .{ .secret_input = "controlled-test-only" }, runtime.challenge_deadline - 1);
    _ = try second.app.safeTick();
    _ = try second.app.safeTick();
    try std.testing.expectEqual(@as(usize, 1), second.workspace.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), first.workspace.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 1), plugin.creates);
    try std.testing.expect(!runtime.show_grid);
    try std.testing.expectEqual(@import("../host/session_host.zig").Lifecycle.attached, domain.sessions.queryState(accepted.handle).?.lifecycle);
}

test "window released ordinary owners admit more than 128 creates and retry generations without reviving old facades" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |retry| {
        const plugin = try fixture.Plugin.init(a);
        defer plugin.deinit();
        var manifest = plugin.manifest();
        manifest.integration.transport_loss = true;
        const domain = try application.Domain.initWithContributions(a, false, &.{manifest}, &.{plugin.renderer()});
        defer domain.deinit();
        var store: TransferTestStore = .{};
        var window: TransferTestWindow = undefined;
        try window.init(domain, &store);
        defer window.deinit();
        const value: @import("../config/connection_envelope.zig").Envelope = .{ .protocol_id = "fixture_probe", .name = "Owner quota fixture", .payload_version = 1, .payload = "{}" };
        var accepted = try domain.sessions.open(value, .{ .request_key = 1, .target = .{ .window_id = window.app.window_id, .workspace_id = window.app.workspace_id } });
        const first_input = window.host.inputFor(accepted.handle).?;
        const first_frames = window.host.framesFor(accepted.handle).?;
        const first_cancel = &window.host.entries.items[0].cancel;
        for (0..136) |index| {
            try std.testing.expect(domain.sessions.createRejection(accepted.handle) == null);
            try std.testing.expect(try domain.sessions.cancel(accepted.operation));
            // No frame hook runs between release and the next admission.
            accepted = if (retry)
                try domain.sessions.retry(accepted.handle)
            else
                try domain.sessions.open(value, .{ .request_key = index + 2, .target = .{ .window_id = window.app.window_id, .workspace_id = window.app.workspace_id } });
            try std.testing.expect(domain.sessions.createRejection(accepted.handle) == null);
            try std.testing.expect(first_cancel.load(.acquire));
            try std.testing.expect(first_input.closed);
            try std.testing.expect(!first_frames.accepting.load(.acquire));
            try std.testing.expect(window.host.inputFor(accepted.handle).? != first_input);
        }
        try std.testing.expect(try domain.sessions.cancel(accepted.operation));
        try window.host.tick(1);
        try std.testing.expectEqual(@as(usize, 137), window.host.entries.items.len);
        try std.testing.expectEqual(@as(usize, 137), window.host.retainer.?.tokens.items.len);
        try std.testing.expectEqual(@as(usize, 137), window.host.content_host.entries.items.len);
        for (window.host.entries.items) |entry| try std.testing.expect(entry.released and entry.cancel.load(.acquire));
        for (window.host.content_host.entries.items) |entry| try std.testing.expect(entry.retired and entry.input.closed);
    }
}

test "window owner quota still rejects live and cleanup unknown owners until actual release" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const a = std.testing.allocator;
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    const domain = try application.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var window: TransferTestWindow = undefined;
    try window.init(domain, &store);
    defer window.deinit();
    const value: @import("../config/connection_envelope.zig").Envelope = .{ .protocol_id = "fixture_probe", .name = "Active owner quota", .payload_version = 1, .payload = "{}" };
    var first: ?@import("../host/session_host.zig").Accepted = null;
    for (1..129) |request| {
        const accepted = try domain.sessions.open(value, .{ .request_key = request, .target = .{ .window_id = window.app.window_id, .workspace_id = window.app.workspace_id } });
        try std.testing.expect(domain.sessions.createRejection(accepted.handle) == null);
        if (first == null) first = accepted;
    }
    const full = try domain.sessions.open(value, .{ .request_key = 129, .target = .{ .window_id = window.app.window_id, .workspace_id = window.app.workspace_id } });
    try std.testing.expectEqual(error.PluginOwnerLimit, domain.sessions.createRejection(full.handle).?);
    const original = first.?;
    try std.testing.expect(try domain.sessions.failed(original.handle, original.operation, .{ .domain = .plugin, .code = "FixtureUnknown", .safe_message = "cleanup unknown fixture", .cleanup = .unknown }));
    const unknown = try domain.sessions.open(value, .{ .request_key = 130, .target = .{ .window_id = window.app.window_id, .workspace_id = window.app.workspace_id } });
    try std.testing.expectEqual(error.PluginOwnerLimit, domain.sessions.createRejection(unknown.handle).?);
    const factory = plugin.manifest().session_factory.?;
    try std.testing.expectEqual(@import("../host/session_host.zig").CloseReceipt.released, try factory.vtable.close(factory.context, original.handle, original.operation));
    try std.testing.expect(try domain.sessions.createCleanupReceipt(original.handle, original.operation, .released));
    const replacement = try domain.sessions.open(value, .{ .request_key = 131, .target = .{ .window_id = window.app.window_id, .workspace_id = window.app.workspace_id } });
    try std.testing.expect(domain.sessions.createRejection(replacement.handle) == null);
}

test "BMC window probe scopes recycle only released presentation-free owner tokens" {
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const probes = @import("../host/probe_contract.zig");
    const a = std.testing.allocator;
    const Probe = struct {
        fn begin(_: *anyopaque, request: probes.ProbeRequest) !void {
            try std.testing.expect(request.restricted_context.transports != null);
            try std.testing.expect(request.restricted_context.secrets != null);
            try std.testing.expect(request.restricted_context.challenges != null);
            try std.testing.expect(request.restricted_context.trust.tls != null);
        }
        fn poll(_: *anyopaque, _: operation.OperationKey) !?probes.ProbeUpdate {
            return .{ .result = .{ .outcome = .succeeded, .cleanup = .released } };
        }
        fn cancel(_: *anyopaque, _: operation.OperationKey) probes.CloseReceipt {
            return .released;
        }
    };
    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    var manifest = plugin.manifest();
    manifest.connection.?.probe_factory = .{ .context = plugin, .begin = Probe.begin, .poll = Probe.poll, .cancel = Probe.cancel };
    const domain = try application.Domain.initWithContributions(a, false, &.{manifest}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var window: TransferTestWindow = undefined;
    try window.init(domain, &store);
    defer window.deinit();
    const host = window.host.probes.?;
    const editor = try host.bindParent(9017, 1);
    for (0..136) |index| {
        const token = try editor.begin(.{ .protocol_id = "fixture_probe", .name = "Read-only owner fixture", .payload_version = 1, .payload = "{}" }, 1);
        _ = try host.poll();
        try window.host.tick(@intCast(index));
        var result = try editor.snapshot(token, a);
        defer result.deinit();
        try std.testing.expect(result.value.complete);
        try std.testing.expectEqual(probes.Outcome.succeeded, result.value.outcome.?);
        try std.testing.expectEqual(@as(usize, 0), window.host.content_host.entries.items.len);
        try std.testing.expectEqual(@as(usize, 1), window.host.entries.items.len);
        try std.testing.expectEqual(@as(usize, 1), window.host.retainer.?.tokens.items.len);
        try std.testing.expect(window.host.entries.items[0].owner.eql(token.handle));
        try std.testing.expect(window.host.entries.items[0].released);
    }
}

test "plugin window host resolves deferred password_ref and key_passphrase_ref on worker thread for connection and probe" {
    const credential_store = @import("../config/credential_store.zig");
    const fixture = @import("../plugins/fixture_probe/plugin.zig");
    const probes = @import("../host/probe_contract.zig");
    const a = std.testing.allocator;

    var memory: credential_store.MemoryBackend = .{};
    defer memory.deinit();
    const CanceledBackend = struct {
        inner: *credential_store.MemoryBackend,
        fail_error: ?anyerror = null,
        fn get(raw: *anyopaque, alloc: std.mem.Allocator, scope_name: []const u8, reference: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail_error) |err| return err;
            return credential_store.MemoryBackend.backend(self.inner).get(self.inner, alloc, scope_name, reference);
        }
        fn add(raw: *anyopaque, scope_name: []const u8, reference: []const u8, value: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return credential_store.MemoryBackend.backend(self.inner).add(self.inner, scope_name, reference, value);
        }
        fn remove(raw: *anyopaque, scope_name: []const u8, reference: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return credential_store.MemoryBackend.backend(self.inner).remove(self.inner, scope_name, reference);
        }
        fn collect(raw: *anyopaque, scope_name: []const u8, keep: []const []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return credential_store.MemoryBackend.backend(self.inner).collect(self.inner, scope_name, keep);
        }
    };
    var mock: CanceledBackend = .{ .inner = &memory };
    const previous_backend = credential_store.useBackendForTesting(.{ .context = &mock, .get = CanceledBackend.get, .add = CanceledBackend.add, .remove = CanceledBackend.remove, .collect = CanceledBackend.collect });
    defer credential_store.restoreBackendForTesting(previous_backend);

    const pw_ref = "zw1_1111111111111111111111111111111111111111111111111111111111111111";
    const key_ref = "zw1_2222222222222222222222222222222222222222222222222222222222222222";
    const missing_ref = "zw1_3333333333333333333333333333333333333333333333333333333333333333";
    const scope_name = try credential_store.scopeService();
    try memory.backend().add(memory.backend().context, scope_name, pw_ref, "jump-pw-secret");
    try memory.backend().add(memory.backend().context, scope_name, key_ref, "jump-key-passphrase");

    const plugin = try fixture.Plugin.init(a);
    defer plugin.deinit();
    var probe_state: struct {
        route_ids: [2]identity.ConnectionId = undefined,
        factory: ?transports.Factory = null,
        configs: ?resolver.Resolver = null,
        owner: ?identity.SessionHandle = null,
    } = .{};
    const ProbeCallbacks = struct {
        fn begin(raw: *anyopaque, request: probes.ProbeRequest) !void {
            const state: *@TypeOf(probe_state) = @ptrCast(@alignCast(raw));
            state.factory = request.restricted_context.transports;
            state.configs = request.restricted_context.connection_configs;
            state.owner = request.handle;
        }
        fn poll(_: *anyopaque, _: operation.OperationKey) !?probes.ProbeUpdate {
            return .{ .result = .{ .outcome = .succeeded, .cleanup = .released } };
        }
        fn cancel(_: *anyopaque, _: operation.OperationKey) probes.CloseReceipt {
            return .released;
        }
    };
    var manifest = plugin.manifest();
    manifest.connection.?.probe_factory = .{ .context = &probe_state, .begin = ProbeCallbacks.begin, .poll = ProbeCallbacks.poll, .cancel = ProbeCallbacks.cancel };
    const domain = try application.Domain.initWithContributions(a, false, &.{manifest}, &.{plugin.renderer()});
    defer domain.deinit();
    var store: TransferTestStore = .{};
    var window: TransferTestWindow = undefined;
    try window.init(domain, &store);
    defer window.deinit();

    const pw_hop = try window.workspace.registry.add(.{ .name = "jump-pw", .host = "jump-pw.invalid", .user = "op", .auth_mode = .password, .password = null, .password_ref = pw_ref });
    const key_hop = try window.workspace.registry.add(.{ .name = "jump-key", .host = "jump-key.invalid", .user = "op", .auth_mode = .private_key, .identity_file = "/tmp/id_ed25519", .key_passphrase = null, .key_passphrase_ref = key_ref });
    const unsaved_hop = try window.workspace.registry.add(.{ .name = "jump-unsaved", .host = "jump-unsaved.invalid", .user = "op", .auth_mode = .password, .password = null, .password_ref = null });
    const missing_hop = try window.workspace.registry.add(.{ .name = "jump-missing", .host = "jump-missing.invalid", .user = "op", .auth_mode = .password, .password = null, .password_ref = missing_ref });

    // 1. Formal connection context (createContext)
    const accepted = try window.open(plugin, 2001);
    const ctx = plugin.runtimeFor(accepted.handle).?.context.?;
    var route = try ctx.connection_configs.?.freezeRoute(&.{ pw_hop.id, key_hop.id }, a);
    defer route.deinit();

    const cancel_flag: std.atomic.Value(bool) = .init(false);
    const owned = try ctx.transports.?.prepareOwned(.{ .session = accepted.handle }, &route, .connection, &cancel_flag);
    defer owned.deinit() catch unreachable;
    try std.testing.expect(owned.options[0].auth == .password_prompt);
    try std.testing.expect(owned.options[1].auth.private_key.passphrase == null);
    try std.testing.expectEqualStrings(pw_ref, owned.credential_references[0].?);
    try std.testing.expectEqualStrings(key_ref, owned.credential_references[1].?);
    try owned.resolveCredentials();
    try std.testing.expectEqualStrings("jump-pw-secret", owned.options[0].auth.password);
    try std.testing.expectEqualStrings("jump-key-passphrase", owned.options[1].auth.private_key.passphrase.?);

    // Unsaved password jump hop (neither password nor password_ref) still requires interactive auth.
    var unsaved_route = try ctx.connection_configs.?.freezeRoute(&.{unsaved_hop.id}, a);
    defer unsaved_route.deinit();
    try std.testing.expectError(error.AuthenticationInteractionRequired, ctx.transports.?.prepareOwned(.{ .session = accepted.handle }, &unsaved_route, .connection, &cancel_flag));

    // Missing saved credential reference fails with CredentialMissing during worker resolution.
    var missing_route = try ctx.connection_configs.?.freezeRoute(&.{missing_hop.id}, a);
    defer missing_route.deinit();
    const missing_owned = try ctx.transports.?.prepareOwned(.{ .session = accepted.handle }, &missing_route, .connection, &cancel_flag);
    defer missing_owned.deinit() catch unreachable;
    try std.testing.expectError(error.CredentialMissing, missing_owned.resolveCredentials());

    // System authentication canceled propagates CredentialAuthenticationCanceled.
    const canceled_owned = try ctx.transports.?.prepareOwned(.{ .session = accepted.handle }, &route, .connection, &cancel_flag);
    defer canceled_owned.deinit() catch unreachable;
    mock.fail_error = error.CredentialAuthenticationCanceled;
    try std.testing.expectError(error.CredentialAuthenticationCanceled, canceled_owned.resolveCredentials());
    mock.fail_error = null;

    // Task cancellation fails with Cancelled before completing resolution.
    var aborted: std.atomic.Value(bool) = .init(false);
    const aborted_owned = try ctx.transports.?.prepareOwned(.{ .session = accepted.handle }, &route, .connection, &aborted);
    defer aborted_owned.deinit() catch unreachable;
    aborted.store(true, .release);
    try std.testing.expectError(error.Cancelled, aborted_owned.resolveCredentials());

    // 2. Wizard probe context (probeContext)
    const probe_host = window.host.probes.?;
    const editor = try probe_host.bindParent(9091, 1);
    const token = try editor.begin(.{ .protocol_id = "fixture_probe", .name = "Probe route", .payload_version = 1, .payload = "{}" }, 1);
    var probe_route = try probe_state.configs.?.freezeRoute(&.{ pw_hop.id, key_hop.id }, a);
    defer probe_route.deinit();
    const probe_owned = try probe_state.factory.?.prepareOwned(.{ .session = probe_state.owner.? }, &probe_route, .probe, &cancel_flag);
    defer probe_owned.deinit() catch unreachable;
    try probe_owned.resolveCredentials();
    try std.testing.expectEqualStrings("jump-pw-secret", probe_owned.options[0].auth.password);
    try std.testing.expectEqualStrings("jump-key-passphrase", probe_owned.options[1].auth.private_key.passphrase.?);
    _ = try probe_host.poll();
    try window.host.tick(1);
    var result = try editor.snapshot(token, a);
    defer result.deinit();
    try std.testing.expect(result.value.complete);
}

test "collectNotesWebOcclusions follows live z-index across raised layers and includes mascot" {
    const FloatingSurface = @import("floating_surface.zig").Surface;
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 760);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();

    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const portal = try cx.ensurePopoverPortalRoot();

    // First push an earlier overlay (slot 0) and then the floating note (slot 1),
    // then raise the earlier overlay ABOVE the floating note.
    const earlier_popup = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 500 }, .top = .{ .px = 120 } },
        .width = .{ .px = 240 },
        .height = .{ .px = 180 },
        .hit_behavior = .@"opaque",
    }, .{});
    const notes_float = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 400 }, .top = .{ .px = 40 } },
        .width = .{ .px = 780 },
        .height = .{ .px = 700 },
        .hit_behavior = .@"opaque",
    }, .{});
    try portal.appendChild(std.testing.allocator, earlier_popup);
    try portal.appendChild(std.testing.allocator, notes_float);

    const popup_surface = try FloatingSurface.mount(cx, scope, earlier_popup, .{ .coverage = earlier_popup });
    const notes_surface = try FloatingSurface.mount(cx, scope, notes_float, .{ .coverage = notes_float });
    popup_surface.activate();
    notes_surface.activate();
    cx.layout();

    var covers: [16]web_surface.Occlusion = undefined;
    const slot = notes_float.globalRect();

    // Before raising, earlier_popup has lower z_index and must NOT occlude notes_float.
    const before_count = collectNotesWebOcclusions(cx, notes_float, notes_float, null, null, null, null, null, &.{}, slot, &covers);
    try std.testing.expectEqual(@as(usize, 0), before_count);

    // After raising earlier_popup, its z_index exceeds notes_float even though it occupies an earlier array slot.
    popup_surface.activate();
    const mascot_mock = struct {
        fn collect(_: *anyopaque, out: []web_surface.Occlusion) usize {
            out[0] = .{ .x = 1130, .y = 500, .w = 44, .h = 44, .radius = 22 };
            return 1;
        }
    };
    const after_count = collectNotesWebOcclusions(
        cx,
        notes_float,
        notes_float,
        null,
        null,
        null,
        .{ .context = notes_float, .collect = mascot_mock.collect },
        null,
        &.{},
        slot,
        &covers,
    );
    try std.testing.expectEqual(@as(usize, 2), after_count);
    try std.testing.expectApproxEqAbs(@as(f32, 500), covers[0].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1130), covers[1].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 22), covers[1].radius, 0.5);
}

test "collectNotesWebOcclusions and collectWebOcclusions include portal top bubbles and notification cards" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 760);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const portal = try cx.ensurePopoverPortalRoot();

    const export_bubble = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 856 }, .top = .{ .px = 62 } },
        .width = .{ .px = 324 },
        .height = .{ .px = 148 },
        .border = .{ .radius = 12 },
        .hit_behavior = .@"opaque",
    }, .{});
    export_bubble.meta.ownership.meta.test_id = "notes.export.bubble";
    try portal.appendChild(std.testing.allocator, export_bubble);

    const quit_bubble = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } },
        .width = .{ .px = 1200 },
        .height = .{ .px = 760 },
        .hit_behavior = .@"opaque",
    }, .{});
    quit_bubble.meta.ownership.meta.test_id = "app.quit.bubble";
    quit_bubble.setDisplay(.none);
    try portal.appendChild(std.testing.allocator, quit_bubble);

    const local_toast = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 400 }, .top = .{ .px = 100 } },
        .width = .{ .px = 120 },
        .height = .{ .px = 32 },
        .border = .{ .radius = 12 },
        .hit_behavior = .pass_through,
    }, .{});
    local_toast.meta.ownership.meta.test_id = "notifications.local";
    try portal.appendChild(std.testing.allocator, local_toast);

    cx.layout();
    const slot: ui.ComputedRect = .{ .x = 240, .y = 40, .w = 960, .h = 720 };
    var covers: [16]web_surface.Occlusion = undefined;

    const web_count = collectWebOcclusions(cx, null, null, null, null, null, null, slot, &covers);
    try std.testing.expectEqual(@as(usize, 2), web_count);
    try std.testing.expectApproxEqAbs(@as(f32, 856), covers[0].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 12), covers[0].radius, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 400), covers[1].x, 0.5);

    const notes_count = collectNotesWebOcclusions(cx, null, null, null, null, null, null, null, &.{}, slot, &covers);
    try std.testing.expectEqual(@as(usize, 2), notes_count);

    // Showing app.quit.bubble adds its full-window scrim rect to covers.
    quit_bubble.setDisplay(.flex);
    cx.layout();
    const quit_count = collectNotesWebOcclusions(cx, null, null, null, null, null, null, null, &.{}, slot, &covers);
    try std.testing.expectEqual(@as(usize, 3), quit_count);
    try std.testing.expectApproxEqAbs(@as(f32, 1200), covers[1].w, 0.5);
}

test "collectNotesWebOcclusions substitutes settings_card for full-window settings_backdrop" {
    const FloatingSurface = @import("floating_surface.zig").Surface;
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 760);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();

    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const settings_backdrop = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } },
        .width = .{ .px = 1200 },
        .height = .{ .px = 760 },
        .hit_behavior = .@"opaque",
    }, .{});
    const settings_card = try ui.box(cx, .{
        .position = .absolute,
        .inset = .{ .left = .{ .px = 200 }, .top = .{ .px = 100 } },
        .width = .{ .px = 800 },
        .height = .{ .px = 560 },
        .border = .{ .radius = 16 },
        .hit_behavior = .@"opaque",
    }, .{});
    try settings_backdrop.appendChild(std.testing.allocator, settings_card);
    try cx.root.?.appendChild(std.testing.allocator, settings_backdrop);

    const surface = try FloatingSurface.mount(cx, scope, settings_backdrop, .{ .dialog = true });
    surface.activate();
    cx.layout();

    const slot: ui.ComputedRect = .{ .x = 240, .y = 40, .w = 960, .h = 720 };
    var covers: [16]web_surface.Occlusion = undefined;
    const count = collectNotesWebOcclusions(cx, null, null, null, settings_backdrop, settings_card, null, null, &.{}, slot, &covers);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectApproxEqAbs(@as(f32, 200), covers[0].x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), covers[0].y, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 800), covers[0].w, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 560), covers[0].h, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 16), covers[0].radius, 0.5);
}
