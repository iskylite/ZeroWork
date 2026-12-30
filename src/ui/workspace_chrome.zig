//! Retained native chrome for the approved Mist workspace SVG.
//! Reparents existing controls; session, transfer and AI controllers stay owners.
const std = @import("std");
const ui = @import("ui");
const S = @import("shell_styles.zig");
const Workspace = @import("workspace.zig").Workspace;
const ToolbarBehavior = @import("../config/config.zig").ToolbarBehavior;
const reveal_ms = 180.0;
const top_hot_zone = 16;
pub const View = struct {
    cx: *ui.Cx,
    workspace: *Workspace,
    bar: *ui.Node,
    host_bar: ?*ui.Node = null,
    track_slot: ?*ui.Node = null,
    tabs: *ui.Node,
    tools: *ui.Node,
    groups: [1]*ui.Node,
    more: *ui.Node,
    new_session: ?*ui.Node = null,
    expanded: bool = false,
    compact: bool = false,
    toolbar_behavior: ToolbarBehavior = .always,
    reveal_until: f64 = 0,
    reveal_started: f64 = 0,
    reveal_from: f32 = 0,
    reveal_amount: f32 = 0,
    revealing: bool = false,
    opened_frame: f64 = -1,
    owned: [16]?*ui.Signal(bool) = @splat(null),
    owned_count: usize = 0,
    panels: [8]?*ui.Node = @splat(null),
    panel_count: usize = 0,
    identities: [2]?*ui.Node = .{ null, null },
    pub fn ownPanel(self: *View, node: *ui.Node) void {
        if (self.panel_count == self.panels.len) return;
        self.panels[self.panel_count] = node;
        self.panel_count += 1;
    }
    pub fn identitiesAtTabs(self: *View, remote: *ui.Node, local: *ui.Node) !void {
        self.identities = .{ remote, local };
        for (self.identities) |node| {
            try move(self.cx, self.bar, node.?);
            node.?.setStyleInline(self.cx.allocator, .{ .position = .absolute, .width = .{ .px = 24 }, .height = .{ .px = 24 }, .padding = .{}, .corner_radius = 12, .z_index = 5 });
        }
    }
    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, workspace: *Workspace, bar: *ui.Node, tabs: *ui.Node, tools: *ui.Node, groups: [1]*ui.Node) !*View {
        const self = try scope.createState(View, .{ .cx = cx, .workspace = workspace, .bar = bar, .tabs = tabs, .tools = tools, .groups = groups, .more = undefined });
        const capsule = try ui.boxStyled(cx, S.titleFloating, .{});
        capsule.setStyleInline(cx.allocator, .{ .width = .{ .px = 26 }, .justify = .center });
        capsule.meta.ownership.meta.test_id = "toolbar.compact";
        const button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.ellipsis, .icon_size = @as(f32, 15), .a11y_label = "展开全部工具", .on_click = cx.on(View, self, expand) }).mount(scope, cx);
        S.titleToolbarButton(cx.allocator, button);
        button.meta.ownership.meta.test_id = "toolbar.expand";
        try capsule.appendChild(cx.allocator, button);
        _ = try @import("control_hint.zig").attach(cx, scope, button, "展开全部工具", .{});
        try bar.appendChild(cx.allocator, capsule);
        capsule.setDisplay(.none);
        self.more = capsule;
        try cx.addAfterLayoutHook(self, afterLayout);
        try scope.onCleanup(View, self, cleanup);
        return self;
    }
    pub fn installFeedback(self: *View, scope: *ui.Scope) !void {
        const Feedback = @import("icon_button_feedback.zig").Binding;
        // Tooltip wrappers have no focus ring. Install feedback on the
        // actual Button so pointer press and keyboard focus share its bounds.
        for (self.groups) |group| try attachButtons(self.cx, scope, group);
        try attachButtons(self.cx, scope, self.more);
        if (self.new_session) |button| try Feedback.attach(self.cx, scope, button);
        for (self.identities) |maybe| if (maybe) |button| try Feedback.attach(self.cx, scope, button);
    }

    fn attachButtons(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node) !void {
        if (node.behavior.interaction.a11y) |props| if (props.role == .button)
            return @import("icon_button_feedback.zig").Binding.attach(cx, scope, node);
        for (node.children.items) |child| try attachButtons(cx, scope, child);
    }

    pub fn own(self: *View, open: *ui.Signal(bool)) void {
        if (self.owned_count == self.owned.len) return;
        self.owned[self.owned_count] = open;
        self.owned_count += 1;
    }
    fn chromeBar(self: *const View) *ui.Node {
        return self.host_bar orelse self.bar;
    }

    pub fn setToolbarBehavior(self: *View, behavior: ToolbarBehavior) void {
        if (self.toolbar_behavior == behavior) return;
        self.toolbar_behavior = behavior;
        const immersive = behavior == .on_hover;
        const chrome = self.chromeBar();
        chrome.setStyleInline(self.cx.allocator, .{
            .position = if (immersive) .absolute else .relative,
            .inset = if (immersive) .{ .top = .{ .px = 0 }, .left = .{ .px = 0 }, .right = .{ .px = 0 } } else .{},
            .margin = if (immersive) .{} else .{ .bottom = S.layoutMetrics().title_gap },
            .z_index = if (immersive) 35 else 0,
            .opacity = if (immersive) 0 else 1,
            .translate_y = 0,
        });
        self.reveal_amount = 0;
        self.revealing = false;
        self.reveal_until = 0;
        chrome.setDisplay(if (immersive) .none else .flex);
        self.cx.requestRedraw();
    }

    pub fn revealAfterTabSwitch(self: *View) void {
        if (self.toolbar_behavior != .on_hover) return;
        self.reveal_until = self.cx.frame_time_ms + 850;
        self.cx.scheduleRedrawAfterNs(850 * std.time.ns_per_ms);
        self.cx.requestRedraw();
    }

    fn hasToolbarPopup(self: *const View) bool {
        if (self.workspace.active_tab) |index| {
            if (index < self.workspace.tabs.items.len) {
                if (self.workspace.tabs.items[index].plugin_renderer) |renderer| {
                    if (renderer.vtable.connection_details_open) |open| if (open(renderer.context)) return true;
                }
            }
        }
        for (self.owned[0..self.owned_count]) |open| if (open.?.peek()) return true;
        for (self.panels[0..self.panel_count]) |panel| {
            const node = panel.?;
            const rect = node.globalRect();
            if (!node.isDisplayedInTree() or rect.w <= 0 or rect.h <= 0) continue;
            var visible = true;
            var ancestor: ?*ui.Node = node;
            while (ancestor) |current| : (ancestor = current.parent) {
                if (current.getOpacity() <= 0.001) {
                    visible = false;
                    break;
                }
            }
            if (visible) return true;
        }
        return false;
    }

    fn updateImmersiveToolbar(self: *View) bool {
        if (self.toolbar_behavior == .always) return false;
        const cx = self.cx;
        const chrome = self.chromeBar();
        var layout_changed = false;
        if (chrome.style.position != .absolute or chrome.style.margin.bottom != 0) {
            chrome.setStyleInline(cx.allocator, .{
                .position = .absolute,
                .inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 }, .right = .{ .px = 0 } },
                .margin = .{},
                .z_index = 35,
            });
            layout_changed = true;
        }
        const pointer_known = cx.mouse_x != 0 or cx.mouse_y != 0;
        const near_top = pointer_known and cx.mouse_x >= 0 and cx.mouse_x < cx.viewport.width and cx.mouse_y >= 0 and cx.mouse_y <= top_hot_zone;
        const in_bar = chrome.style.display != .none and contains(chrome.globalRect(), cx.mouse_x, cx.mouse_y);
        const focused = if (cx.focus_manager.getFocused()) |node| node.isDescendantOf(chrome) else false;
        const show = near_top or in_bar or focused or self.hasToolbarPopup() or cx.frame_time_ms < self.reveal_until;
        const target: f32 = if (show) 1 else 0;
        if (show != self.revealing) {
            self.revealing = show;
            self.reveal_from = self.reveal_amount;
            self.reveal_started = cx.frame_time_ms;
        }
        const motion_off = cx.reduced_motion or cx.renderer_reduced_motion or ui.a11y.preferences.reduceMotion();
        const progress: f32 = if (motion_off) 1 else @floatCast(std.math.clamp((cx.frame_time_ms - self.reveal_started) / reveal_ms, 0, 1));
        const eased = 1 - std.math.pow(f32, 1 - progress, 3);
        const amount = self.reveal_from + (target - self.reveal_from) * eased;
        const shown = self.revealing or amount > 0;
        if (shown != (chrome.style.display != .none)) {
            chrome.setDisplay(if (shown) .flex else .none);
            layout_changed = true;
        }
        if (amount != self.reveal_amount or layout_changed) {
            self.reveal_amount = amount;
            chrome.setStyleInline(cx.allocator, .{ .opacity = amount, .translate_y = -12 * (1 - amount) });
        }
        if (amount != target) cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        return layout_changed;
    }

    fn expand(self: *View) void {
        if (self.expanded) return;
        self.expanded = true;
        self.opened_frame = self.cx.frame_time_ms;
        self.cx.requestRedraw();
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        const immersive_changed = self.updateImmersiveToolbar();
        if (self.chromeBar().style.display == .none) return if (immersive_changed) .needs_layout else .done;
        const show_tabs = self.workspace.model.visibleCount() >= 1;
        const tabs_display: @TypeOf(self.tabs.style.display) = if (show_tabs) .flex else .none;
        var tabs_changed = false;
        if (self.tabs.style.display != tabs_display) {
            self.tabs.setDisplay(tabs_display);
            tabs_changed = true;
        }
        if (self.workspace.active_tab) |index| {
            if (index < self.workspace.tabs.items.len) {
                const active_id = self.workspace.model.active;
                // A group tab owns the group overview, never one member's local
                // identity card, so the remote identity trigger stays visible.
                const grouped = if (active_id) |id| self.workspace.groupIdByTab(id) != null else false;
                const local = !grouped and self.workspace.isLocalSession(self.workspace.tabs.items[index].id);
                var active_rect: ?ui.ComputedRect = null;
                for (self.workspace.tab_nodes.items) |tab| if (tab.tab_id == active_id) {
                    active_rect = tab.node.globalRect();
                };
                for (self.identities, 0..) |maybe, kind| if (maybe) |node| {
                    const capsule = if (self.workspace.strip_viewport) |viewport| viewport.globalRect() else self.tabs.globalRect();
                    const right_pad: f32 = if (grouped) 32 else 29;
                    const icon_visible = if (self.tabs.style.display != .none) (if (active_rect) |r| r.w > 0 and r.x + 5 >= capsule.x and r.x + right_pad <= capsule.x + capsule.w else false) else false;
                    const next_display: @TypeOf(node.style.display) = if (icon_visible and (kind == 1) == local) .flex else .none;
                    if (node.style.display != next_display) {
                        node.setDisplay(next_display);
                        tabs_changed = true;
                    }
                    if (active_rect) |r| {
                        const parent = self.bar.globalRect();
                        const left = r.x + (if (grouped) @as(f32, 8) else 5) - parent.x;
                        const top = r.y + (r.h - 24) / 2 - parent.y;
                        const ext = node.style.ensureExtPanic(self.cx.allocator);
                        if (ext.inset.left != .px or ext.inset.top != .px or @abs(ext.inset.left.px - left) > 0.5 or @abs(ext.inset.top.px - top) > 0.5) {
                            node.setStyleInline(self.cx.allocator, .{ .inset = .{ .left = .{ .px = left }, .top = .{ .px = top } } });
                            tabs_changed = true;
                        }
                    }
                };
            }
        } else {
            for (self.identities) |maybe| {
                if (maybe) |node| node.setDisplay(.none);
            }
        }
        const width = self.bar.globalRect().w;
        if (width <= 0) return if (immersive_changed or tabs_changed) .needs_layout else .done;
        var tools_width: f32 = 0;
        var widths_changed = false;
        for (self.groups) |group| {
            var visible: usize = 0;
            for (group.children.items) |child| if (child.style.display != .none) {
                visible += 1;
            };
            const w = @as(f32, @floatFromInt(visible)) * 30 - (if (visible > 0) @as(f32, 4) else 0);
            tools_width += w;
            if (group.style.width != .px or group.style.width.px != w) {
                group.setStyle(self.cx.allocator, .width, .{ .px = w });
                widths_changed = true;
            }
        }
        // Tab overflow scrolls inside its own viewport. Only collapse the
        // tools when there is no longer room for a useful viewport.
        const compact = width < tools_width + 280;
        var changed = immersive_changed or tabs_changed or widths_changed or self.compact != compact;
        self.compact = compact;
        if (!compact) self.expanded = false;
        const more_rect = self.more.globalRect();
        const over_more = compact and !self.expanded and self.more.style.display != .none and contains(more_rect, self.cx.mouse_x, self.cx.mouse_y);
        if (over_more and !self.expanded) {
            self.expand();
            changed = true;
        }
        if (compact and self.expanded and self.cx.frame_time_ms > self.opened_frame + 80) {
            const r = self.tools.globalRect();
            // Expanded state hides the ellipsis entirely; the island itself is the hot zone.
            const region: ui.ComputedRect = r;
            const inside = contains(region, self.cx.mouse_x, self.cx.mouse_y) or (if (self.cx.focus_manager.getFocused()) |node| node.isDescendantOf(self.tools) else false);
            const popup = self.hasToolbarPopup();
            if (!inside and !popup) {
                self.expanded = false;
                changed = true;
            }
        }
        const tool_display: @TypeOf(self.tools.style.display) = if (!compact or self.expanded) .flex else .none;
        const more_display: @TypeOf(self.tools.style.display) = if (compact and !self.expanded) .flex else .none;
        if (self.tools.style.display != tool_display) {
            self.tools.setDisplay(tool_display);
            changed = true;
        }
        if (self.more.style.display != more_display) {
            self.more.setDisplay(more_display);
            changed = true;
        }
        // Keep tools in the flex row even while expanded. The track slot's
        // *laid out* inner width accounts for the rail, gaps, padding, and +.
        const track = (self.track_slot orelse self.tabs).globalRect();
        const budget = @max(0, track.w - self.tabs.style.padding.left - self.tabs.style.padding.right);
        if (self.workspace.tab_budget == null or @abs(self.workspace.tab_budget.? - budget) > 0.5) {
            self.workspace.tab_budget = budget;
            self.workspace.reveal_active = true;
            self.workspace.tab_rebuild_pending = true;
            changed = true;
        }
        return if (changed) .needs_layout else .done;
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
    }
};
fn contains(rect: ui.ComputedRect, x: f32, y: f32) bool {
    return rect.w > 0 and rect.h > 0 and x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}
pub fn move(cx: *ui.Cx, parent: *ui.Node, child: *ui.Node) !void {
    if (child.parent == parent) return;
    try parent.appendChild(cx.allocator, child);
}
pub fn iconOnly(cx: *ui.Cx, button: *ui.Node, icon: *ui.Node, label: ?*ui.Node) void {
    S.titleToolbarButton(cx.allocator, button);
    button.setStyleInline(cx.allocator, .{ .gap = 0, .justify = .center, .align_items = .center });
    icon.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .left = .{ .px = 5.5 }, .top = .{ .px = 5.5 } }, .width = .{ .px = 15 }, .height = .{ .px = 15 } });
    if (label) |node| node.setDisplay(.none);
}
pub fn retainLegacy(cx: *ui.Cx, bar: *ui.Node) void {
    bar.setStyleInline(cx.allocator, .{ .position = .absolute, .width = .{ .px = 0 }, .height = .{ .px = 0 }, .min_height = 0, .padding = .{}, .overflow = .hidden, .shadow = .{ .color = ui.Color.TRANSPARENT } });
}

test "immersive toolbar expands content, reveals on top hot zone and tab switch, and keeps content geometry fixed" {
    const a = std.testing.allocator;
    const old_prefs = ui.a11y.preferences.current();
    defer ui.a11y.preferences.set(old_prefs);
    ui.a11y.preferences.set(.{});

    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1000, 640);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    const title_bar = try ui.boxStyled(cx, S.title, .{});
    const controls = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 4 }, .{});
    const track_slot = try ui.boxStyled(cx, S.tabTrack, .{});
    const tabs = try ui.boxStyled(cx, S.tabCapsule, .{});
    tabs.setDisplay(.none);
    const tab_strip = try ui.box(cx, .{ .direction = .row }, .{});
    try tabs.appendChild(a, tab_strip);
    try track_slot.appendChild(a, tabs);
    const actions = try ui.hstack(cx, .{ .gap = 8, .height = .{ .px = S.title_height }, .align_items = .center, .flex_shrink = 0 }, .{});
    const group = try ui.boxStyled(cx, S.titleFloating, .{});
    const btn = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.settings, .a11y_label = "设置" }).mount(scope, cx);
    try group.appendChild(a, btn);
    _ = try @import("control_hint.zig").attach(cx, scope, btn, "设置", .{});
    try actions.appendChild(a, group);
    try controls.appendChild(a, track_slot);
    try controls.appendChild(a, actions);
    try title_bar.appendChild(a, controls);
    const content = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1 }, .{});
    const sidebar = try ui.box(cx, .{ .display = .none }, .{});
    const empty = try ui.box(cx, .{ .display = .none }, .{});
    try root.appendChild(a, title_bar);
    try root.appendChild(a, content);
    try root.appendChild(a, sidebar);
    try root.appendChild(a, empty);

    var settings: @import("../config/config.zig").Config = .{};
    const workspace = try Workspace.init(a, cx, scope, std.testing.io, &settings, "", sidebar, tab_strip, content, empty);

    const view = try View.mount(cx, scope, workspace, controls, tabs, actions, .{group});
    view.host_bar = title_bar;
    view.track_slot = track_slot;
    const popup_open = try scope.createSignal(bool, false);
    view.own(popup_open);

    // Default .always keeps title bar in flow and hides the tab trough when empty.
    cx.frame_time_ms = 100;
    _ = cx.render();
    const docked_content = content.globalRect();
    try std.testing.expectEqual(.flex, title_bar.style.display);
    try std.testing.expectEqual(.none, tabs.style.display);
    try std.testing.expectEqual(S.title_height + S.layoutMetrics().title_gap, docked_content.y);
    try workspace.model.append(@fromBackingInt(1), .{ .session = .{ .session_id = @fromBackingInt(1) } }, "One");
    cx.frame_time_ms = 116;
    cx.requestRedraw();
    _ = cx.render();
    try std.testing.expectEqual(.flex, tabs.style.display);
    try workspace.model.append(@fromBackingInt(2), .{ .session = .{ .session_id = @fromBackingInt(2) } }, "Two");
    tab_strip.setStyle(a, .width, .{ .px = 383 });
    cx.frame_time_ms = 132;
    cx.requestRedraw();
    _ = cx.render();
    try std.testing.expectEqual(.flex, tabs.style.display);
    try std.testing.expect(tabs.globalRect().w > 0 and tabs.globalRect().w < track_slot.globalRect().w);
    // Remove synthetic model-only tabs before later viewport resizes trigger renderTabBar.
    try workspace.model.completeClose(@fromBackingInt(2), .{ .session = .{ .session_id = @fromBackingInt(2) } });
    try workspace.model.completeClose(@fromBackingInt(1), .{ .session = .{ .session_id = @fromBackingInt(1) } });
    tab_strip.setStyle(a, .width, .{ .px = 0 });
    workspace.tab_rebuild_pending = false;

    // Switching to .on_hover expands content upward and hides title bar.
    view.setToolbarBehavior(.on_hover);
    cx.mouse_x = 500;
    cx.mouse_y = 300;
    cx.frame_time_ms = 150;
    _ = cx.render();
    const hidden_content = content.globalRect();
    try std.testing.expectEqual(.none, title_bar.style.display);
    try std.testing.expectApproxEqAbs(@as(f32, 0), hidden_content.y, 0.5);
    try std.testing.expect(hidden_content.h > docked_content.h);

    // Pointer in top 16pt hot zone reveals over 180ms without moving content.
    cx.mouse_y = 10;
    cx.frame_time_ms = 200;
    _ = cx.render();
    try std.testing.expectEqual(.flex, title_bar.style.display);
    try std.testing.expectEqualDeep(hidden_content, content.globalRect());
    cx.frame_time_ms = 290;
    _ = cx.render();
    try std.testing.expect(view.reveal_amount > 0.1 and view.reveal_amount < 1.0);
    cx.frame_time_ms = 400;
    _ = cx.render();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), view.reveal_amount, 0.01);
    try std.testing.expectEqualDeep(hidden_content, content.globalRect());

    // Open popup keeps bar revealed when pointer leaves.
    popup_open.set(true);
    cx.mouse_y = 300;
    cx.frame_time_ms = 700;
    _ = cx.render();
    try std.testing.expectEqual(.flex, title_bar.style.display);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), view.reveal_amount, 0.01);

    // Closing popup hides bar back to .none.
    popup_open.set(false);
    cx.frame_time_ms = 750;
    _ = cx.render();
    cx.frame_time_ms = 1000;
    _ = cx.render();
    try std.testing.expectEqual(.none, title_bar.style.display);

    // Tab switch shortcut briefly reveals bar, then hides after 850ms.
    view.revealAfterTabSwitch();
    cx.frame_time_ms = 1200;
    _ = cx.render();
    try std.testing.expectEqual(.flex, title_bar.style.display);
    cx.frame_time_ms = 2200;
    _ = cx.render();
    cx.frame_time_ms = 2500;
    _ = cx.render();
    try std.testing.expectEqual(.none, title_bar.style.display);

    // Reduce Motion snaps immediately. Keep tools visible when they fit.
    cx.reduced_motion = true;
    cx.setViewport(780, 640);
    cx.mouse_y = 8;
    cx.frame_time_ms = 2600;
    _ = cx.render();
    try std.testing.expectEqual(.flex, title_bar.style.display);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), view.reveal_amount, 0.001);
    try std.testing.expect(!view.compact);
    try std.testing.expectApproxEqAbs(actions.globalRect().x - 4, track_slot.globalRect().x + track_slot.globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs(track_slot.globalRect().w - 4, workspace.tab_budget.?, 0.1);
    cx.setViewport(300, 640);
    cx.mouse_x = 100;
    _ = cx.render();
    // The absolute immersive bar publishes its resized child bounds
    // on the next layout pass.
    cx.frame_time_ms = 2616;
    _ = cx.render();
    try std.testing.expect(view.compact);
    try std.testing.expectEqual(.flex, view.more.style.display);
}

test "title bar chrome inserts theme trigger before hint-wrapped settings button without InvalidAnchor" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1000, 640);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    const title_bar = try ui.boxStyled(cx, S.title, .{});
    const controls = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 6 }, .{});
    const tabs = try ui.boxStyled(cx, S.tabCapsule, .{});
    const tab_strip = try ui.box(cx, .{ .direction = .row }, .{});
    try tabs.appendChild(a, tab_strip);
    const actions = try ui.hstack(cx, .{ .gap = 8, .height = .{ .px = S.title_height }, .align_items = .center, .flex_shrink = 0 }, .{});
    const group = try ui.boxStyled(cx, S.titleFloating, .{});
    const settings_btn = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.settings, .a11y_label = "偏好设置" }).mount(scope, cx);
    try group.appendChild(a, settings_btn);
    const settings_wrapper = try @import("control_hint.zig").attach(cx, scope, settings_btn, "偏好设置", .{});
    try actions.appendChild(a, group);
    try controls.appendChild(a, tabs);
    try controls.appendChild(a, actions);
    try title_bar.appendChild(a, controls);
    const content = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1 }, .{});
    const sidebar = try ui.box(cx, .{ .display = .none }, .{});
    const empty = try ui.box(cx, .{ .display = .none }, .{});
    try root.appendChild(a, title_bar);
    try root.appendChild(a, content);
    try root.appendChild(a, sidebar);
    try root.appendChild(a, empty);

    const theme_btn = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.palette, .a11y_label = "全局主题" }).mount(scope, cx);
    try std.testing.expectError(error.InvalidAnchor, group.insertChildBefore(a, theme_btn, settings_btn));
    const anchor = @import("control_hint.zig").slotIn(group, settings_btn);
    try group.insertChildBefore(a, theme_btn, anchor);
    try std.testing.expectEqual(theme_btn, group.children.items[0]);
    try std.testing.expectEqual(settings_wrapper, group.children.items[1]);

    var settings: @import("../config/config.zig").Config = .{};
    const workspace = try Workspace.init(a, cx, scope, std.testing.io, &settings, "", sidebar, tab_strip, content, empty);
    _ = try View.mount(cx, scope, workspace, controls, tabs, actions, .{group});
    _ = cx.render();
}
