//! One retained notes presentation within the connection content slot.
const std = @import("std");
const ui = @import("ui");
const contract = @import("../../host/plugin_ui_contract.zig");
const SessionHandle = @import("../../host/identity.zig").SessionHandle;
const Workspace = @import("../../ui/workspace.zig").Workspace;
const SessionTab = @import("../../ui/workspace.zig").SessionTab;
const ApplicationHost = @import("../../ui/application_host.zig").ApplicationHost;
const Surface = @import("../../ui/floating_surface.zig").Surface;
const input = @import("../../ui/floating_input.zig");
const theme = @import("../../ui/app_theme.zig");
const motion = @import("../../ui/layout_motion.zig");
const plugin = @import("plugin.zig");
const model = @import("model.zig");
const notes_view = @import("view.zig");
const S = @import("styles.zig");

pub fn panelWidth(window_width: f32, available_width: f32) f32 {
    return @max(0, @min(window_width * (2.0 / 3.0), available_width));
}

/// Independent left-extending sidebar card geometry. The document floating
/// card stays completely fixed at `doc_left`; when there is room to its left,
/// the sidebar extends outward across `gap`, and on ultra-narrow windows it
/// clamps to `outer_left` without moving or resizing the document card.
pub fn sidebarRect(
    doc_left: f32,
    doc_top: f32,
    doc_h: f32,
    viewport_w: f32,
    outer_left: f32,
    gap: f32,
    desired_w: f32,
) ui.ComputedRect {
    const max_w = @max(200.0, viewport_w - 2.0 * outer_left);
    const w = std.math.clamp(desired_w, 200.0, @min(320.0, max_w));
    const x = @max(outer_left, doc_left - gap - w);
    return .{ .x = x, .y = doc_top, .w = w, .h = @max(0, doc_h) };
}

pub const View = struct {
    cx: *ui.Cx,
    workspace: *Workspace,
    parent: *ui.Node,
    clip: *ui.Node,
    root: *ui.Node,
    sidebar_root: *ui.Node,
    sidebar_slot: *ui.Node,
    title: *ui.Node,
    title_icon: *ui.Node,
    header: *ui.Node,
    header_row: *ui.Node,
    actions: *ui.Node,
    window_tools: *ui.Node,
    more: *ui.Node,
    compact_tools: bool = false,
    tools_expanded: bool = false,
    content: *ui.Node,
    header_slots: notes_view.FloatingHeader,
    surface: *Surface = undefined,
    sidebar_surface: *Surface = undefined,
    detached: ?Workspace.MountedPlugin = null,
    detached_visible: bool = false,
    floated_tab: ?@FieldType(SessionTab, "id") = null,
    want_visible: bool = false,
    want_tab: bool = false,
    focus_on_reveal: ?SessionHandle = null,
    pending_source: ?@import("queries.zig").SourceRef = null,
    pending_note: ?model.NoteKey = null,
    frame: struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 } = .{},
    sidebar_frame: struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 } = .{},
    sidebar_width: f32 = S.directory_width,
    sidebar_drag_start_width: f32 = S.directory_width,
    theme_version: u32,
    reveal: motion.Reveal = .{ .enter_ms = 230, .exit_ms = 170 },
    motion_active: bool = false,
    closing_animation: bool = false,
    sidebar_reveal: motion.Reveal = .{ .enter_ms = 180, .exit_ms = 140 },
    sidebar_motion_active: bool = false,
    sidebar_closing: bool = false,
    web_header_merged: bool = false,

    pub fn mount(workspace: *Workspace, scope: *ui.Scope, parent: *ui.Node) !*View {
        const cx = workspace.cx;
        const colors = theme.current();
        const clip = try ui.box(cx, .{
            .position = .absolute,
            .display = .none,
            .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } },
            .width = .{ .px = 0 },
            .height = .{ .px = 0 },
            .hit_behavior = .children_only,
            .overflow = .hidden,
        }, .{});
        const root = try ui.box(cx, .{
            .position = .absolute,
            .display = .none,
            .inset = .{ .right = .{ .px = 0 }, .top = .{ .px = 0 } },
            .width = .{ .px = 0 },
            .height = .fill(),
            .direction = .column,
            .hit_behavior = .@"opaque",
            .overflow = .hidden,
        }, .{});
        root.setStyleInline(cx.allocator, S.floatingSurface());
        // The shell is the one L1 material owner; the policy keeps its glass,
        // rim, shadow and layer alpha on every publication.
        @import("../../ui/layer_materials.zig").card(root, .overlay);
        root.meta.ownership.meta.test_id = "notes.floating";
        const header = try ui.box(cx, S.floatingHeader(), .{});
        header.meta.ownership.meta.test_id = "notes.floating.header";
        try header.children.ensureUnusedCapacity(cx.allocator, 2);
        try root.appendChild(cx.allocator, header);
        const header_row = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .px = S.floating_header_height },
            .flex_shrink = 0,
            .direction = .row,
            .align_items = .center,
            .gap = S.floating_header_gap,
            .padding = .{ .left = S.floating_header_padding - 8, .right = 8 },
        }, .{});
        try header_row.children.ensureUnusedCapacity(cx.allocator, 4);
        try header.appendChild(cx.allocator, header_row);
        var breadcrumb_style = S.floatingIsland();
        breadcrumb_style.flex_shrink = 1;
        breadcrumb_style.gap = 6;
        breadcrumb_style.padding = .{ .left = 8, .right = 8 };
        const breadcrumb = try ui.box(cx, breadcrumb_style, .{});
        breadcrumb.meta.ownership.meta.component_name = "WorkspaceGlass";
        breadcrumb.meta.ownership.meta.test_id = "notes.floating.breadcrumb";
        try breadcrumb.children.ensureUnusedCapacity(cx.allocator, 4);
        try header_row.appendChild(cx.allocator, breadcrumb);
        const session_icon = @import("../../ui/session_icon.zig");
        const title_icon = try ui.iconTint(cx, session_icon.notes(), ui.Color.WHITE, .{ .width = .{ .px = S.floating_header_icon_size }, .height = .{ .px = S.floating_header_icon_size }, .flex_shrink = 0 });
        session_icon.refreshHostTint(title_icon);
        try breadcrumb.appendChild(cx.allocator, title_icon);
        const title = try ui.text(cx, "我的笔记", .{ .font_size = 13, .font_weight = 500, .color = colors.fg_2, .selectable = false });
        title.meta.ownership.meta.test_id = "notes.floating.title";
        title.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
        try breadcrumb.appendChild(cx.allocator, title);
        const separator = try S.theme.icon(cx, ui.icons.chevron_right, "fg_3", .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 });
        separator.setDisplay(.none);
        try breadcrumb.appendChild(cx.allocator, separator);
        try header_row.appendChild(cx.allocator, try ui.box(cx, .{ .width = .fill(), .min_width = 0 }, .{}));

        const actions = try ui.box(cx, .{
            .direction = .row,
            .align_items = .center,
            .justify = .end,
            .gap = S.floating_header_gap,
            .flex_shrink = 0,
        }, .{});
        actions.meta.ownership.meta.test_id = "notes.floating.actions";
        const editing = try ui.box(cx, S.floatingIslandAction(), .{});
        editing.meta.ownership.meta.component_name = "WorkspaceGlass";
        editing.meta.ownership.meta.test_id = "notes.floating.editing";
        editing.setDisplay(.none);
        try editing.children.ensureUnusedCapacity(cx.allocator, 6);
        try actions.appendChild(cx.allocator, editing);
        const document = try ui.box(cx, S.floatingIslandAction(), .{});
        document.meta.ownership.meta.component_name = "WorkspaceGlass";
        document.meta.ownership.meta.test_id = "notes.floating.document";
        try actions.appendChild(cx.allocator, document);
        const document_tools = try ui.box(cx, .{ .direction = .row, .align_items = .center }, .{});
        try document_tools.children.ensureUnusedCapacity(cx.allocator, 1);
        try document.appendChild(cx.allocator, document_tools);
        const directory_tools = try ui.box(cx, .{ .direction = .row, .gap = 2, .align_items = .center, .flex_shrink = 0 }, .{});
        try directory_tools.children.ensureUnusedCapacity(cx.allocator, 2);
        try document.appendChild(cx.allocator, directory_tools);
        const window_tools = try ui.box(cx, S.floatingIslandAction(), .{});
        window_tools.meta.ownership.meta.component_name = "WorkspaceGlass";
        window_tools.meta.ownership.meta.test_id = "notes.floating.window";
        try actions.appendChild(cx.allocator, window_tools);
        const more = try ui.box(cx, S.floatingIslandAction(), .{});
        more.meta.ownership.meta.component_name = "WorkspaceGlass";
        more.setDisplay(.none);
        try header_row.appendChild(cx.allocator, more);
        try header_row.appendChild(cx.allocator, actions);
        input.protect(cx, actions);
        const content = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_height = 0 }, .{});
        try root.appendChild(cx.allocator, content);
        const sidebar_root = try ui.box(cx, .{
            .position = .absolute,
            .display = .none,
            .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } },
            .width = .{ .px = 0 },
            .height = .{ .px = 0 },
            .direction = .column,
            .hit_behavior = .@"opaque",
            .overflow = .hidden,
        }, .{});
        sidebar_root.setStyleInline(cx.allocator, S.floatingSurface());
        @import("../../ui/layer_materials.zig").card(sidebar_root, .overlay);
        sidebar_root.meta.ownership.meta.test_id = "notes.floating.sidebar";
        const sidebar_slot = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_height = 0 }, .{});
        sidebar_slot.meta.ownership.meta.test_id = "notes.floating.sidebar.web";
        try sidebar_root.appendChild(cx.allocator, sidebar_slot);
        const sidebar_grip = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 }, .bottom = .{ .px = 0 } },
            .width = .{ .px = 5 },
            .height = .fill(),
            .cursor = .ew_resize,
            .hit_behavior = .@"opaque",
            .z_index = 4,
        }, .{});
        sidebar_grip.meta.ownership.meta.test_id = "notes.floating.sidebar.resize";
        try sidebar_root.appendChild(cx.allocator, sidebar_grip);
        const self = try scope.createState(View, .{
            .cx = cx,
            .workspace = workspace,
            .parent = parent,
            .clip = clip,
            .root = root,
            .sidebar_root = sidebar_root,
            .sidebar_slot = sidebar_slot,
            .title = title,
            .title_icon = title_icon,
            .header = header,
            .header_row = header_row,
            .actions = actions,
            .window_tools = window_tools,
            .more = more,
            .content = content,
            .header_slots = .{
                .breadcrumb = breadcrumb,
                .separator = separator,
                .editing = editing,
                .document = document_tools,
                .directory = directory_tools,
                .panel_root = root,
                .sidebar_root = sidebar_root,
                .sidebar_slot = sidebar_slot,
                .sidebar_grip = sidebar_grip,
                .compact_actions = actions,
            },
            .theme_version = cx.theme_version,
        });
        _ = try ui.interaction.drag.Binding.attach(scope, cx, sidebar_grip, .{ .axis = .horizontal, .activation_distance = 1, .active_cursor = .ew_resize }, View.resizeSidebar, self);
        self.header_slots.open_in_tab = cx.on(View, self, requestTab);
        const expand = try ui.widgets.Button(.{ .a11y_label = "展开笔记工具", .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.ellipsis, .icon_size = @as(f32, 16), .base_style = S.tool(), .on_click = cx.on(View, self, expandTools) }).mount(scope, cx);
        expand.meta.ownership.meta.test_id = "notes.floating.expand";
        expand.setPointerDownFocus(.preserve);
        if (expand.behavior.interaction.a11y) |*a11y| a11y.expanded = false;
        try more.appendChild(cx.allocator, expand);
        const open = try ui.widgets.Button(.{ .a11y_label = "在页签中打开", .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.external_link, .icon_size = @as(f32, 16), .base_style = S.tool(), .on_click = cx.on(View, self, requestTab) }).mount(scope, cx);
        open.meta.ownership.meta.test_id = "notes.floating.open-tab";
        const open_hint = try ui.widgets.Tooltip(.{ .text = "在页签中打开" }).mount(scope, cx);
        try open_hint.trigger.appendChild(cx.allocator, open);
        try window_tools.appendChild(cx.allocator, open_hint.wrapper);
        const close = try ui.widgets.Button(.{ .a11y_label = "收起笔记", .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = @as(f32, 16), .base_style = S.tool(), .on_click = cx.on(View, self, requestHide) }).mount(scope, cx);
        close.meta.ownership.meta.test_id = "notes.floating.close";
        const close_text = try scope.createText("收起笔记", .{});
        const close_hint = try ui.widgets.Tooltip(.{ .text = close_text }).mount(scope, cx);
        const shortcut = @import("../../ui/control_hint.zig").Shortcut{ .map = &workspace.app_config.keys, .action = .notes_float, .label = "收起笔记" };
        try shortcut.bind(scope, close_hint, close_text);
        try close_hint.trigger.appendChild(cx.allocator, close);
        try window_tools.appendChild(cx.allocator, close_hint.wrapper);
        input.protect(cx, root);
        input.protect(cx, sidebar_root);
        try clip.appendChild(cx.allocator, root);
        self.surface = try Surface.mount(cx, scope, clip, .{ .coverage = root });
        self.sidebar_surface = try Surface.mount(cx, scope, sidebar_root, .{ .coverage = sidebar_root });
        try parent.appendChild(cx.allocator, clip);
        try parent.appendChild(cx.allocator, sidebar_root);
        self.reveal.snap(cx, false);
        self.sidebar_reveal.snap(cx, false);
        workspace.notes_float_surface = root;
        workspace.notes_float_sidebar = sidebar_root;
        workspace.dismiss_notes_float = cx.on(View, self, dismissOnContentPress);
        return self;
    }

    fn resizeSidebar(event: ui.interaction.drag.Event, raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        switch (event.phase) {
            .start => {
                self.sidebar_drag_start_width = self.sidebar_width;
            },
            .move, .end => {
                self.sidebar_width = std.math.clamp(self.sidebar_drag_start_width - event.delta.x, 200.0, 320.0);
                self.cx.requestRedraw();
            },
            .cancel => {
                self.sidebar_width = self.sidebar_drag_start_width;
                self.cx.requestRedraw();
            },
        }
    }

    pub fn tab(self: *View) ?*SessionTab {
        for (self.workspace.tabs.items) |candidate| {
            if (!candidate.closing and std.mem.eql(u8, candidate.plugin_protocol_id, plugin.id)) return candidate;
        }
        return null;
    }

    fn isActive(self: *View, candidate: *SessionTab) bool {
        const index = self.workspace.active_tab orelse return false;
        return self.workspace.tabs.items[index] == candidate;
    }

    pub fn openTab(self: *View, host: *ApplicationHost) !void {
        if (host.detached_quick_content != null) {
            self.requestTab();
            return;
        }
        try host.openSingletonQuickContent(plugin.id, plugin.payload);
        if (self.tab()) |existing| {
            if (existing.plugin_floating_root == null) _ = notes_view.focus(existing.plugin_renderer.?);
        }
    }

    pub fn toggle(self: *View, host: *ApplicationHost) !void {
        if (self.tab()) |existing| if (self.isActive(existing)) {
            _ = notes_view.focus(existing.plugin_renderer.?);
            return;
        };
        if (self.want_visible) {
            self.requestHide();
            return;
        }
        if (self.workspace.active_tab == null and self.workspace.active_group_view == null) return self.openTab(host);
        self.want_visible = true;
        self.cx.requestRedraw();
    }

    pub fn openSource(self: *View, host: *ApplicationHost, source: @import("queries.zig").SourceRef) !void {
        self.pending_source = source;
        if (self.workspace.active_tab != null or self.workspace.active_group_view != null) {
            const active_notes = if (self.tab()) |candidate| self.isActive(candidate) else false;
            if (!active_notes) self.want_visible = true;
        } else try self.openTab(host);
        self.cx.requestRedraw();
    }

    pub fn openNoteInTab(self: *View, host: *ApplicationHost, key: model.NoteKey) !void {
        self.pending_note = key;
        if (self.detached != null) {
            self.requestTab();
        } else if (self.tab()) |existing| {
            if (existing.plugin_floating_root != null) {
                self.hide();
            }
            self.workspace.activateTabId(existing.tab_id);
            if (existing.plugin_renderer) |renderer| {
                if (notes_view.openNote(renderer, key)) self.pending_note = null;
                _ = notes_view.focus(renderer);
            }
        } else {
            try self.openTab(host);
        }
        self.cx.requestRedraw();
    }

    pub fn focusOwner(self: *View, host: *ApplicationHost, owner: SessionHandle) bool {
        if (self.detached) |mounted| {
            if (host.detached_quick_content) |detached| if (detached.handle.eql(owner)) {
                self.want_visible = true;
                if (!self.workspace.notes_window_visible) {
                    self.focus_on_reveal = owner;
                    return true;
                }
                if (self.detached_visible) {
                    self.surface.activate();
                    _ = notes_view.focus(mounted.instance);
                }
                self.cx.requestRedraw();
                return true;
            };
        }
        const candidate = self.tab() orelse return false;
        if (!candidate.content_owner.session.eql(owner)) return false;
        const renderer = candidate.plugin_renderer orelse return false;
        if (!self.workspace.notes_window_visible) {
            self.focus_on_reveal = owner;
            return true;
        }
        if (candidate.plugin_floating_root != null) {
            self.surface.activate();
        } else {
            self.workspace.activateTabId(candidate.tab_id);
        }
        return notes_view.focus(renderer);
    }

    fn requestTab(self: *View) void {
        self.want_tab = true;
        self.cx.requestRedraw();
    }

    fn requestHide(self: *View) void {
        self.want_visible = false;
        self.cx.requestRedraw();
    }

    fn expandTools(self: *View) void {
        self.tools_expanded = true;
        self.cx.requestRedraw();
    }

    fn toolsOwnOverlay(self: *View) bool {
        for (self.cx.overlay_stack.layers) |entry| {
            const layer = entry orelse continue;
            if (layer.suspended or layer.state == .exiting or layer.config.tier == .tooltip) continue;
            const trigger = self.cx.node_registry.resolve(layer.trigger_handle orelse continue, null) orelse continue;
            if (input.containsPress(self.cx, self.actions, trigger)) return true;
        }
        return false;
    }

    pub fn dismissOnOutsidePress(self: *View, target: *ui.Node) void {
        if (self.clip.style.display == .none or
            input.containsPress(self.cx, self.root, target) or
            input.containsPress(self.cx, self.sidebar_root, target)) return;
        const in_history = if (self.workspace.history_card_host) |host| target.isDescendantOf(host) else false;
        const in_sidebar = if (self.workspace.sidebar_chrome) |sidebar|
            !target.isDescendantOf(sidebar.window_controls) and input.containsPress(self.cx, sidebar.root, target)
        else
            target.isDescendantOf(self.workspace.sidebar_list);
        if (target.isDescendantOf(self.workspace.terminal_area) or in_history or in_sidebar) self.dismissOnContentPress();
    }

    fn dismissOnContentPress(self: *View) void {
        if (self.workspace.notes_window_visible and self.clip.style.display != .none) self.requestHide();
    }

    fn activeInstance(self: *View) ?contract.RendererInstance {
        if (self.detached) |mounted| return mounted.instance;
        const id = self.floated_tab orelse return null;
        const candidate = self.workspace.sessionTab(id) orelse return null;
        return candidate.plugin_renderer;
    }

    pub fn isVisible(self: *const View) bool {
        return self.workspace.notes_window_visible and self.clip.style.display != .none and !self.closing_animation;
    }

    pub fn focused(self: *View) ?contract.RendererInstance {
        if (!self.workspace.notes_window_visible or self.clip.style.display == .none) return null;
        const instance = self.activeInstance() orelse return null;
        if (notes_view.hasNativeFocus(instance)) return instance;
        const node = self.cx.focus_manager.getFocused() orelse return null;
        if (!input.containsPress(self.cx, self.root, node) and !input.containsPress(self.cx, self.sidebar_root, node)) return null;
        return instance;
    }

    pub fn escape(self: *View) bool {
        const instance = self.focused() orelse return false;
        if (notes_view.isFloatingSidebarOpen(instance)) {
            notes_view.setFloatingSidebarOpen(instance, false);
            _ = notes_view.focus(instance);
            return true;
        }
        self.requestHide();
        return true;
    }

    pub fn prepareQuit(self: *View, host: *ApplicationHost) !void {
        if (self.detached) |mounted| {
            if (mounted.instance.vtable.prepare_close) |prepare| prepare(mounted.instance.context) catch |err| {
                self.want_visible = true;
                self.cx.requestRedraw();
                return err;
            };
        }
        try host.closeDetachedQuickContent();
        if (self.detached) |mounted| mounted.destroy(self.cx);
        self.detached = null;
        self.detached_visible = false;
        self.hide();
    }

    pub fn failRequest(self: *View, host: *ApplicationHost) void {
        self.want_tab = false;
        if (self.detached == null) {
            host.closeDetachedQuickContent() catch {};
            self.hide();
        }
    }

    pub fn tick(self: *View, host: *ApplicationHost) !bool {
        if (!self.workspace.notes_window_visible) return false;
        defer self.deliverSource();
        if (self.floated_tab) |id| {
            const candidate = self.workspace.sessionTab(id);
            if (candidate == null or candidate.?.closing) {
                self.hide();
                return true;
            }
        }
        if (self.want_tab) {
            if (self.detached) |mounted| {
                try host.promoteDetachedQuickContent(mounted);
                notes_view.setFloatingMotion(mounted.instance, .{});
                notes_view.setFloatingHeader(mounted.instance, null);
                self.detached = null;
                self.detached_visible = false;
                self.want_tab = false;
                self.hide();
                _ = notes_view.focus(mounted.instance);
                return true;
            }
            if (host.detached_quick_content == null) {
                self.want_tab = false;
                self.hide();
                try self.openTab(host);
                return true;
            }
        }
        if (self.tab()) |existing| if (self.isActive(existing)) {
            if (self.floated_tab != null) {
                self.hide();
                _ = notes_view.focus(existing.plugin_renderer.?);
                return true;
            }
        };
        if (!self.want_visible and !self.want_tab) {
            const was_visible = self.clip.style.display != .none;
            if (!was_visible) return false;
            if (!self.closing_animation) {
                self.beginClosing();
            }
            const frame = self.reveal.step(self.cx, false);
            if (frame.moving) {
                _ = self.syncFrame();
                self.applyMotion(frame);
                return true;
            }
            self.hide();
            return true;
        }
        if (self.closing_animation) {
            self.closing_animation = false;
            self.root.setHitTestVisible(true);
            if (self.detached != null) self.setDetachedVisibility(true);
        }
        var changed = self.syncFrame();
        if (self.tab()) |existing| {
            if (self.floated_tab == null) {
                const instance = existing.plugin_renderer orelse return error.ContentUnavailable;
                const content = notes_view.rootNode(instance) orelse return error.ContentUnavailable;
                self.setDisplay(true);
                try self.workspace.floatPluginContent(existing, content, self.content);
                notes_view.setFloatingHeader(instance, self.header_slots);
                self.floated_tab = existing.id;
                self.surface.activate();
                self.cx.dispatcher.cancelScrollGesture();
                _ = notes_view.focus(instance);
                changed = true;
            }
        } else {
            self.floated_tab = null;
            if (self.detached == null) {
                if (host.detached_quick_content == null) {
                    host.openDetachedQuickContent(plugin.id, plugin.payload) catch |err| switch (err) {
                        error.ContentOpening => return false,
                        else => return err,
                    };
                    self.cx.requestRedraw();
                }
                const mounted = (try host.mountDetachedQuickContent()) orelse return false;
                errdefer mounted.destroy(self.cx);
                try self.content.appendChild(self.cx.allocator, mounted.root);
                notes_view.setFloatingHeader(mounted.instance, self.header_slots);
                self.detached = mounted;
            }
            if (!self.detached_visible and self.want_visible) {
                self.setDisplay(true);
                self.setDetachedVisibility(true);
                self.surface.activate();
                self.cx.dispatcher.cancelScrollGesture();
                _ = notes_view.focus(self.detached.?.instance);
                changed = true;
            }
            if (self.want_tab) self.cx.requestRedraw();
        }
        if (changed) _ = self.syncFrame();
        if (self.clip.style.display != .none and self.want_visible) {
            const frame = self.reveal.step(self.cx, true);
            if (frame.moving or self.motion_active) {
                self.applyMotion(frame);
                self.motion_active = frame.moving;
            }
            if (self.syncSidebar()) changed = true;
        }
        return changed;
    }

    fn setWebHeaderMerged(self: *View, merged: bool) bool {
        if (self.web_header_merged == merged) return false;
        self.web_header_merged = merged;
        self.header.setDisplay(if (merged) .none else .flex);
        return true;
    }

    fn syncSidebar(self: *View) bool {
        var changed = false;
        const instance = self.activeInstance();
        const want_sidebar = self.want_visible and !self.closing_animation and self.clip.style.display != .none and
            if (instance) |inst| notes_view.isFloatingSidebarOpen(inst) else false;
        if (want_sidebar) {
            if (self.sidebar_closing) {
                self.sidebar_closing = false;
                self.sidebar_root.setHitTestVisible(true);
            }
            if (self.sidebar_root.style.display == .none) {
                self.sidebar_root.setDisplay(.flex);
                self.sidebar_root.setHitTestVisible(true);
                self.sidebar_surface.activate();
                changed = true;
            } else if (self.surface.handle != null) {
                if (self.sidebar_surface.handle == null or self.sidebar_root.style.z_index() <= self.clip.style.z_index()) {
                    self.sidebar_surface.activate();
                }
            }
            const frame = self.sidebar_reveal.step(self.cx, true);
            if (frame.moving or self.sidebar_motion_active) {
                self.applySidebarMotion(frame);
                self.sidebar_motion_active = frame.moving;
                if (frame.moving) changed = true;
            }
        } else if (self.sidebar_root.style.display != .none) {
            if (!self.sidebar_closing) {
                self.sidebar_closing = true;
                self.sidebar_motion_active = true;
                self.sidebar_surface.deactivate();
                self.sidebar_root.setHitTestVisible(false);
            }
            const frame = self.sidebar_reveal.step(self.cx, false);
            if (frame.moving) {
                self.applySidebarMotion(frame);
                changed = true;
            } else {
                self.hideSidebarImmediate();
                changed = true;
            }
        }
        return changed;
    }

    fn forwardSidebarMotion(self: *View, m: notes_view.FloatingMotion) void {
        if (self.floated_tab) |id| {
            if (self.workspace.sessionTab(id)) |candidate| {
                if (candidate.plugin_renderer) |instance| notes_view.setFloatingSidebarMotion(instance, m);
            }
        } else if (self.detached) |mounted| {
            notes_view.setFloatingSidebarMotion(mounted.instance, m);
        }
    }

    fn applySidebarMotion(self: *View, frame: motion.Reveal.Frame) void {
        const reduced = motion.reduced(self.cx);
        const slide_px: f32 = if (reduced) 0 else 12.0;
        const scale: f32 = if (reduced) 1 else 0.985 + 0.015 * frame.eased;
        const tx = (1 - frame.eased) * slide_px;
        motion.applyCompositeMotion(self.sidebar_root, self.cx.allocator, frame.eased, tx, 0, scale, frame.moving);
        self.forwardSidebarMotion(.{
            .opacity = frame.eased,
            .translate_x = tx,
            .scale = scale,
            .active = @intFromBool(frame.moving),
        });
    }

    fn hideSidebarImmediate(self: *View) void {
        self.sidebar_closing = false;
        self.sidebar_motion_active = false;
        self.sidebar_reveal.snap(self.cx, false);
        self.sidebar_surface.deactivate();
        motion.applyCompositeMotion(self.sidebar_root, self.cx.allocator, 1, 0, 0, 1, false);
        self.forwardSidebarMotion(.{});
        self.sidebar_root.setDisplay(.none);
    }

    fn syncFrame(self: *View) bool {
        var changed = false;
        const slot = (self.workspace.content_stack orelse self.workspace.terminal_area).globalRect();
        const parent = self.parent.globalRect();
        const instance = self.activeInstance();
        const uses_web = if (instance) |inst| notes_view.usesWebEditor(inst) else false;
        if (self.setWebHeaderMerged(uses_web)) changed = true;
        const doc_width = panelWidth(self.cx.viewport.width, slot.w);
        const frame: @TypeOf(self.frame) = .{ .x = slot.x - parent.x, .y = slot.y - parent.y, .w = slot.w, .h = slot.h };
        if (!std.meta.eql(frame, self.frame)) {
            self.frame = frame;
            self.clip.setStyleInline(self.cx.allocator, .{
                .inset = .{ .left = .{ .px = frame.x }, .top = .{ .px = frame.y } },
                .width = .{ .px = frame.w },
                .height = .{ .px = frame.h },
            });
            changed = true;
        }
        if (!std.meta.eql(self.root.style.width, ui.Sizing{ .px = doc_width })) {
            self.root.setStyle(self.cx.allocator, .width, .{ .px = doc_width });
            changed = true;
        }
        const doc_right = frame.x + frame.w;
        const doc_left = doc_right - doc_width;
        const metrics = S.shell_styles.layoutMetrics();
        const srect = sidebarRect(doc_left, frame.y, frame.h, self.cx.viewport.width, metrics.outer, metrics.gap, self.sidebar_width);
        const sframe: @TypeOf(self.sidebar_frame) = .{ .x = srect.x, .y = srect.y, .w = srect.w, .h = srect.h };
        if (!std.meta.eql(sframe, self.sidebar_frame)) {
            self.sidebar_frame = sframe;
            self.sidebar_root.setStyleInline(self.cx.allocator, .{
                .inset = .{ .left = .{ .px = sframe.x }, .top = .{ .px = sframe.y } },
                .width = .{ .px = sframe.w },
                .height = .{ .px = sframe.h },
            });
            changed = true;
        }
        const width = doc_width;
        const compact = width < S.floating_header_compact_width;
        const compact_changed = self.compact_tools != compact;
        const more_width = S.floating_island_height;
        if (compact_changed) {
            self.compact_tools = compact;
            self.tools_expanded = false;
            self.more.setDisplay(if (compact) .flex else .none);
            const parent_row = if (compact) self.header else self.header_row;
            parent_row.appendChild(self.cx.allocator, self.actions) catch unreachable;
            self.actions.setStyleInline(self.cx.allocator, .{
                .position = if (compact) .absolute else .relative,
                .inset = if (compact) .{
                    .top = .{ .px = S.floating_header_height },
                    .right = .{ .px = S.floating_header_gap },
                } else .{},
                .flex_wrap = if (compact) .wrap else .no_wrap,
                // Compact tools float over the document, so the row keeps a flat
                // plate from the theme instead of a forced opaque overlay.
                .background = if (compact) theme.current().overlay else ui.Color.TRANSPARENT,
                .padding = if (compact) .{ .left = 6, .right = 6, .top = 6, .bottom = 6 } else .{},
                .border = .{ .radius = if (compact) 14 else 0, .width = 0, .color = ui.Color.TRANSPARENT },
            });
            changed = true;
        }
        if (compact) {
            const tools_max = @max(0, width - 2 * S.floating_header_gap);
            if (@abs(self.actions.style.max_width() - tools_max) > 0.25) {
                self.actions.setStyle(self.cx.allocator, .max_width, tools_max);
                changed = true;
            }
            const more_rect = self.more.globalRect();
            const mouse_x = self.cx.mouse_x;
            const mouse_y = self.cx.mouse_y;
            const over_more = more_rect.w > 0 and more_rect.contains(mouse_x, mouse_y);
            if (over_more) {
                self.tools_expanded = true;
            } else if (self.tools_expanded and self.actions.style.display != .none and self.actions.globalRect().w > 0) {
                const tools_rect = self.actions.globalRect();
                // Bridge the vertical gap below the trigger so the pointer can
                // reach the tools without the row collapsing on the way down.
                const over_gap = mouse_x >= tools_rect.x and mouse_x <= more_rect.x + more_rect.w and
                    mouse_y >= more_rect.y + more_rect.h and mouse_y < tools_rect.y;
                const keyboard_focus = if (self.cx.focus_manager.getFocused()) |node|
                    self.cx.focus_manager.focus_visible and (node.isDescendantOf(self.actions) or node.isDescendantOf(self.more))
                else
                    false;
                self.tools_expanded = tools_rect.contains(mouse_x, mouse_y) or over_gap or keyboard_focus or self.toolsOwnOverlay();
            }
        } else if (compact_changed) {
            self.actions.setStyle(self.cx.allocator, .max_width, std.math.inf(f32));
        }
        const display: @TypeOf(self.actions.style.display) = if (!compact or self.tools_expanded) .flex else .none;
        if (self.actions.style.display != display) {
            self.actions.setDisplay(display);
            if (self.more.children.items[0].behavior.interaction.a11y) |*a11y| a11y.expanded = compact and self.tools_expanded;
            changed = true;
        }
        // Only the ellipsis occupies the first row in compact mode.
        const tools_width = if (compact) more_width else self.actions.globalRect().w;
        const breadcrumb_max = @max(0, width - S.floating_header_padding - 2 * S.floating_header_gap - tools_width);
        const breadcrumb = self.header_slots.breadcrumb;
        if (@abs(breadcrumb.style.max_width() - breadcrumb_max) > 0.25) {
            breadcrumb.setStyle(self.cx.allocator, .max_width, breadcrumb_max);
            changed = true;
        }
        if (compact_changed or self.theme_version != self.cx.theme_version) {
            self.theme_version = self.cx.theme_version;
            const colors = theme.current();
            self.root.setStyleInline(self.cx.allocator, S.floatingSurface());
            self.sidebar_root.setStyleInline(self.cx.allocator, S.floatingSurface());
            self.header.setStyleInline(self.cx.allocator, S.floatingHeader());
            self.title.setTextColor(colors.fg_2);
            @import("../../ui/session_icon.zig").refreshHostTint(self.title_icon);
            // Flat header controls: the shell owns the only glass plate.
            for ([_]struct { node: *ui.Node, style: ui.BoxStyle }{
                .{ .node = breadcrumb, .style = S.floatingIsland() },
                .{ .node = self.more, .style = S.floatingIslandAction() },
                .{ .node = self.header_slots.editing, .style = S.floatingIslandAction() },
                .{ .node = self.header_slots.document.parent.?, .style = S.floatingIslandAction() },
                .{ .node = self.window_tools, .style = S.floatingIslandAction() },
            }) |island| island.node.setStyleInline(self.cx.allocator, .{ .background = island.style.background, .border = island.style.border });
            self.actions.setStyleInline(self.cx.allocator, .{ .background = if (compact) colors.overlay else ui.Color.TRANSPARENT });
        }
        return changed;
    }

    fn deliverSource(self: *View) void {
        if (self.pending_note) |key| {
            if (self.tab()) |candidate| {
                if (candidate.plugin_renderer) |renderer| {
                    if (notes_view.openNote(renderer, key)) self.pending_note = null;
                }
            }
        }
        const source = self.pending_source orelse return;
        const instance: ?contract.RendererInstance = if (self.detached_visible)
            self.detached.?.instance
        else if (self.floated_tab) |id|
            if (self.workspace.sessionTab(id)) |candidate| candidate.plugin_renderer else null
        else if (self.tab()) |candidate|
            if (self.isActive(candidate)) candidate.plugin_renderer else null
        else
            null;
        if (instance) |renderer| {
            if (notes_view.openSource(renderer, source)) self.pending_source = null;
        }
    }

    fn beginClosing(self: *View) void {
        const restore = self.focused() != null;
        if (self.activeInstance()) |inst| notes_view.setFloatingSidebarOpen(inst, false);
        self.hideSidebarImmediate();
        self.closing_animation = true;
        self.motion_active = true;
        self.surface.deactivate();
        self.root.setHitTestVisible(false);
        self.setDetachedVisibility(false);
        if (restore) if (self.workspace.active_tab) |index| {
            const active = self.workspace.tabs.items[index];
            self.cx.setFocus(if (active.terminal) |terminal| terminal.root else active.root);
        };
    }

    fn forwardMotion(self: *View, m: notes_view.FloatingMotion) void {
        if (self.floated_tab) |id| {
            if (self.workspace.sessionTab(id)) |candidate| {
                if (candidate.plugin_renderer) |instance| notes_view.setFloatingMotion(instance, m);
            }
        } else if (self.detached) |mounted| {
            notes_view.setFloatingMotion(mounted.instance, m);
        }
    }

    fn applyMotion(self: *View, frame: motion.Reveal.Frame) void {
        const reduced = motion.reduced(self.cx);
        const width = self.root.style.width.px;
        const slide_px: f32 = if (reduced) 0 else @min(44.0, @max(16.0, width * 0.08));
        const scale: f32 = if (reduced) 1 else 0.985 + 0.015 * frame.eased;
        const tx = (1 - frame.eased) * slide_px;
        motion.applyCompositeMotion(self.root, self.cx.allocator, frame.eased, tx, 0, scale, frame.moving);
        self.forwardMotion(.{
            .opacity = frame.eased,
            .translate_x = tx,
            .scale = scale,
            .active = @intFromBool(frame.moving),
        });
    }

    pub fn hide(self: *View) void {
        const restore = self.focused() != null;
        if (self.activeInstance()) |inst| notes_view.setFloatingSidebarOpen(inst, false);
        self.hideSidebarImmediate();
        self.want_visible = false;
        self.tools_expanded = false;
        self.focus_on_reveal = null;
        self.closing_animation = false;
        self.motion_active = false;
        self.reveal.snap(self.cx, false);
        _ = self.setWebHeaderMerged(false);
        motion.applyCompositeMotion(self.root, self.cx.allocator, 1, 0, 0, 1, false);
        self.forwardMotion(.{});
        self.setDisplay(false);
        if (self.floated_tab) |id| {
            if (self.workspace.sessionTab(id)) |candidate| {
                if (candidate.plugin_renderer) |instance| notes_view.setFloatingHeader(instance, null);
                self.workspace.dockPluginContent(candidate);
            }
            self.floated_tab = null;
        }
        self.setDetachedVisibility(false);
        if (restore) if (self.workspace.active_tab) |index| {
            const active = self.workspace.tabs.items[index];
            self.cx.setFocus(if (active.terminal) |terminal| terminal.root else active.root);
        };
    }

    fn setDisplay(self: *View, visible: bool) void {
        if (!visible) self.surface.deactivate();
        const display: @TypeOf(self.root.style.display) = if (visible) .flex else .none;
        self.clip.setDisplay(display);
        self.root.setDisplay(display);
        if (visible) self.root.setHitTestVisible(true);
    }

    fn setDetachedVisibility(self: *View, visible: bool) void {
        if (self.detached_visible == visible) return;
        self.detached_visible = visible;
        self.syncDetachedPresentation();
    }

    pub fn setWindowVisible(self: *View, host: *ApplicationHost, visible: bool) void {
        if (!self.workspace.setNotesWindowVisible(visible)) return;
        if (self.detached_visible) self.syncDetachedPresentation();
        if (!visible) return;
        if (self.focus_on_reveal) |owner| {
            self.focus_on_reveal = null;
            _ = self.focusOwner(host, owner);
        }
        if (self.want_visible or self.want_tab or self.pending_source != null or self.pending_note != null) self.cx.requestRedraw();
    }

    pub fn advanceBackgroundWork(self: *View) void {
        const now_ns = std.Io.Clock.awake.now(self.cx.io).toNanoseconds();
        if (self.detached) |mounted| notes_view.advanceBackgroundWork(mounted.instance, now_ns);
        if (self.tab()) |candidate| {
            if (candidate.plugin_renderer) |renderer| notes_view.advanceBackgroundWork(renderer, now_ns);
        }
    }

    pub fn notifyCommitted(self: *View) void {
        if (self.detached) |mounted| notes_view.notifyCommitted(mounted.instance);
        if (self.tab()) |candidate| {
            if (candidate.plugin_renderer) |renderer| notes_view.notifyCommitted(renderer);
        }
    }

    fn syncDetachedPresentation(self: *View) void {
        if (self.detached) |mounted| {
            const state: contract.ContentPresentation = if (!self.detached_visible) .hidden else if (!self.workspace.notes_window_visible) .occluded else .active;
            if (mounted.instance.vtable.presentation_changed) |notify| notify(mounted.instance.context, state);
        }
    }
};

test "notes floating width follows the entire window and clamps to the connection slot" {
    try std.testing.expectApproxEqAbs(@as(f32, 960), panelWidth(1440, 1154), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 573.333), panelWidth(860, 592), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 500), panelWidth(860, 500), 0.001);
}

test "notes floating sidebar extends leftward without moving the document card and clamps on narrow viewports" {
    const wide = sidebarRect(474, 40, 854, 1440, 6, 8, 240);
    try std.testing.expectApproxEqAbs(@as(f32, 226), wide.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 240), wide.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 474 - 8), wide.x + wide.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 40), wide.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 854), wide.h, 0.001);

    const medium = sidebarRect(335, 40, 720, 1024, 6, 8, 238);
    try std.testing.expectApproxEqAbs(@as(f32, 89), medium.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 238), medium.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 335 - 8), medium.x + medium.w, 0.001);

    const narrow = sidebarRect(227, 40, 500, 700, 6, 8, 240);
    try std.testing.expectApproxEqAbs(@as(f32, 6), narrow.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 240), narrow.w, 0.001);
}
