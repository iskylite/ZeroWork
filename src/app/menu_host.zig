//! Context menu host extracted from `src/main.zig`.
const std = @import("std");
const ui = @import("ui");
const applog = @import("../platform/applog.zig");
const app_theme = @import("../ui/app_theme.zig");
const ws = @import("../ui/workspace.zig");
const Palette = ws.Palette;
const design = @import("../ui/design.zig");
const shell_styles = @import("../ui/shell_styles.zig");
const hosts_mod = @import("../config/hosts.zig");
const credential_store = @import("../config/credential_store.zig");
const scoped_modal = @import("../ui/scoped_modal.zig");
const wizard_mod = @import("../ui/wizard.zig");
const remote_editor = @import("../plugins/remote/editor_factory.zig");
const ssh_session = @import("../proto/ssh/session.zig");
const TerminalViewNode = @import("../ui/terminal_view.zig").TerminalViewNode;
const SessionRuntime = @import("../host/runtime_service.zig").Runtime;
const RuntimeConfig = @import("../config/runtime_config.zig").RuntimeConfig;
const SettingsController = @import("../config/settings_controller.zig").Controller;
const settings_content_view = @import("../config/settings_content_view.zig");
const MenuState = @import("../ui/context_menu_state.zig").State;
const MenuTrigger = @import("../ui/context_menu_state.zig").Trigger;
const ai_attachments = @import("../ai/local_text_attachments.zig");
const FileSheet = @import("../platform/file_sheet.zig").Sheet;
const application_host_mod = @import("../ui/application_host.zig");
const FloatingSurface = @import("../ui/floating_surface.zig");
const workspace_popup = FloatingSurface.workspace_popup;
const keybindings = @import("../config/keybindings.zig");
const HistoryHost = @import("../ui/history_host.zig").Host;
const NotificationHost = @import("../host/notification_host.zig").Host;
const App = @import("zenit_app").App;

pub fn MenuHost(comptime Deps: type) type {
    return struct {
        const Self = @This();

    pub const ExportPicker = struct {
        sheet: FileSheet,
        capture: @import("../ui/session_export.zig").SessionCapture,
        format: @import("../ui/session_export.zig").Format,
        runtime: @FieldType(ws.SessionTab, "runtime"),
        archive: @FieldType(ws.SessionTab, "archive_document"),
        local_service: ?@import("../host/terminal_service.zig").Service,
    };

    pending_sidebar_action: ?struct { owner: @import("../host/identity.zig").AssetOwner, action: @import("../ui/sidebar_view.zig").HostAction } = null,
    export_picker: ?ExportPicker = null,

    allocator: std.mem.Allocator,
    cx: *ui.Cx,
    state: MenuState = .{},
    panel: *ui.Node,
    chrome: ?*ui.Node = null,
    popover_open: ?*ui.Signal(bool) = null,
    scope: *ui.Scope,
    /// Rows of the currently rendered menu, rebuilt per show(); row_index →
    /// item index mapping is 1:1 (separators/headers own their row nodes).
    rows: std.ArrayList(*ui.Node) = .empty,
    row_scope: ?*ui.Scope = null,
    item_rows: std.ArrayList(MenuRow) = .empty,
    render_revision: u64 = 0,
    menu_height: f32 = 0,
    workspace: ?*ws.Workspace = null,
    ai: ?*Deps.AiHost = null,
    command_history: ?*@import("../ui/command_history_view.zig").View = null,
    wizard: ?*wizard_mod.Wizard = null,
    wizard_host: ?*Deps.WizardHost = null,
    edit_host_index: ?usize = null,
    /// Host registry index when the menu targets a sidebar row.
    context_host: ?usize = null,
    /// Tab index when the menu targets the tab strip.
    context_tab: ?usize = null,
    connection_details_host: ?*@import("../ui/connection_details_host.zig").Host = null,
    anchor: ui.ComputedRect = .{ .x = 0, .y = 40, .w = 0, .h = 0 },
    rename_input: ?*ui.Node = null,
    history_host: ?*HistoryHost = null,
    captured_tab: ?@import("../host/identity.zig").TabId = null,
    captured_owner: ?@import("../host/identity.zig").ContentOwner = null,
    captured_terminal_intent: ?Deps.AiHost.TerminalIntent = null,
    captured_host: ?ws.HostId = null,
    captured_asset: ?@import("../host/identity.zig").AssetOwner = null,
    captured_group_target: ?@import("../host/identity.zig").TabId = null,
    asset_action_view: ?*@import("../ui/asset_action_view.zig").View = null,
    asset_action_colors: ?app_theme.Colors = null,
    sidebar_search_value: ?*ui.Signal([]const u8) = null,
    using_capture: bool = false,
    settings: ?*Deps.SettingsHost = null,
    transfer_host: ?*Deps.TransferHost = null,
    global_theme_context: ?*anyopaque = null,
    background_socks: ?*@import("../ui/socks_background_host.zig").Host = null,
    global_theme: ?*const fn (*anyopaque) void = null,

    pub const MenuRow = struct { node: *ui.Node, item_index: usize, enabled: bool, style: *ui.Signal(ui.BoxStyle) };

    pub fn show(self: *Self, trigger: MenuTrigger) void {
        self.showWith(trigger, null, null);
    }

    /// Full trigger entry: carries the sidebar host / tab strip context the
    /// actions need (open a session for host N, close tab M, …).
    pub fn showWith(self: *Self, trigger: MenuTrigger, host_index: ?usize, tab_index: ?usize) void {
        // Right-click in the terminal area is the smart action per the design
        // mockups: selection present = copy, empty = paste. The full menu is
        // middle-click.
        if (trigger == .terminal_right_click) {
            self.smartRightClick();
            return;
        }
        if (self.workspace) |workspace| workspace.setTabMenuOpen(true);
        const kind = @import("../ui/context_menu_state.zig").kindFor(trigger);
        self.context_host = if (kind == .host_asset) host_index else null;
        self.captured_host = if (self.context_host) |index| if (self.workspace) |workspace| workspace.hostId(index) else null else null;
        self.captured_asset = if (self.context_host) |index| if (self.workspace) |workspace| if (index < workspace.registry.hosts.len) workspace.registry.hosts[index].owner() else null else null else null;
        self.context_tab = tab_index orelse if (kind != .host_asset) if (self.workspace) |workspace| workspace.active_tab else null else null;
        self.captured_tab = null;
        self.captured_owner = null;
        self.captured_terminal_intent = null;
        self.captured_group_target = if (self.workspace) |workspace| workspace.currentGroupTarget() else null;
        if (self.workspace) |workspace| if (self.context_tab) |index| if (index < workspace.tabs.items.len) {
            self.captured_tab = workspace.tabs.items[index].tab_id;
            self.captured_owner = workspace.tabs.items[index].content_owner;
            if (kind == .terminal) self.captured_terminal_intent = self.terminalIntent(index);
        };
        const session_ended = self.targetSessionEnded(self.context_tab);
        const retained_terminal_available = if (self.context_tab) |index| if (self.workspace) |workspace|
            index < workspace.tabs.items.len and workspace.tabs.items[index].terminal != null and !workspace.tabs.items[index].closing
        else
            false else false;
        self.state.show(kind, .{
            .capability_snapshot = self.capabilitiesForTab(self.context_tab),
            .has_saved_connection = if (self.workspace) |workspace| if (self.context_tab) |index| workspace.savedConnectionForTab(index) != null else null else null,
            .has_exportable_node_config = switch (kind) {
                .host_asset => self.exportableHostAsset(),
                .tab => self.exportableTab(self.context_tab),
                else => false,
            },
            .has_unsaved_connection = if (self.context_tab) |index| self.unsavedConnectionForTab(index) != null else false,
            .new_window_available = Deps.processState().windows != null and (self.captured_asset != null or self.captured_tab != null),
            .can_transfer_tab = if (self.context_tab) |index| if (self.workspace) |workspace|
                Deps.processState().windows != null and workspace.canTransferTab(index)
            else
                false else false,
            .can_move_to_new_window = if (self.context_tab) |index| if (self.workspace) |workspace|
                Deps.processState().windows != null and workspace.model.visibleCount() > 1 and workspace.canTransferTab(index)
            else
                false else false,
            .has_other_window = if (Deps.processState().windows) |process| process.runtime.windows.items.len > 1 else false,
            .reuse_connection_available = if (self.context_tab) |index| if (self.workspace) |workspace| workspace.tabs.items[index].runtime != null else false else false,
            .local_session = self.isLocalTarget(),
            .read_only = self.targetReadOnly(self.context_tab),
            .transfer_available = self.transferTargetAvailable(),
            .has_selection = self.activeHasSelection(),
            .ai_selection_available = (kind != .terminal or self.captured_terminal_intent != null),
            .retained_terminal_available = retained_terminal_available,
            .session_ended = session_ended,
            .multi_tabs = if (self.workspace) |w| w.model.tabs.items.len > 1 else false,
            .background_socks = self.backgroundAvailable(),
            .background_active = if (self.background_socks) |background| if (self.captured_asset) |asset| background.hasAsset(asset) else false else false,
            .group_target_available = self.captured_group_target != null,
            .single_session = if (self.workspace) |workspace| workspace.active_group_view == null else false,
        });
        self.render() catch |err| {
            if (self.workspace) |workspace| workspace.setTabMenuOpen(false);
            applog.warn(.ui, "menu render failed: {s}", .{@errorName(err)});
            return;
        };
        if (self.popover_open) |open| open.set(true);
        self.positionPanel();
        self.cx.requestRedraw();
    }

    /// MenuBridge callback: (ctx, trigger, host_index, tab_index, multi_tabs).
    /// Sidebar route marker: Workspace resolved the host's session tab; the
    /// chain card itself stays owned by the shared connection-details host.
    pub fn sidebarChain(ctx: ?*anyopaque, tab_index: usize) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        const details = self.connection_details_host orelse return;
        details.showForTab(tab_index);
    }
    pub fn sidebarChainFeedback(ctx: ?*anyopaque, message: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        const details = self.connection_details_host orelse return;
        details.showFeedback(message);
    }
    pub fn sidebarAction(ctx: ?*anyopaque, index: usize, action: @import("../ui/sidebar_view.zig").HostAction) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        const workspace = self.workspace orelse return;
        if (index >= workspace.registry.hosts.len) return;
        self.pending_sidebar_action = .{ .owner = workspace.registry.hosts[index].owner(), .action = action };
        self.cx.requestRedraw();
    }
    pub fn drainSidebarAction(self: *Self) void {
        const pending = self.pending_sidebar_action orelse return;
        self.pending_sidebar_action = null;
        const workspace = self.workspace orelse return;
        _ = workspace.registry.get(pending.owner) catch return;
        const index = workspace.registry.indexOf(pending.owner.id) orelse return;
        self.hide();
        self.context_host = index;
        self.captured_host = workspace.hostId(index);
        self.captured_asset = pending.owner;
        self.context_tab = null;
        self.captured_tab = null;
        self.captured_owner = null;
        self.runCapturedAction(if (pending.action == .copy) .clone_host else .edit_host);
    }
    pub fn bridgeFire(ctx: ?*anyopaque, trigger: MenuTrigger, host_index: usize, tab_index: ?usize, multi_tabs: bool, anchor: ui.ComputedRect) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        _ = multi_tabs; // recomputed inside showWith from the live tab count
        self.anchor = anchor;
        self.showWith(trigger, host_index, tab_index);
    }

    pub fn hide(self: *Self) void {
        if (self.workspace) |workspace| workspace.setTabMenuOpen(false);
        if (self.popover_open) |open| open.set(false);
        self.state.dismiss();
        self.cx.requestRedraw();
    }

    pub fn popoverChanged(self: *Self, open: bool) void {
        if (!open) {
            if (self.workspace) |workspace| workspace.setTabMenuOpen(false);
            self.state.dismiss();
        }
    }

    pub fn materialOwner(raw: *anyopaque) ?*ui.Node {
        const self: *Self = @ptrCast(@alignCast(raw));
        if (self.state.open != .terminal) return null;
        const owner = self.captured_owner orelse return null;
        const workspace = self.workspace orelse return null;
        return if (owner == .session) workspace.overlayOwner(owner.session) else null;
    }

    pub fn popoverAnchor(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *Self = @ptrCast(@alignCast(raw));
        const host = self.state.open == .host_asset;
        // Zenit caps the popup at the free space on the chosen side. If
        // neither side fits, shift the virtual anchor before it measures.
        const h = if (host) 0 else self.anchor.h;
        const clearance = 8 + 4; // viewport padding + popover offset
        const x = self.anchor.x + (if (host) self.anchor.w else @as(f32, 0));
        const last_bottom = self.cx.viewport.height - clearance - self.menu_height;
        if (self.anchor.y + h > last_bottom and self.anchor.y < self.menu_height + clearance)
            return .{ .x = x, .y = @max(0, last_bottom), .w = 0, .h = 0 };
        return .{ .x = x, .y = self.anchor.y, .w = 0, .h = h };
    }

    pub fn positionPanel(self: *Self) void {
        const size = @import("../ui/context_menus.zig").panelSize(self.state.open orelse return, self.state.context);
        const width = size.width;
        self.menu_height = size.height;
        // Keep the row inset independent of the popover's default padding.
        if (self.chrome) |chrome| chrome.setStyleInline(self.allocator, .{ .width = .{ .px = width }, .min_width = width, .max_width = width, .padding = ui.Padding.symmetric(9, 8), .gap = 0 });
        // fit_content shares chrome and content; filling that same node
        // would overwrite the menu width and stretch it across the portal.
        if (self.chrome == null or self.panel != self.chrome.?) self.panel.setStyle(self.allocator, .width, .fill());
        self.panel.markLayoutDirty();
    }

    pub fn isLocalTarget(self: *const Self) bool {
        const workspace = self.workspace orelse return false;
        const index = self.context_tab orelse return false;
        return index < workspace.tabs.items.len and workspace.isLocalSession(workspace.tabs.items[index].id);
    }

    pub fn transferTargetAvailable(self: *Self) bool {
        const transfer = self.transfer_host orelse return false;
        const workspace = self.workspace orelse return false;
        const index = self.context_tab orelse return false;
        if (index >= workspace.tabs.items.len) return false;
        const tab = workspace.tabs.items[index];
        if (tab.closing or tab.archived or tab.failed or tab.runtime == null or tab.content_owner != .session) return false;
        const snapshot = (transfer.application.sessions.capabilitySnapshot(tab.content_owner.session) catch return false) orelse return false;
        return @import("../host/actions.zig").project(.upload, snapshot).enabled;
    }

    pub fn capabilitiesForTab(self: *Self, index: ?usize) ?@import("../host/capability_snapshot.zig").Snapshot {
        const workspace = self.workspace orelse return null;
        const selected = index orelse return null;
        if (selected >= workspace.tabs.items.len) return null;
        const owner = workspace.tabs.items[selected].content_owner;
        if (owner != .session) return null;
        const application = if (self.transfer_host) |transfer| transfer.application else if (self.ai) |ai| ai.application_host orelse return null else return null;
        return application.sessions.capabilitySnapshot(owner.session) catch null;
    }

    const UnsavedConnection = union(enum) {
        remote: hosts_mod.HostConfig,
        plugin: @import("../config/connection_envelope.zig").Envelope,
    };

    pub fn unsavedConnectionForTab(self: *Self, index: usize) ?UnsavedConnection {
        const workspace = self.workspace orelse return null;
        if (index >= workspace.tabs.items.len) return null;
        const tab = workspace.tabs.items[index];
        if (tab.local or tab.closing or tab.content_owner != .session) return null;
        if (tab.temporaryHost()) |host| {
            const manifest = workspace.plugins.find(host.protocolId()) orelse return null;
            _ = manifest.connection orelse return null;
            return .{ .remote = host };
        }
        if (tab.plugin_protocol_id.len == 0) return null;
        const wizard = self.wizard_host orelse return null;
        const value = wizard.application_host.sessions.connectionEnvelope(tab.content_owner.session) orelse return null;
        if (@backingInt(value.id) != 0) return null;
        const manifest = workspace.plugins.find(value.protocol_id) orelse return null;
        _ = manifest.connection orelse return null;
        return .{ .plugin = value };
    }

    pub fn exportableHostAsset(self: *Self) bool {
        const workspace = self.workspace orelse return false;
        const owner = self.captured_asset orelse return false;
        const host = workspace.registry.get(owner) catch return false;
        return @import("../config/node_export.zig").canExportHost(host);
    }

    pub fn exportableTab(self: *Self, index: ?usize) bool {
        const node_export = @import("../config/node_export.zig");
        const workspace = self.workspace orelse return false;
        const selected = index orelse return false;
        if (selected >= workspace.tabs.items.len) return false;
        const tab = workspace.tabs.items[selected];
        if (tab.local or tab.closing or tab.archived or tab.content_owner != .session) return false;
        if (workspace.savedConnectionForTab(selected)) |owner| {
            const host = workspace.registry.get(owner) catch return false;
            return node_export.canExportHost(host);
        }
        if (tab.host_snapshot) |snapshot| return node_export.canExportHost(snapshot.value);
        if (tab.plugin_protocol_id.len != 0) {
            if (!node_export.canExportProtocol(tab.plugin_protocol_id)) return false;
            const wizard = self.wizard_host orelse return false;
            return wizard.application_host.sessions.connectionEnvelope(tab.content_owner.session) != null;
        }
        return false;
    }

    pub fn exportNodeConfigText(self: *Self) ![]u8 {
        const node_export = @import("../config/node_export.zig");
        const workspace = self.workspace orelse return error.MissingWorkspace;
        if (self.context_host) |host_index| {
            const host = if (self.captured_asset) |owner|
                try workspace.registry.get(owner)
            else if (host_index < workspace.registry.hosts.len)
                workspace.registry.hosts[host_index]
            else
                return error.InvalidHost;
            return node_export.formatHost(self.allocator, host, &workspace.registry);
        }
        if (self.context_tab) |tab_index| {
            if (tab_index >= workspace.tabs.items.len) return error.InvalidTab;
            const tab = workspace.tabs.items[tab_index];
            if (tab.local or tab.closing or tab.archived or tab.content_owner != .session) return error.UnsupportedProtocol;
            if (workspace.savedConnectionForTab(tab_index)) |owner| {
                const host = try workspace.registry.get(owner);
                return node_export.formatHost(self.allocator, host, &workspace.registry);
            }
            if (tab.host_snapshot) |snapshot| {
                return node_export.formatHost(self.allocator, snapshot.value, &workspace.registry);
            }
            if (tab.plugin_protocol_id.len != 0) {
                const wizard = self.wizard_host orelse return error.UnsupportedProtocol;
                const envelope = wizard.application_host.sessions.connectionEnvelope(tab.content_owner.session) orelse return error.UnsupportedProtocol;
                return node_export.formatEnvelope(self.allocator, envelope, &workspace.registry);
            }
            return error.UnsupportedProtocol;
        }
        return error.InvalidHost;
    }

    pub fn backgroundAvailable(self: *Self) bool {
        if (self.background_socks == null or self.state.open != .host_asset and self.context_host == null) return false;
        const workspace = self.workspace orelse return false;
        const owner = self.captured_asset orelse return false;
        const host = workspace.registry.get(owner) catch return false;
        const manifest = workspace.plugins.find(host.protocolId()) orelse return false;
        return manifest.session_factory != null and manifest.supports(@import("../host/plugin_registry.zig").legacyServiceDefinition(.forward)) and @backingInt(owner.id) != 0 and !workspace.shutting_down;
    }

    pub fn targetSessionEnded(self: *const Self, index: ?usize) bool {
        const workspace = self.workspace orelse return false;
        const selected = index orelse return false;
        if (selected >= workspace.tabs.items.len) return false;
        const tab = workspace.tabs.items[selected];
        if (tab.archived) return false;
        if (tab.local) return tab.local_state == .exited or tab.local_state == .failed;
        if (tab.failed) return true;
        if (tab.terminal) |terminal| if (terminal.tombstone.state == .ended) return true;
        if (tab.remote_notice) |notice| if (notice.snapshot) |snapshot| switch (snapshot.state) {
            .cancelled, .failed, .exited, .disconnected, .retry_failed => return true,
            else => {},
        };
        if (tab.content_owner == .session) {
            const application = if (self.transfer_host) |transfer| transfer.application else if (self.ai) |ai| ai.application_host orelse return false else return false;
            if (application.sessions.queryState(tab.content_owner.session)) |state| {
                if (state.lifecycle == .failed or state.lifecycle == .ended) return true;
            }
        }
        return false;
    }

    pub fn targetReadOnly(self: *Self, index: ?usize) bool {
        if (self.isLocalTarget()) return self.localTargetReadonly(index);
        return self.targetSessionEnded(index);
    }

    pub fn localTargetReadonly(self: *Self, index: ?usize) bool {
        if (!self.isLocalTarget()) return false;
        const workspace = self.workspace orelse return true;
        const selected = index orelse return true;
        if (selected >= workspace.tabs.items.len) return true;
        const tab = workspace.tabs.items[selected];
        if (self.using_capture or self.state.open != null) {
            if (self.captured_owner) |owner| if (!tab.content_owner.eql(owner)) return true;
        }
        const terminal = if (tab.terminal) |*term| term else return true;
        return switch (tab.content_owner) {
            .session => |handle| if (terminal.terminalSnapshot(handle)) |snapshot| snapshot.read_only else true,
            else => true,
        };
    }

    /// Terminal-area right click pastes; dragging copies on release.
    /// The full context menu remains on middle click.
    pub fn smartRightClick(self: *Self) void {
        if (self.activeTerminal() != null) self.runAction(.paste);
    }

    pub fn activeTerminal(self: *Self) ?*TerminalViewNode {
        const workspace = self.workspace orelse return null;
        const index = if (self.using_capture or self.state.open != null) blk: {
            const id = self.captured_tab orelse return null;
            const found = workspace.tabIndexById(id) orelse return null;
            if (self.captured_owner) |owner| if (!workspace.tabs.items[found].content_owner.eql(owner)) return null;
            break :blk found;
        } else workspace.active_tab orelse return null;
        if (index >= workspace.tabs.items.len) return null;
        return if (workspace.tabs.items[index].terminal) |*terminal| terminal else null;
    }

    pub fn terminalIntent(self: *Self, index: usize) ?Deps.AiHost.TerminalIntent {
        const workspace = self.workspace orelse return null;
        if (index >= workspace.tabs.items.len) return null;
        const tab = workspace.tabs.items[index];
        if (tab.closing or tab.content_owner != .session or tab.terminal == null) return null;
        const terminal = &tab.terminal.?;
        const surface = terminal.terminal_surface;
        if (surface) |current| if (!current.owner.eql(tab.content_owner.session)) return null;
        if (surface == null and (terminal.worker == null or terminal.history.selected != null)) return null;
        var owner: ai_attachments.Owner = .{ .session = @backingInt(tab.content_owner.session.session_id) };
        var intent: Deps.AiHost.TerminalIntent = .{ .tab = tab.tab_id, .source = tab.content_owner.session, .assistant_owner = owner, .selection = if (surface) |current| current.selection else null };
        if (surface == null) {
            const range = terminal.selection.normalized() orelse return null;
            const worker = terminal.worker.?;
            _ = worker.notificationSnapshot(tab.content_owner.session) catch return null;
            intent.legacy_selection = .{ .range = range, .source_version = terminal.selectionSourceVersion() };
        }
        if (workspace.active_group_view != null) {
            const ai = self.ai orelse return null;
            const current = ai.currentScope() orelse return null;
            _ = current.validate(&.{@backingInt(tab.content_owner.session.session_id)}) catch return null;
            owner = current.owner;
            for (current.members.slice()) |member_id| {
                const member = ai.tabForSession(member_id) orelse return null;
                if (member.closing or member.content_owner != .session) return null;
                intent.members[intent.member_count] = member.content_owner.session;
                intent.member_count += 1;
            }
        }
        intent.assistant_owner = owner;
        return intent;
    }

    pub fn activeHasSelection(self: *Self) bool {
        const terminal = self.activeTerminal() orelse return false;
        return terminal.hasSelection();
    }

    /// Rebuilds the visible menu rows for the open kind from context_menus
    /// data: label + shortcut hint + danger color + selected-row highlight.
    /// Called on show; keyboard moves update the row style signals in place.
    pub fn render(self: *Self) !void {
        const kind = self.state.open orelse return;
        if (self.render_revision == std.math.maxInt(u64)) return error.RevisionExhausted;
        if (self.row_scope) |old_scope| old_scope.dispose();
        self.row_scope = null;
        for (self.rows.items) |row| {
            self.cx.detachChild(self.panel, row);
            self.cx.destroyDetached(row);
        }
        self.rows.clearRetainingCapacity();
        self.item_rows.clearRetainingCapacity();
        self.render_revision += 1;
        const scope = try self.scope.childScope();
        self.row_scope = scope;
        try scope.onCleanup(Self, self, rowScopeEnded);
        const c = app_theme.current();
        if (self.chrome) |chrome| chrome.setBackground(c.overlay);
        const context = self.state.context;
        const host_asset_menu = kind == .host_asset;
        const remote_terminal = kind == .terminal and !context.local_session;
        if (remote_terminal) {
            const header = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 30 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 8, .right = 6 }, .margin = .{ .bottom = 5 }, .flex_shrink = 0 }, .{});
            try header.appendChild(self.allocator, try ui.iconTint(self.cx, ui.icons.terminal, c.accent, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 }));
            const title = try ui.text(self.cx, "终端操作", .{ .font_size = 13, .font_weight = 700, .line_height = 20.0 / 13.0, .color = c.fg_1, .selectable = false });
            title.setStyleInline(self.allocator, .{ .width = .fill(), .flex = 1 });
            try header.appendChild(self.allocator, title);
            const close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .a11y_label = "关闭终端操作", .on_click = self.cx.on(Self, self, Self.hide) }).mount(scope, self.cx);
            close.setStyleInline(self.allocator, .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .border = .{ .radius = 7, .width = 0, .color = ui.Color.TRANSPARENT } });
            try header.appendChild(self.allocator, close);
            _ = try @import("../ui/control_hint.zig").attach(self.cx, scope, close, "关闭终端操作", .{});
            try self.panel.appendChild(self.allocator, header);
            try self.rows.append(self.allocator, header);
        }
        if (host_asset_menu) {
            const name = if (self.captured_asset) |owner| if (self.workspace) |workspace| blk: {
                const host = workspace.registry.get(owner) catch break :blk "主机";
                break :blk host.name;
            } else "主机" else "主机";
            const title = try std.fmt.allocPrint(self.allocator, "主机 · {s}", .{name});
            defer self.allocator.free(title);
            const header = try ui.text(self.cx, title, .{ .font_size = 11, .font_weight = 500, .line_height = 18.0 / 11.0, .color = c.fg_2, .text_overflow = .ellipsis, .selectable = false });
            header.setStyleInline(self.allocator, .{ .width = .fill(), .height = .{ .px = 18 }, .margin = .{ .left = 10, .right = 10, .bottom = 7 }, .flex_shrink = 0 });
            try self.panel.appendChild(self.allocator, header);
            try self.rows.append(self.allocator, header);
        }
        const asset_pinned = if (self.captured_asset) |owner| if (self.workspace) |workspace| blk: {
            const host = workspace.registry.get(owner) catch break :blk false;
            break :blk host.pinned;
        } else false else false;
        var separator_pending = false;
        for (@import("../ui/context_menus.zig").items(kind, context), 0..) |item, item_index| {
            separator_pending = separator_pending or item.separator_before;
            if (!@import("../ui/context_menus.zig").isVisible(item.action, context)) continue;
            const item_label = if (item.action == .pin_host and asset_pinned) "取消置顶" else item.label;
            if (separator_pending and self.item_rows.items.len != 0) {
                const line = try ui.boxStyled(self.cx, @import("../ui/context_menu_styles.zig").separator, .{});
                try self.panel.appendChild(self.allocator, line);
                try self.rows.append(self.allocator, line);
            }
            separator_pending = false;
            const enabled = @import("../ui/context_menus.zig").isEnabled(item.action, context);
            const selected = enabled and self.state.selected_index == item_index;
            const base = try scope.createSignal(ui.BoxStyle, menuRowStyle(selected));
            const item_click = try self.allocator.create(ItemClick);
            item_click.* = .{ .host = self, .item_index = item_index, .revision = self.render_revision };
            try scope.onCleanup(ItemClick, item_click, ItemClick.cleanup);
            const row = try ui.widgets.Button(.{
                .variant = .ghost,
                .a11y_label = item_label,
                .disabled = !enabled,
                .base_style = base,
                .hover_style = ui.BoxStyle{ .background = c.hover },
                .on_click = self.cx.on(ItemClick, item_click, ItemClick.activate),
                .on_event = onItemEvent,
                .event_context = @as(?*anyopaque, item_click),
            }).mount(scope, self.cx);
            row.setStyleInline(self.allocator, menuRowStyle(selected));
            // Button owns focus, keyboard activation, disabled and pointer
            // behavior. Native visual children express this menu's fixed slots.
            const content = try ui.box(self.cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } }, .width = .fill(), .height = .fill(), .direction = .row, .align_items = .center, .gap = 9, .padding = .{ .left = 7, .right = 10 } }, .{});
            row.meta.ownership.meta.test_id = try std.fmt.bufPrint(&item_click.test_id, "context.menu.{s}", .{@tagName(item.action)});
            if (row.behavior.interaction.a11y) |*a11y| a11y.role = .menuitem;
            const host_icon: ?[]const u8 = if (host_asset_menu) switch (item.action) {
                .new_tab => "terminal",
                .edit_host => "sliders-horizontal",
                .move_group => "folder-input",
                else => null,
            } else null;
            const icon = ui.icons.get(host_icon orelse item.icon) orelse ui.icons.get(menuIconName(item.action)) orelse ui.icons.terminal;
            const ink = if (!enabled) c.fg_3 else if (item.danger) c.danger_ink else c.fg_1;
            try content.appendChild(self.allocator, try ui.iconTint(self.cx, icon, if (!enabled or item.danger) ink else c.fg_2, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
            const label = try ui.text(self.cx, item_label, .{ .font_size = 12, .line_height = 1.5, .color = ink, .text_overflow = .ellipsis, .selectable = false });
            label.setStyleInline(self.allocator, .{ .flex_shrink = 1, .width = .{ .grow = .{ .min = 0 } } });
            try content.appendChild(self.allocator, label);
            if (item.shortcut) |hint| {
                const key = try ui.text(self.cx, hint, .{ .font_size = 11, .color = if (enabled) c.fg_2 else c.fg_3, .selectable = false });
                key.style.flex_shrink = 0;
                try content.appendChild(self.allocator, key);
            }
            try row.appendChild(self.allocator, content);
            const mounted_row = row;
            try self.panel.appendChild(self.allocator, mounted_row);
            try self.rows.append(self.allocator, mounted_row);
            try self.item_rows.append(self.allocator, .{ .node = row, .item_index = item_index, .enabled = enabled, .style = base });
        }
        self.panel.markLayoutDirty();
    }

    pub fn menuRowStyle(selected: bool) ui.BoxStyle {
        const c = app_theme.current();
        return .{ .width = .fill(), .height = .{ .px = 28 }, .margin = ui.Padding.symmetric(1, 0), .direction = .row, .align_items = .center, .justify = .start, .gap = 8, .padding = .{}, .background = if (selected) app_theme.popupSelection() else ui.Color.TRANSPARENT, .border = .{ .width = 0, .color = c.border, .radius = 6 }, .flex_shrink = 0 };
    }
    pub fn menuIconName(action: @import("../ui/context_menus.zig").Action) []const u8 {
        return switch (action) {
            .command_history => "list-restart",
            .copy, .clone_host, .clone_session => "copy",
            .paste => "clipboard",
            .ask_ai => "sparkles",
            .toggle_block_selection => "text-select",
            .toggle_timestamp, .history => "history",
            .search => "search",
            .export_selection, .export_session, .download_file => "download",
            .upload_file => "upload",
            .new_tab => "plus",
            .reuse_connection => "copy",
            .new_window => "app-window",
            .move_to_new_window => "app-window",
            .move_to_other_window => "arrow-up-right",
            .start_background_socks, .manage_background_socks => "plug-zap",
            .edit_host => "settings",
            .export_host_config => "clipboard-copy",
            .save_host => "save",
            .pin_host => "pin",
            .move_group => "folder",
            .delete_host => "trash-2",
            .reconnect => "refresh-cw",
            .close_session => "power",
            .join_session_group, .open_in_current_group, .duplicate_into_group => "group",
            .rename_tab => "pencil",
            .tab_color => "palette",
            .view_jump_chain => "network",
            .open_theme => "palette",
            .close_others => "x",
        };
    }
    pub fn rowScopeEnded(self: *Self) void {
        self.row_scope = null;
    }

    /// Keyboard navigation only updates existing widget styles. It never
    /// destroys the button whose event is currently being dispatched.
    pub fn refreshSelectionVisual(self: *Self) void {
        for (self.item_rows.items) |row| {
            const style = menuRowStyle(row.enabled and row.item_index == self.state.selected_index);
            row.style.set(style);
            row.node.setStyleInline(self.allocator, style);
        }
        self.cx.requestRedraw();
    }

    /// 克隆主机：arena 追加「name 副本」，写回 hosts.toml，重建侧栏。
    pub fn cloneHostPersist(self: *Self, host_index: usize) !void {
        const workspace = self.workspace orelse return;
        if (host_index >= workspace.registry.hosts.len) return error.InvalidHost;
        const host = workspace.registry.hosts[host_index];
        const name = try std.fmt.allocPrint(self.allocator, "{s}-副本", .{host.name});
        defer self.allocator.free(name);
        _ = try workspace.applyAssetAction(.{ .clone = .{ .owner = self.captured_asset orelse host.owner(), .name = name } });
    }

    pub fn pinHostPersist(self: *Self, host_index: usize) !void {
        const workspace = self.workspace orelse return;
        if (host_index >= workspace.registry.hosts.len) return error.InvalidHost;
        const host = workspace.registry.hosts[host_index];
        _ = try workspace.applyAssetAction(.{ .pin = .{ .owner = self.captured_asset orelse host.owner(), .pinned = !host.pinned } });
    }

    pub fn showAssetAction(self: *Self, mode: @import("../ui/asset_action_view.zig").Mode, host_index: usize) !void {
        const workspace = self.workspace orelse return error.MissingWorkspace;
        const view = self.asset_action_view orelse return error.ViewUnavailable;
        if (host_index >= workspace.registry.hosts.len) return error.InvalidHost;
        const owner = self.captured_asset orelse workspace.registry.hosts[host_index].owner();
        const host = try workspace.registry.get(owner);
        const group_index = if (host.asset_group_id) |id| workspace.registry.groupIndex(id) else null;
        const Group = @import("../ui/asset_action_view.zig").Group;
        const groups = try self.allocator.alloc(Group, workspace.registry.groups.len);
        defer self.allocator.free(groups);
        for (workspace.registry.groups, groups) |group, *destination| destination.* = .{ .reference = .{ .id = group.group_id, .revision = group.revision }, .name = group.name, .host_count = group.ordered_connection_ids.len };
        const endpoint = try workspace.assetActionEndpoint(self.allocator, host);
        defer self.allocator.free(endpoint);
        const open_sessions = workspace.connectionTabs(owner.id).count;
        try view.retheme();
        self.asset_action_colors = app_theme.current();
        try view.show(.{ .mode = mode, .owner = owner, .name = host.name, .endpoint = endpoint, .source_group = if (group_index) |index| .{ .id = workspace.registry.groups[index].group_id, .revision = workspace.registry.groups[index].revision } else null, .source_group_name = if (group_index) |index| workspace.registry.groups[index].name else "未分组", .groups = groups, .open_sessions = open_sessions });
    }

    pub fn assetActionAnchor(raw: *anyopaque, owner: @import("../host/identity.zig").AssetOwner) ?ui.ComputedRect {
        const self: *Self = @ptrCast(@alignCast(raw));
        const workspace = self.workspace orelse return null;
        const index = workspace.registry.indexOf(owner.id) orelse return null;
        for (workspace.host_rows.items) |row| if (row.host_index == index) return row.node.globalRect();
        return null;
    }
    pub fn assetActionClosed(raw: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        const workspace = self.workspace orelse return;
        if (self.asset_action_view) |view| if (view.source) |source| {
            if (workspace.registry.indexOf(source.value.owner.id)) |index| for (workspace.host_rows.items) |row| {
                if (row.host_index == index) {
                    self.cx.setFocus(row.view.menu_trigger);
                    return;
                }
            };
        };
        if (workspace.sidebar_chrome) |sidebar| sidebar.focusSearchFallback();
    }
    pub fn assetActionCompleted(raw: *anyopaque, mode: @import("../ui/asset_action_view.zig").Mode) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        if (self.workspace) |workspace| {
            workspace.status(if (mode == .delete) "主机配置已删除" else "主机已移动");
            if (workspace.sidebar_chrome) |sidebar| sidebar.focusSearchFallback();
        }
    }
    pub fn submitAssetAction(raw: *anyopaque, request: @import("../config/asset_actions.zig").Request) !@import("../config/asset_actions.zig").Result {
        const self: *Self = @ptrCast(@alignCast(raw));
        const workspace = self.workspace orelse return error.MissingWorkspace;
        return workspace.applyAssetAction(request);
    }

    pub fn viewAssetGroup(raw: *anyopaque, group_id: ?@import("../host/identity.zig").AssetGroupId) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        const workspace = self.workspace orelse return;
        if (group_id) |id| if (workspace.registry.groupIndex(id) == null) {
            workspace.status("目标分组已不存在");
            return;
        };
        for (workspace.registry.hosts, 0..) |host, index| if (host.asset_group_id == group_id) {
            workspace.selected_host = index;
            if (self.sidebar_search_value) |value| value.set("");
            workspace.setSearch("");
            for (workspace.host_rows.items) |row| if (row.host_index == index) {
                self.cx.setFocus(row.node);
                break;
            };
            return;
        };
        workspace.status("目标分组当前没有主机");
    }

    pub fn viewAssetSessions(raw: *anyopaque, owner: @import("../host/identity.zig").AssetOwner) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        const workspace = self.workspace orelse return;
        if (workspace.connectionTabs(owner.id).first_index) |index| {
            workspace.selectTab(index);
            return;
        }
        workspace.status("该主机的会话已关闭");
    }

    /// Executes a menu action against the active session. Copy/paste are
    /// fully wired; the rest surface their status on the status bar so the
    /// interaction loop is complete even where the feature lands later.
    pub fn runAction(self: *Self, action: @import("../ui/context_menus.zig").Action) void {
        const workspace = self.workspace orelse return;
        if (self.using_capture) {
            if (self.captured_asset) |owner| {
                _ = workspace.registry.get(owner) catch {
                    workspace.status("主机配置已变化，请重新打开菜单");
                    return;
                };
            }
            if (self.captured_host) |id| self.context_host = workspace.hostIndex(id) orelse return;
            if (self.captured_tab) |id| {
                self.context_tab = workspace.tabIndexById(id) orelse return;
                if (self.captured_owner) |owner| if (!workspace.tabs.items[self.context_tab.?].content_owner.eql(owner)) return;
            }
        } else {
            self.context_host = null;
            self.context_tab = workspace.active_tab;
        }
        if (action == .command_history) {
            if (self.context_tab) |index| {
                if (index < workspace.tabs.items.len) workspace.active_tab = index;
            }
            if (self.command_history) |history| history.toggle();
            return;
        }
        const current_capabilities = self.capabilitiesForTab(self.context_tab);
        if (self.using_capture) if (self.state.context.capability_snapshot) |captured| {
            const current = current_capabilities orelse return;
            if (!captured.owner.eql(current.owner) or captured.revision != current.revision) {
                workspace.status("会话能力已变化，请重新打开菜单");
                return;
            }
        };
        const retained_terminal_available = if (self.context_tab) |index|
            index < workspace.tabs.items.len and workspace.tabs.items[index].terminal != null and !workspace.tabs.items[index].closing
        else
            false;
        var action_context: @import("../ui/context_menus.zig").Context = if (self.using_capture) self.state.context else .{
            .has_exportable_node_config = self.exportableTab(self.context_tab),
            .local_session = self.isLocalTarget(),
            .read_only = self.targetReadOnly(self.context_tab),
            .has_selection = self.activeHasSelection(),
            .retained_terminal_available = retained_terminal_available,
            .session_ended = self.targetSessionEnded(self.context_tab),
            .transfer_available = self.transferTargetAvailable(),
            .multi_tabs = workspace.model.tabs.items.len > 1,
            .single_session = workspace.active_group_view == null,
        };
        action_context.capability_snapshot = current_capabilities;
        if (!@import("../ui/context_menus.zig").isVisible(action, action_context) or !@import("../ui/context_menus.zig").isEnabled(action, action_context)) return;
        switch (action) {
            .command_history => unreachable,
            .copy => {
                const terminal = self.activeTerminal() orelse return;
                const text = terminal.copySelectionText(self.cx.allocator) catch |err| {
                    workspace.statusFailure("复制失败：无法读取选区");
                    applog.warn(.ui, "copySelection: {s}", .{@errorName(err)});
                    return;
                } orelse return;
                defer self.cx.allocator.free(text);
                if (text.len == 0) return;
                if (terminal.terminal_surface) |surface| {
                    surface.copySelectionToClipboard(text) catch |err| {
                        surface.showError(err);
                        return;
                    };
                } else if (!terminal.copySelectionToClipboard(self.cx, text)) {
                    workspace.statusFailure("复制失败：剪贴板不可用");
                    return;
                }
                if (self.using_capture) {
                    var anchor = self.anchor;
                    anchor.w = @max(1, anchor.w);
                    anchor.h = @max(1, anchor.h);
                    @import("../ui/notification_presenter.zig").acknowledgeAt(self.cx, anchor, "已复制选中内容") catch {};
                } else workspace.status("已复制选中内容");
            },
            .paste => {
                const terminal = self.activeTerminal() orelse return;
                const buffer = self.cx.allocator.alloc(u8, 1024 * 1024 + 1) catch {
                    workspace.statusFailure("粘贴失败：内存不足");
                    return;
                };
                defer self.cx.allocator.free(buffer);
                const text = ui.platform_services.clipboardGetText(self.cx.system_sdk, buffer) orelse {
                    workspace.status("剪贴板为空");
                    return;
                };
                terminal.requestPaste(text) catch |err| {
                    workspace.statusFailure(@errorName(err));
                    return;
                };
            },
            .upload_file, .download_file => {
                if (!self.transferTargetAvailable()) return;
                const index = self.context_tab orelse return;
                const owner = workspace.tabs.items[index].content_owner.session;
                const transfer = self.transfer_host orelse return;
                transfer.showSessionTransfer(owner, if (action == .download_file) .download else .upload, null);
            },
            .search => if (self.activeTerminal()) |terminal| terminal.openSearch(),
            .history => {
                if (self.context_host) |host_index| {
                    if (host_index >= workspace.registry.hosts.len) return;
                    if (self.history_host) |history| {
                        history.show(workspace.registry.hosts[host_index].name, .{ .saved_connection = @backingInt((self.captured_asset orelse return).id) }) catch |err| {
                            workspace.statusFailure(@errorName(err));
                        };
                    }
                } else {
                    const terminal = self.activeTerminal() orelse return;
                    if (!terminal.openHistory()) workspace.status("暂无可回溯的终端历史");
                }
            },
            .toggle_timestamp => {
                const terminal = self.activeTerminal() orelse return;
                const enabled = terminal.toggleTimestampGutter();
                workspace.status(if (enabled) "时间戳侧栏已开启" else "时间戳侧栏已关闭");
            },
            .toggle_block_selection => {
                if (self.isLocalTarget()) {
                    workspace.status("按住 ⌥ 并拖动以进行矩形选择");
                    return;
                }
                const terminal = self.activeTerminal() orelse return;
                const enabled = terminal.toggleBlockSelection();
                workspace.status(if (enabled) "矩形块选模式已开启" else "矩形块选模式已关闭");
            },
            .export_selection => {
                const terminal = self.activeTerminal() orelse return;
                terminal.exportText(self.cx, .selection) catch |err| workspace.statusFailure(@errorName(err));
            },
            .ask_ai => if (self.ai) |ai| {
                const intent = if (self.using_capture) self.captured_terminal_intent else if (self.context_tab) |index| self.terminalIntent(index) else null;
                ai.openTerminalSelection(intent orelse {
                    workspace.status("终端选区来源不可用，请重新选择后打开菜单");
                    return;
                }) catch |err| workspace.statusFailure(@errorName(err));
            },
            .reconnect => {
                const tab_index = self.context_tab orelse workspace.active_tab orelse return;
                workspace.reconnectTab(tab_index) catch |err| workspace.statusFailure(@errorName(err));
            },
            // ── Host asset actions (sidebar right-click) ──────────────
            .start_background_socks => {
                const background = self.background_socks orelse return;
                background.requestStart(self.captured_host orelse return, self.captured_asset orelse return) catch |err| workspace.statusFailure(@errorName(err));
            },
            .manage_background_socks => {
                const background = self.background_socks orelse return;
                background.showAsset(self.captured_asset orelse return, self.anchor);
            },
            .new_tab => {
                if (self.context_tab) |tab| {
                    workspace.newSessionFromTab(tab) catch |err| workspace.statusFailure(@errorName(err));
                } else if (self.context_host) |host| {
                    workspace.newSession(host) catch |err| workspace.statusFailure(@errorName(err));
                }
            },
            .open_in_current_group => {
                const host = self.context_host orelse return;
                const target = self.captured_group_target orelse return;
                workspace.openHostInGroup(host, target) catch |err| workspace.statusFailure(@errorName(err));
            },
            .duplicate_into_group => {
                const index = self.context_tab orelse return;
                workspace.duplicateSessionIntoGroup(index) catch |err| workspace.statusFailure(@errorName(err));
            },
            .reuse_connection => {
                if (self.context_tab) |tab| workspace.reuseSessionFromTab(tab) catch |err| workspace.statusFailure(@errorName(err));
            },
            .new_window => {
                const process = Deps.processState().windows orelse return;
                const source = if (self.transfer_host) |transfer| transfer.application else return;
                if (self.context_tab) |index| {
                    process.queueTab(source, workspace.tabs.items[index].id) catch |err| workspace.statusFailure(@errorName(err));
                    return;
                }
                const asset = self.captured_asset orelse return;
                _ = workspace.registry.get(asset) catch {
                    workspace.status("主机配置已更改，请重新打开菜单");
                    return;
                };
                process.queue(source, self.captured_host orelse return) catch |err| workspace.statusFailure(@errorName(err));
            },
            .move_to_new_window => {
                const process = Deps.processState().windows orelse return;
                const source = if (self.transfer_host) |transfer| transfer.application else return;
                const index = self.context_tab orelse return;
                if (index >= workspace.tabs.items.len) return;
                process.queueMoveTabToNewWindow(source, workspace.tabs.items[index].tab_id) catch |err| workspace.statusFailure(@errorName(err));
            },
            .move_to_other_window => {
                const process = Deps.processState().windows orelse return;
                const source = if (self.transfer_host) |transfer| transfer.application else return;
                const index = self.context_tab orelse return;
                if (index >= workspace.tabs.items.len) return;
                process.queueMoveTabToNextWindow(source, workspace.tabs.items[index].tab_id) catch |err| workspace.statusFailure(@errorName(err));
            },
            .clone_host => {
                const host_index = self.context_host orelse return;
                self.cloneHostPersist(host_index) catch |err| {
                    applog.warn(.ui, "clone host failed: {s}", .{@errorName(err)});
                    workspace.statusFailure("克隆主机失败");
                };
            },
            .edit_host => {
                const host_index = self.context_host orelse if (self.context_tab) |tab| blk: {
                    const asset = workspace.savedConnectionForTab(tab) orelse return;
                    break :blk workspace.registry.indexOf(asset.id) orelse return;
                } else return;
                const host = self.wizard_host orelse return;
                if (host_index >= workspace.registry.hosts.len) return;
                Deps.WizardHost.openCapturedAsset(host, workspace.registry.hosts[host_index].owner()) catch |err| {
                    applog.warn(.ui, "open host editor: {s}", .{@errorName(err)});
                    workspace.statusFailure(@import("../ui/feedback_message.zig").knownMessage(@errorName(err)) orelse "无法打开主机配置。请从侧栏重新打开后重试。");
                    return;
                };
                if (self.context_tab) |index| Deps.scopeWizardToTab(workspace, host.wizard, index);
                self.edit_host_index = host_index;
            },
            .export_host_config => {
                const text = self.exportNodeConfigText() catch |err| {
                    workspace.statusFailure(@import("../ui/feedback_message.zig").knownMessage(@errorName(err)) orelse "导出节点配置失败");
                    return;
                };
                defer {
                    std.crypto.secureZero(u8, text);
                    self.allocator.free(text);
                }
                if (!ui.platform_services.clipboardSetText(self.cx.system_sdk, text)) {
                    workspace.statusFailure("复制失败：剪贴板不可用");
                    return;
                }
                if (self.using_capture) {
                    var anchor = self.anchor;
                    anchor.w = @max(1, anchor.w);
                    anchor.h = @max(1, anchor.h);
                    @import("../ui/notification_presenter.zig").acknowledgeAt(self.cx, anchor, "已复制节点配置") catch {};
                } else workspace.status("已复制节点配置");
            },
            .save_host => {
                const index = self.context_tab orelse return;
                const source = self.unsavedConnectionForTab(index) orelse return;
                const host = self.wizard_host orelse return;
                var arena: std.heap.ArenaAllocator = .init(self.allocator);
                defer arena.deinit();
                const value = switch (source) {
                    .remote => |remote| @import("../config/connection_envelope.zig").fromTemporaryHost(arena.allocator(), remote) catch |err| {
                        workspace.statusFailure(@errorName(err));
                        return;
                    },
                    .plugin => |value| value,
                };
                Deps.WizardHost.openConnectionDraft(host, value) catch |err| {
                    workspace.statusFailure(@errorName(err));
                    return;
                };
                Deps.scopeWizardToTab(workspace, host.wizard, index);
            },
            .pin_host => {
                const host_index = self.context_host orelse return;
                self.pinHostPersist(host_index) catch |err| {
                    applog.warn(.ui, "pin host failed: {s}", .{@errorName(err)});
                    workspace.statusFailure("置顶失败");
                };
            },
            .move_group => {
                const host_index = self.context_host orelse return;
                self.showAssetAction(.move, host_index) catch |err| workspace.statusFailure(@errorName(err));
            },
            .delete_host => {
                const host_index = self.context_host orelse return;
                self.showAssetAction(.delete, host_index) catch |err| workspace.statusFailure(@errorName(err));
            },
            // ── Tab actions (tab strip right-click) ───────────────────
            .tab_color => {
                const index = self.context_tab orelse return;
                if (index >= workspace.tabs.items.len) return;
                workspace.showTabColor(workspace.tabs.items[index].tab_id);
            },
            .join_session_group => {
                workspace.showGroupPicker(self.context_tab orelse return) catch |err| workspace.statusFailure(@errorName(err));
            },
            .rename_tab => {
                const tab_index = self.context_tab orelse return;
                if (tab_index >= workspace.tabs.items.len) return;
                workspace.beginRenameTab(workspace.tabs.items[tab_index].id) catch |err| workspace.statusFailure(@errorName(err));
                self.hide();
                self.state.dismiss();
            },
            .clone_session => {
                const tab_index = self.context_tab orelse return;
                if (tab_index >= workspace.tabs.items.len) return;
                workspace.duplicateSessionFromTab(tab_index) catch |err| {
                    workspace.statusFailure(@errorName(err));
                };
            },
            .view_jump_chain => {
                const tab_index = self.context_tab orelse return;
                const details = self.connection_details_host orelse return;
                details.showForTab(tab_index);
            },
            .open_theme => {
                if (self.global_theme) |show_theme| {
                    show_theme(self.global_theme_context orelse return);
                } else if (self.settings) |settings| {
                    if (!settings.open) settings.toggle();
                    settings.selectPage(@import("../config/settings_pages.zig").themes_index);
                }
            },
            .export_session => {
                const Export = @import("../ui/session_export.zig");
                const tab_index = self.context_tab orelse workspace.active_tab orelse return;
                if (tab_index >= workspace.tabs.items.len) return;
                const source_tab = workspace.tabs.items[tab_index];
                const runtime = source_tab.runtime;
                const archived_document = source_tab.archive_document;
                const local_service = if (source_tab.local) blk: {
                    const terminal_view = source_tab.terminal orelse break :blk null;
                    const surface = terminal_view.terminal_surface orelse break :blk null;
                    break :blk @as(?@import("../host/terminal_service.zig").Service, surface.service);
                } else null;
                if (runtime == null and local_service == null and archived_document == null) {
                    workspace.status("会话尚未连接");
                    return;
                }
                const capture: Export.SessionCapture = .{ .tab_id = source_tab.tab_id, .owner = source_tab.content_owner };
                const format = Export.Format.parse(workspace.app_config.log.export_format) catch |err| {
                    workspace.statusFailure(@errorName(err));
                    return;
                };
                if (self.export_picker != null) return;
                const filename = format.defaultFilename();
                const sheet = FileSheet.begin(self.cx, .{ .kind = .save, .title = filename, .initial = filename }) catch |err| {
                    workspace.statusFailure(@errorName(err));
                    return;
                };
                self.export_picker = .{ .sheet = sheet, .capture = capture, .format = format, .runtime = runtime, .archive = archived_document, .local_service = local_service };
                self.cx.requestRedraw();
            },
            .close_others => {
                const tab_index = self.context_tab orelse return;
                workspace.requestCloseOthers(tab_index);
            },
            .close_session => {
                const tab_index = self.context_tab orelse workspace.active_tab orelse return;
                if (tab_index < workspace.tabs.items.len) workspace.requestCloseTab(tab_index);
            },
        }
    }

    pub fn runCapturedAction(self: *Self, action: @import("../ui/context_menus.zig").Action) void {
        self.using_capture = true;
        defer self.using_capture = false;
        self.runAction(action);
    }

    /// Each rendered set owns its callbacks. The revision prevents delayed
    /// accessibility/pointer activation from targeting a newer menu capture.
    pub const ItemClick = struct {
        host: *Self,
        item_index: usize,
        revision: u64,
        test_id: [64]u8 = undefined,
        pub fn activate(self: *ItemClick) void {
            if (self.revision != self.host.render_revision or self.host.state.open == null) return;
            self.host.state.selected_index = self.item_index;
            if (self.host.state.handle(.enter)) |action| {
                self.host.hide();
                self.host.runCapturedAction(action);
            }
        }
        pub fn cleanup(self: *ItemClick) void {
            self.host.allocator.destroy(self);
        }
    };

    pub fn onItemEvent(event: ui.events.Event, context: ?*anyopaque) ui.events.EventResult {
        const item: *ItemClick = @ptrCast(@alignCast(context orelse return .ignored));
        if (item.revision != item.host.render_revision or item.host.state.open == null) return .ignored;
        if (event == .mouse_enter) {
            item.host.state.selected_index = item.item_index;
            item.host.refreshSelectionVisual();
        }
        return .ignored;
    }

    pub fn onEvent(event: ui.events.Event, context: ?*anyopaque) ui.events.EventResult {
        const self: *Self = @ptrCast(@alignCast(context orelse return .ignored));
        switch (event) {
            .mouse_down => |mouse| if (mouse.button == .right) {
                self.show(.terminal_right_click);
                return .handled;
            } else if (mouse.button == .middle) {
                self.show(.terminal_middle_click);
                return .handled;
            },
            .key_down => |key| if (self.state.open != null) switch (key.key) {
                .up => {
                    _ = self.state.handle(.up);
                    self.refreshSelectionVisual();
                    return .handled;
                },
                .down => {
                    _ = self.state.handle(.down);
                    self.refreshSelectionVisual();
                    return .handled;
                },
                .@"return" => {
                    if (self.state.handle(.enter)) |action| {
                        self.hide();
                        self.runCapturedAction(action);
                    }
                    return .handled;
                },
                .escape => {
                    _ = self.state.handle(.escape);
                    self.hide();
                    return .handled;
                },
                else => {},
            },
            else => {},
        }
        return .ignored;
    }

    pub fn pollExportPicker(self: *Self) void {
        const picker = self.export_picker orelse return;
        const count = picker.sheet.count() orelse {
            self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
            return;
        };
        self.export_picker = null;
        defer picker.sheet.deinit();
        if (count == 0) return;
        const workspace = self.workspace orelse return;
        var buffer: [4096]u8 = undefined;
        const destination = picker.sheet.path(0, &buffer) catch |err| {
            workspace.statusFailure(@errorName(err));
            return;
        };
        const current_index = workspace.tabIndexById(picker.capture.tab_id) orelse return;
        const current_tab = workspace.tabs.items[current_index];
        if (!picker.capture.matches(current_tab.tab_id, current_tab.content_owner) or current_tab.runtime != picker.runtime or current_tab.archive_document != picker.archive or current_tab.closing) {
            workspace.status("StaleExportOwner");
            return;
        }
        const Jobs = @import("../ui/session_export_jobs.zig");
        const manager = Jobs.Manager.forCx(self.cx) orelse return;
        if (manager.job != null) {
            workspace.status("日志正在导出中");
            return;
        }
        const source: Jobs.Source = if (picker.archive) |document| blk: {
            const history = self.history_host orelse return;
            break :blk .{ .archive_record = Jobs.ArchiveRecord.capture(std.heap.c_allocator, history.archive, document.record.descriptor.archive_key, document.record.descriptor.manifest_revision) catch |err| {
                workspace.statusFailure(@errorName(err));
                return;
            } };
        } else if (picker.local_service) |service| blk: {
            const surface = (current_tab.terminal orelse return).terminal_surface orelse return;
            if (!surface.service.binding.eql(service.binding)) return;
            break :blk .{ .live = service.recordingLease() catch |err| {
                workspace.statusFailure(@errorName(err));
                return;
            } };
        } else if (picker.runtime) |current| blk: {
            if (current.torn_down) return;
            break :blk .{ .frozen = current.captureExport(std.heap.c_allocator) catch |err| {
                workspace.statusFailure(@errorName(err));
                return;
            } };
        } else return;
        manager.start(source, picker.format, destination) catch |err| workspace.statusFailure(@errorName(err));
    }

    pub fn cleanup(self: *Self) void {
        if (self.export_picker) |picker| picker.sheet.deinit();
        // The parent already disposed Popover and row child scopes.
        self.row_scope = null;
        self.item_rows.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

}
