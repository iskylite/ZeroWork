//! Per-window notification hook extracted from `src/main.zig`.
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

pub fn NotificationWindowModule(comptime Deps: type) type {
    return struct {
pub const NotificationWindowHook = struct {
    host: *NotificationHost,
    cx: *ui.Cx,
    workspace: *ws.Workspace,
    settings: *Deps.SettingsHost,
    nav: *Deps.AppNavHost,
    transfer: *Deps.TransferHost,
    id: @import("../host/notification_host.zig").WindowId,
    was_active: bool = false,
    history_revision: u64 = 0,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, host: *NotificationHost, workspace: *ws.Workspace, settings: *Deps.SettingsHost, nav: *Deps.AppNavHost, transfer: *Deps.TransferHost) !*NotificationWindowHook {
        const self = try cx.allocator.create(NotificationWindowHook);
        self.* = .{ .host = host, .cx = cx, .workspace = workspace, .settings = settings, .nav = nav, .transfer = transfer, .id = undefined };
        self.id = host.registerWindow(.{ .context = self, .owns = owns, .activate = activate, .activate_ai = activateAi, .prepare_activity = prepareActivity, .tab_presentation = tabPresentation, .feedback = feedback, .operation_action = operationAction, .open_content = openNotesContent, .owner_name = ownerName, .result_presented = resultPresented, .transfer_presented = transferPresented, .maintenance = maintain }) catch |err| {
            cx.allocator.destroy(self);
            return err;
        };
        scope.onCleanup(NotificationWindowHook, self, cleanup) catch |err| {
            host.removeWindow(self.id);
            cx.allocator.destroy(self);
            return err;
        };
        if (nav.notification_anchor) |trigger| {
            const notifications_view = try @import("../ui/notification_history.zig").View.mount(cx, scope, host, trigger);
            if (nav.mist) |chrome| chrome.own(notifications_view.open);
        }
        workspace.status_feedback = .{ .context = self, .publish = publishStatus, .notes_save = notesSaveFeedback };
        if (nav.application_host) |application| application.file_failure = .{ .context = self, .publish = publishFileFailure };
        try cx.addAfterLayoutHook(self, run);
        return self;
    }
    pub fn painted(node: *ui.Node) bool {
        if (node.globalRect().w <= 0 or node.globalRect().h <= 0) return false;
        var ancestor: ?*ui.Node = node;
        while (ancestor) |value| : (ancestor = value.parent) {
            if (value.style.display == .none or value.isPaintSkipped()) return false;
        }
        return true;
    }
    pub fn aiCardPainted(ai: *const Deps.AiHost) bool {
        if (ai.docked and !ai.dock_maximized) {
            return if (ai.card_box) |card| painted(card) else false;
        }
        return painted(ai.card_box orelse ai.panel);
    }
    fn rectCovers(cover: ui.ComputedRect, target: ui.ComputedRect) bool {
        if (target.w <= 0 or target.h <= 0 or cover.w <= 0 or cover.h <= 0) return false;
        const eps: f32 = 1.0;
        return cover.x <= target.x + eps and
            cover.y <= target.y + eps and
            cover.x + cover.w >= target.x + target.w - eps and
            cover.y + cover.h >= target.y + target.h - eps;
    }
    pub fn aiCoversNode(self: *const NotificationWindowHook, target: *ui.Node) bool {
        const ai = self.nav.ai orelse return false;
        if (!ai.controller.model.visible or !ai.controller.model.expanded) return false;
        if (ai.docked and !ai.dock_maximized) return false;
        const card = ai.card_box orelse ai.panel;
        if (!painted(card)) return false;
        return rectCovers(card.globalRect(), target.globalRect());
    }
    fn nodePaintedInTree(self: *const NotificationWindowHook, node: *ui.Node) bool {
        if (!painted(node)) return false;
        const root = self.cx.root orelse self.workspace.terminal_area;
        return node == root or node.isDescendantOf(root);
    }
    fn tabVisible(self: *const NotificationWindowHook, tab: *const ws.SessionTab, index: usize) bool {
        if (!self.cx.window_active or self.settings.open) return false;
        const displayed = if (self.workspace.active_group_view != null)
            self.nodePaintedInTree(tab.root)
        else
            self.workspace.active_tab == index and self.nodePaintedInTree(tab.root);
        if (!displayed) return false;
        return !self.aiCoversNode(tab.root);
    }
    pub fn tabPresentation(raw: *anyopaque, owner: @import("../host/identity.zig").ContentOwner) ?@import("../host/tab_presentation.zig").Presentation {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (self.workspace.shutting_down) return null;
        return self.workspace.tabPresentation(owner);
    }
    pub fn ownerName(raw: *anyopaque, owner: @import("../host/identity.zig").ContentOwner) []const u8 {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        for (self.workspace.tabs.items) |tab| if (tab.content_owner.eql(owner)) return tab.titleSlice();
        if (owner == .group) if (self.nav.ai) |ai| if (ai.roster) |roster| {
            for (roster.groups.items) |group| if (group.id == @backingInt(owner.group.id)) return group.name;
        };
        return "原会话已关闭";
    }
    pub fn resultPresented(raw: *anyopaque, kind: @import("../host/notification_coordinator.zig").Kind, owner: @import("../host/identity.zig").ContentOwner) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (!self.cx.window_active) return false;
        if (kind == .ai_ready) {
            const ai = self.nav.ai orelse return false;
            const request_owner = ai.request_content_owner orelse return false;
            const follow = ai.tail_follow orelse return false;
            return request_owner.eql(owner) and ai.controller.model.visible and ai.controller.model.expanded and aiCardPainted(ai) and
                follow.following and follow.scroll.state.scroll_y >= follow.scroll.state.maxScrollY() - 1 and
                ai.requestDisplayed();
        }
        if (kind == .reconnect) for (self.workspace.tabs.items) |tab| {
            if (tab.content_owner.eql(owner) and self.nodePaintedInTree(tab.root)) return true;
        };
        return false;
    }
    pub fn transferPresented(raw: *anyopaque, job: u64) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (!self.cx.window_active) return false;
        if (self.transfer.manager_panel) |panel| if (painted(panel.root) and panel.presents(job)) return true;
        for (self.workspace.tabs.items) |tab| for (tab.transfer_trays) |tray| {
            if (tray) |panel| if (painted(panel.root) and panel.presents(job)) return true;
        };
        return false;
    }
    pub fn publishFileFailure(raw: *anyopaque, owner: @import("../host/identity.zig").SessionHandle, message: []const u8) void {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        self.workspace.status(message);
        self.host.publishOperationError(self.id, .{ .session = owner }, "文件", "文件操作失败", message, null) catch |err| applog.warn(.ui, "file creation failure notification: {s}", .{@errorName(err)});
        self.cx.requestRedraw();
    }
    pub fn publishStatus(raw: *anyopaque, owner: ?@import("../host/identity.zig").ContentOwner, message: []const u8, kind: ws.Workspace.StatusKind) void {
        if (kind != .failure) return;
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        var buffer: [2048]u8 = undefined;
        self.host.publishOperationError(self.id, owner, "工作区", "操作未完成", @import("../ui/feedback_message.zig").message(message, &buffer), null) catch |err| applog.warn(.ui, "failure feedback: {s}", .{@errorName(err)});
        self.cx.requestRedraw();
    }
    pub fn notesSaveFeedback(raw: *anyopaque, owner: @import("../host/identity.zig").SessionHandle, message: ?[]const u8) void {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        const target: @import("../host/identity.zig").ContentOwner = .{ .session = owner };
        if (message) |detail| {
            self.host.publishOperationError(self.id, target, "我的笔记", "笔记保存失败", detail, .open_content) catch |err| applog.warn(.ui, "notes save feedback: {s}", .{@errorName(err)});
        } else {
            self.host.resolveOwnerOperationErrors(self.id, target, "我的笔记");
        }
        self.cx.requestRedraw();
    }

    pub fn openNotesContent(raw: *anyopaque, owner: @import("../host/identity.zig").ContentOwner) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (owner != .session) return false;
        return Deps.AppNavHost.focusContentOwner(self.nav, owner.session);
    }
    pub fn operationAction(raw: *anyopaque, action: u64) void {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        switch (action) {
            1 => self.settings.locateSettingsProblem(),
            2 => if (self.nav.ai) |ai| {
                ai.settings_request = false;
                ai.openRequestedSettings();
            },
            4 => self.settings.openSettingsPage(@import("../config/settings_pages.zig").general_index),
            5 => if (Deps.processState().windows) |process| if (process.updater) |updater| if (self.nav.application_host) |host| {
                updater.installFromWindow(host.window_id);
            },
            else => {},
        }
        self.cx.requestRedraw();
    }
    pub fn cleanup(self: *NotificationWindowHook) void {
        self.cx.removeAfterLayoutHook(self);
        self.workspace.setNotificationAttentionBridge(.{});
        self.workspace.status_feedback = null;
        if (self.nav.application_host) |application| application.file_failure = null;
        self.host.removeWindow(self.id);
        self.cx.allocator.destroy(self);
    }
    pub fn prepareActivity(raw: *anyopaque) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (self.workspace.shutting_down) return false;
        if (self.nav.app_runtime) |app| app.win.activate();
        // Keep the existing save/discard decision when settings contain edits.
        if (self.settings.open) self.settings.toggle();
        if (self.settings.open) return false;
        if (self.nav.quick_host) |quick| quick.close();
        return true;
    }
    pub fn hasDot(raw: ?*anyopaque, owner: @import("../host/identity.zig").ContentOwner) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw orelse return false));
        if (!self.host.coordinator.policy.tab_dot) return false;
        // Terminal output/system notifications and the session-level activity
        // model (output, EOF, AI turn, transfer, plugin frames) share one tab
        // attention state, but stay independent of system notification policy.
        return self.host.coordinator.hasDot(owner) or self.host.activity.hasTabActivity(owner);
    }
    pub fn owns(raw: *anyopaque, target: @import("../host/notification_coordinator.zig").Target) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (target.kind == .transfer_done) for (self.transfer.tasks.job_owners.items) |job| {
            if (job.job == target.operation_id and target.owner.eql(.{ .session = job.owner })) return true;
        };
        for (self.workspace.tabs.items) |tab| if (tab.content_owner.eql(target.owner)) return true;
        return false;
    }
    pub fn activate(raw: *anyopaque, target: @import("../host/notification_coordinator.zig").Target) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (self.workspace.shutting_down) return false;
        if (target.kind == .transfer_done) for (self.transfer.tasks.job_owners.items) |job| {
            if (job.job != target.operation_id or !target.owner.eql(.{ .session = job.owner })) continue;
            if (self.transfer.manager_panel) |panel| {
                panel.refresh(Deps.wallClockMsTransfer(), .{ .window_chunks = self.workspace.app_config.transfer.window_chunks, .chunk_kb = self.workspace.app_config.transfer.chunk_kb }) catch return false;
                panel.show();
                self.transfer.acknowledgeTransfers();
                self.transfer.manager_visible = true;
                if (self.nav.app_runtime) |app| app.win.activate();
                self.cx.requestRedraw();
                return true;
            }
        };
        for (self.workspace.tabs.items, 0..) |tab, index| {
            if (!tab.content_owner.eql(target.owner) or tab.closing) continue;
            self.workspace.selectTab(index);
            if (self.nav.app_runtime) |app| app.win.activate();
            if (target.kind == .ai_ready) if (self.nav.ai) |ai| if (!ai.controller.model.visible) ai.toggle();
            self.cx.requestRedraw();
            return true;
        }
        return false;
    }
    pub fn activateAi(raw: *anyopaque, conversation: @import("../host/identity.zig").ConversationId) bool {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (self.workspace.shutting_down) return false;
        const ai = self.nav.ai orelse return false;
        const store = if (ai.assistant_states) |value| value else return false;
        const state = store.findConversation(conversation) orelse return false;
        if (state.closed) return false;
        switch (state.owner) {
            .session => |id| {
                const tab = ai.tabForSession(id) orelse return false;
                if (tab.closing) return false;
            },
            .group => |id| {
                const roster = ai.roster orelse return false;
                _ = roster.findById(std.math.cast(u32, id) orelse return false) orelse return false;
            },
        }
        Deps.AiHost.conversationAction(ai, state.id, .locate);
        if (self.nav.app_runtime) |app| app.win.activate();
        self.cx.requestRedraw();
        return true;
    }
    pub fn feedback(raw: *anyopaque, message: []const u8) void {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (self.workspace.shutting_down) return;
        if (self.settings.open and self.settings.controller.model.page_index == @import("../config/settings_pages.zig").notifications_index) self.settings.refresh(message) else self.workspace.status(message);
        self.cx.requestRedraw();
    }
    pub fn observeReconnect(self: *NotificationWindowHook, tab: *ws.SessionTab) void {
        const runtime = tab.runtime orelse return;
        const state = runtime.reconnectSnapshot() orelse return;
        const key = state.key orelse return;
        if (key.owner != .session or !tab.content_owner.eql(.{ .session = key.owner.session }) or key.attempt_id == null) return;
        if (tab.closing) return;
        if (state.failure) |failure| if (failure == error.ExplicitDisconnect) return;
        if (state.phase == .active and key.attempt_id.? > 1) {
            self.host.publishReconnectDetails(tab.content_owner, key.operation_id, key.attempt_id.?, .recovered, .{ .object = tab.titleSlice() }) catch |err| applog.warn(.app, "reconnect notification: {s}", .{@errorName(err)});
        } else if (state.phase == .waiting and state.cleanup == .released and (state.was_attached or tab.remote_retrying) and tab.remote_retry_deadline == null and state.failure != null) {
            self.host.publishReconnectDetails(tab.content_owner, key.operation_id, key.attempt_id.?, .failed, .{
                .object = tab.titleSlice(),
                .detail = @import("../ui/connection_progress_view.zig").failureText(state.failure),
                .incident_id = state.notification_incident,
                .hostname = if (tab.host_snapshot) |snapshot| snapshot.value.host else "",
            }) catch |err| applog.warn(.app, "disconnect notification: {s}", .{@errorName(err)});
        }
    }
    pub fn run(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        self.observe();
        self.history_revision = self.host.coordinator.history_revision;
        return .done;
    }
    pub fn observeFromBridge(raw: ?*anyopaque) void {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw orelse return));
        self.observe();
        self.history_revision = self.host.coordinator.history_revision;
    }
    pub fn maintain(raw: *anyopaque, settings_changed: bool) void {
        const self: *NotificationWindowHook = @ptrCast(@alignCast(raw));
        if (self.workspace.shutting_down) return;
        if (settings_changed and self.settings.open and self.settings.controller.model.page_index == @import("../config/settings_pages.zig").notifications_index) {
            self.settings.pending_rebuild = true;
            self.cx.requestRedraw();
        }
        self.observe();
        // A receipt can change the history badge without producing terminal
        // output. Wake for that change, never merely for the polling interval.
        if (self.history_revision != self.host.coordinator.history_revision) self.cx.requestRedraw();
        self.history_revision = self.host.coordinator.history_revision;
    }
    pub fn observe(self: *NotificationWindowHook) void {
        if (self.workspace.shutting_down) return;
        self.host.activity.setForeground(if (@hasDecl(Deps, "appActive")) Deps.appActive() else @import("../platform/menu_bar.zig").active());
        if (self.cx.window_active and !self.was_active) self.host.refreshAuthorization() catch |err| {
            if (err != error.NotificationUnavailable) applog.warn(.app, "notification authorization refresh: {s}", .{@errorName(err)});
        };
        self.was_active = self.cx.window_active;
        const clock = @import("../host/notification_host.zig").localClock() catch return;
        for (self.workspace.tabs.items, 0..) |tab, index| {
            if (tab.closing or tab.archived or tab.content_owner != .session or tab.terminal == null) continue;
            self.observeReconnect(tab);
            const terminal = if (tab.terminal) |*value| value else continue;
            const owner = tab.content_owner.session;
            const visible = self.tabVisible(tab, index);
            const maybe_facts: ?@import("../host/terminal_service.zig").NotificationSnapshot = if (terminal.terminal_surface) |surface| blk: {
                const status = surface.service.status() catch |err| switch (err) {
                    error.WorkerBusy => continue,
                    else => break :blk null,
                };
                if (!status.owner.eql(owner)) break :blk null;
                break :blk status.notification();
            } else if (tab.runtime) |runtime| blk: {
                break :blk runtime.workerPtr().notificationSnapshot(owner) catch |err| switch (err) {
                    error.WorkerBusy => continue,
                    else => null,
                };
            } else null;
            const facts = maybe_facts orelse {
                if (visible) {
                    _ = self.host.coordinator.markNotificationsRead(tab.content_owner);
                    if (!self.host.coordinator.hasDot(tab.content_owner)) {
                        _ = self.host.activity.markTabRead(tab.content_owner);
                    }
                }
                continue;
            };
            const activity_sequence = facts.effectiveOutputSequence();
            const quiet_to = @min(activity_sequence, facts.quiet_activity_to);
            if (quiet_to != 0 and facts.quiet_activity_from <= quiet_to) {
                self.host.activity.observeTerminalQuiet(tab.content_owner, facts.quiet_activity_from, quiet_to) catch |err| applog.warn(.app, "menu bar quiet activity: {s}", .{@errorName(err)});
                self.host.coordinator.observeQuietOutput(tab.content_owner, facts.quiet_activity_from, quiet_to) catch {};
            }
            self.host.activity.observeTerminal(facts) catch |err| applog.warn(.app, "menu bar activity: {s}", .{@errorName(err)});
            self.host.publishRecordingStatus(self.id, owner, facts.recording_error) catch |err| applog.warn(.app, "recording risk notification: {s}", .{@errorName(err)});
            if (activity_sequence != 0) _ = self.host.coordinator.observeOutput(tab.content_owner, activity_sequence) catch false;
            if (facts.bell_count != 0) {
                const bell = self.host.coordinator.observeBell(tab.content_owner, facts.bell_count, clock) catch continue;
                if (!bell.duplicate and @import("../platform/runtime_mode.zig").automation) std.debug.print("NOTIFICATION_BELL {{\"owner_id\":{d},\"owner_generation\":{d},\"sequence\":{d},\"duplicate\":{},\"disposition\":\"{s}\",\"failure\":\"{s}\"}}\n", .{ @backingInt(owner.session_id), owner.generation, facts.bell_count, bell.duplicate, @tagName(bell.sound.disposition), if (bell.sound.failure) |failure| @errorName(failure) else "" });
            }
            if (visible) {
                _ = self.host.coordinator.markNotificationsRead(tab.content_owner);
                if (activity_sequence == 0) {
                    _ = self.host.activity.markTabRead(tab.content_owner);
                } else if (terminal.notificationActivityReadSequence(owner)) |sequence| {
                    if (sequence == activity_sequence) {
                        // Visibility while reading older output isn't a read receipt.
                        // Clear tab attention even if the coordinator already acknowledged this sequence.
                        _ = self.host.activity.markTabRead(tab.content_owner);
                        const read = self.host.coordinator.markRead(tab.content_owner, sequence, true);
                        const trace_sequence = terminal.notificationReadSequence(owner) orelse sequence;
                        if (read and @import("../platform/runtime_mode.zig").automation) std.debug.print("NOTIFICATION_READ {{\"owner_id\":{d},\"owner_generation\":{d},\"through_sequence\":{d}}}\n", .{ @backingInt(owner.session_id), owner.generation, trace_sequence });
                    }
                }
            }
        }
        // Non-terminal tabs (KVM, files) have no TerminalViewNode and no host
        // SessionRuntime. Continuous KVM video frames must not re-arm background
        // tab bounce on static screens; discrete events (disconnect/error/AI/
        // transfer) set attention and clear once the tab is visibly presented.
        for (self.workspace.tabs.items, 0..) |tab, index| {
            if (tab.closing or tab.archived or tab.content_owner != .session or tab.terminal != null) continue;
            if (self.tabVisible(tab, index)) {
                _ = self.host.coordinator.markNotificationsRead(tab.content_owner);
                _ = self.host.activity.markTabRead(tab.content_owner);
            }
        }
        if (self.cx.window_active and !self.settings.open) {
            if (self.workspace.active_group_view) |group_id| {
                const group_visible = if (self.workspace.groupView(group_id)) |view|
                    if (view.root) |root| self.nodePaintedInTree(root) and !self.aiCoversNode(root) else false
                else
                    false;
                if (group_visible) {
                    for (self.workspace.model.tabs.items) |entry| {
                        if (entry.owner == .group and @backingInt(entry.owner.group.id) == group_id) {
                            _ = self.host.coordinator.markNotificationsRead(entry.owner);
                            _ = self.host.activity.markTabRead(entry.owner);
                        }
                    }
                }
            }
        }
        self.workspace.refreshNotificationAttention();
    }
};

pub fn scopeWizardToTab(workspace: *ws.Workspace, wizard: *wizard_mod.Wizard, index: usize) void {
    const tab = workspace.tabs.items[index];
    if (tab.content_owner != .session) return;
    wizard.overlay_session = tab.content_owner.session;
    if (workspace.overlayOwner(tab.content_owner.session) == null) workspace.activateTabId(tab.tab_id);
}

    };
}
