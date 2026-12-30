//! Sidebar widgets. Callbacks capture identities in the host; this view owns
//! only copied display strings and transient interaction state.
const std = @import("std");
const ui = @import("ui");
pub const styles = @import("sidebar_styles.zig");
const S = styles;
const keys = @import("../config/keybindings.zig");
const shell = @import("shell_styles.zig");
const search_glass = @import("search_glass.zig");
const T = S.theme;
const header_icon_size: f32 = 17;
const new_menu_width: f32 = 144;
const new_menu_height: f32 = 103;
const group_menu_height: f32 = 211;
pub const GroupRef = @import("../config/asset_actions.zig").GroupRef;
pub const GroupAction = enum { new_host, rename, color, toggle_collapsed, delete_empty };
pub const Bridge = struct {
    context: ?*anyopaque = null,
    set_anchor: ?*const fn (?*anyopaque, ui.ComputedRect) void = null,
    new_host: ?*const fn (?*anyopaque, ?GroupRef) void = null,
    new_group: ?*const fn (?*anyopaque) void = null,
    group_action: ?*const fn (?*anyopaque, GroupRef, GroupAction) void = null,
};
pub const Actions = struct {
    shortcuts: ?*const keys.Map = null,
    context: *anyopaque,
    /// Retained for callers that still route the shortcut; the visible control
    /// now lives on the fixed title bar (see RailToggle).
    collapse: *const fn (*anyopaque) void,
    search_changed: ui.Handler([]const u8),
    bridge: Bridge,
    local: ?*const fn (*anyopaque) void = null,
};
pub const View = struct {
    cx: *ui.Cx,
    root: *ui.Node,
    full: *ui.Node,
    empty: *ui.Node,
    list: *ui.Node,
    viewport: *ui.Node,
    list_visible: bool = false,
    title: *ui.Node,
    title_icon: *ui.Node,
    menu_title: *ui.Node = undefined,
    empty_icon: *ui.Node = undefined,
    empty_title: *ui.Node = undefined,
    empty_explanation: *ui.Node = undefined,
    search_box: *ui.Node,
    search: ui.widgets.input.InputResult,
    search_button: *ui.Node,
    search_hint: ui.widgets.popover.PopoverResult,
    search_clear: *ui.Node,
    /// While the pointer remains inside this docked slot, hover re-hit and
    /// focus restoration must not reopen a hint dismissed by a toggle.
    search_hint_leave_rect: ?ui.ComputedRect = null,
    header_leading: *ui.Node,
    header: *ui.Node,
    /// Immersive-chrome copy of the show/hide control. The fixed title bar owns
    /// the docked copy; only one of them is ever laid out.
    window_controls: *ui.Node,
    immersive: bool = false,
    search_open: bool = false,
    search_available: bool = true,
    search_start_ms: f64 = 0,
    search_start_width: f32 = 24,
    search_width: f32 = 24,
    search_animating: bool = false,
    search_value: *ui.Signal([]const u8),
    footer: *ui.Node,
    new_menu: ui.widgets.popover.PopoverResult,
    actions: Actions,
    tint: *ui.Signal(?ui.Color),
    hover: *ui.Signal(?ui.BoxStyle),
    host_disabled: *ui.Signal(bool),
    group_disabled: *ui.Signal(bool),

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, list: *ui.Node, actions: Actions) !*View {
        const root = try ui.boxStyled(cx, S.panel, .{});
        shell.markGlass(root);
        root.meta.ownership.meta.test_id = "workspace.sidebar";
        root.setStyleInline(cx.allocator, .{ .hit_roles = .{ .pointer = true } });
        const full = try ui.box(cx, S.full(), .{});
        try root.appendChild(cx.allocator, full);
        const header = try ui.box(cx, S.header(), .{});
        header.meta.ownership.meta.test_id = "sidebar.header";
        header.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try full.appendChild(cx.allocator, header);
        const header_leading = try ui.box(cx, .{ .width = .{ .grow = .{ .min = header_icon_size } }, .min_width = header_icon_size, .direction = .row, .align_items = .center, .gap = header.style.gap }, .{});
        try header.appendChild(cx.allocator, header_leading);
        const title_icon = try ui.iconTint(cx, ui.icons.get("server").?, S.headerIconInk(), S.icon(header_icon_size));
        try header_leading.appendChild(cx.allocator, title_icon);
        const title = try text(cx, header_leading, "主机与连接", 13, 700, false);
        title.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0 });
        const tint = try scope.createSignal(?ui.Color, T.current().fg_2);
        const hover = try scope.createSignal(?ui.BoxStyle, .{ .background = T.states().hover });
        const host_disabled = try scope.createSignal(bool, actions.bridge.new_host == null);
        const group_disabled = try scope.createSignal(bool, actions.bridge.new_group == null);
        const new_menu = try ui.widgets.Popover(.{ .group = @import("floating_surface.zig").workspace_popup, .trigger = .click, .position = .bottom_start, .close_on_escape = true, .close_on_outside_click = true, .width = new_menu_width, .max_width = new_menu_width, .max_height = @as(f32, new_menu_height) }).mount(scope, cx);
        var new_menu_style = S.menu(new_menu_height);
        new_menu_style.width = .{ .px = new_menu_width };
        new_menu.content.setStyleInline(cx.allocator, new_menu_style);
        new_menu.content.meta.ownership.meta.test_id = "sidebar.new.menu";
        const plus = try iconButton(cx, scope, "plus", "新建", "sidebar.new", S.headerAction(), tint, hover, null, null);
        try new_menu.trigger.appendChild(cx.allocator, try hint(cx, scope, plus, "新建", .right));
        const search_value = try scope.createText("", .{});
        const search = try mountSearchInput(cx, scope, search_value, actions.search_changed, "sidebar.search");
        search.node.setDisplay(.none);
        const search_box = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .justify = .end, .border = .{ .radius = 8 }, .min_width = 0, .overflow = .hidden, .flex_shrink = 0 }, .{});
        shell.markGlass(search_box);
        search_box.meta.ownership.meta.test_id = "sidebar.search.well";
        const viewport = try ui.widgets.ScrollArea(.{}).mount(scope, cx);
        viewport.container.meta.ownership.meta.test_id = "sidebar.viewport";
        viewport.container.setStyleInline(cx.allocator, S.viewport());
        viewport.content.setStyleInline(cx.allocator, .{ .direction = .column, .width = .fill() });
        list.setStyleInline(cx.allocator, S.list());
        try viewport.content.appendChild(cx.allocator, list);
        try full.appendChild(cx.allocator, viewport.container);
        const self = try scope.createState(View, .{ .cx = cx, .root = root, .full = full, .empty = undefined, .list = list, .viewport = viewport.container, .title = title, .title_icon = title_icon, .header = header, .window_controls = undefined, .search_box = search_box, .search = search, .search_button = undefined, .search_hint = undefined, .search_clear = undefined, .header_leading = header_leading, .search_value = search_value, .footer = undefined, .new_menu = new_menu, .actions = actions, .tint = tint, .hover = hover, .host_disabled = host_disabled, .group_disabled = group_disabled });
        try search_box.appendChild(cx.allocator, search.node);
        const clear = try iconButton(cx, scope, "x", "清空搜索", "sidebar.search.clear", S.headerAction(), tint, hover, cx.on(View, self, View.clearSearch), null);
        // The hint shell owns the show/hide state; the button itself stays laid out.
        self.search_clear = try hint(cx, scope, clear, "清空搜索", .right);
        self.search_clear.setDisplay(.none);
        try search_box.appendChild(cx.allocator, self.search_clear);
        const search_button = try iconButton(cx, scope, "search", "搜索主机", "sidebar.search.toggle", S.headerAction(), tint, hover, cx.on(View, self, View.toggleSearch), null);
        self.search_button = search_button;
        self.search_hint = try mountHint(cx, scope, search_button, "搜索主机", .right, self);
        self.search_hint.content.meta.ownership.meta.test_id = "sidebar.search.hint";
        self.search_hint.wrapper.behavior.events.on_hover = cx.on(View, self, View.searchHintEnter);
        self.search_hint.wrapper.behavior.events.on_leave = cx.on(View, self, View.searchHintLeave);
        try search_box.appendChild(cx.allocator, self.search_hint.wrapper);
        try header.appendChild(cx.allocator, search_box);
        // Immersive chrome lifts the fixed title bar out of the flow, so the
        // rail card runs to the window top and keeps its own show/hide control
        // there. Docked chrome hides this copy: the title bar owns the control.
        const collapse = try iconButton(cx, scope, "panel-left-close", "隐藏侧栏", "sidebar.collapse.card", S.headerAction(), tint, hover, ui.Cx.simpleHandler(actions.collapse, actions.context), null);
        const window_controls = try ui.box(cx, .{ .position = .absolute, .inset = .{ .top = .{ .px = 6 }, .right = .{ .px = 10 } }, .width = .{ .px = 24 }, .height = .{ .px = 24 } }, .{});
        const collapse_hint = try mountHint(cx, scope, collapse, "隐藏侧栏 ⌘B", .right, null);
        if (actions.shortcuts) |map| {
            try scope.createEffect(.{ .map = map, .open = collapse_hint.open.?, .label = collapse_hint.content.children.items[0], .cx = cx }, struct {
                fn update(ctx: anytype) void {
                    if (!ctx.open.get()) return;
                    var buffer: [96]u8 = undefined;
                    ctx.label.setTextContent(ctx.cx.allocator, keys.hint("隐藏侧栏", ctx.map.get(.sidebar), &buffer)) catch {};
                }
            }.update);
        }
        try window_controls.appendChild(cx.allocator, collapse_hint.wrapper);
        window_controls.setDisplay(.none);
        try root.appendChild(cx.allocator, window_controls);
        self.window_controls = window_controls;
        try header.appendChild(cx.allocator, new_menu.wrapper);
        self.menu_title = try text(cx, new_menu.content, "新建", 11, 500, true);
        self.menu_title.setStyleInline(cx.allocator, .{ .margin = .{ .left = 10, .top = 3, .bottom = 8 } });
        try self.newItem(new_menu.scope, "新建主机", "server", false);
        try self.newItem(new_menu.scope, "新建分组", "folder-plus", true);
        try MenuKeyboard.install(cx, new_menu);
        const bottom = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 8, .margin = .{ .top = 10 }, .flex_shrink = 0 }, .{});
        bottom.meta.ownership.meta.test_id = "sidebar.bottom";
        const footer = try self.footerButton(scope, "sidebar.footer.new", false);
        try bottom.appendChild(cx.allocator, footer);
        try full.appendChild(cx.allocator, bottom);
        self.footer = footer;
        var empty_style = S.full();
        empty_style.padding = .{ .top = 58 };
        empty_style.gap = 0;
        const empty = try ui.box(cx, empty_style, .{});
        empty.meta.ownership.meta.test_id = "sidebar.empty";
        const guide = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 12, .padding = .{ .top = 16, .left = 16, .right = 16 }, .flex_shrink = 0 }, .{});
        try empty.appendChild(cx.allocator, guide);
        const empty_header = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .flex_shrink = 0 }, .{});
        try guide.appendChild(cx.allocator, empty_header);
        self.empty_icon = try ui.iconTint(cx, ui.icons.get("server").?, T.current().accent, S.icon(18));
        try empty_header.appendChild(cx.allocator, self.empty_icon);
        try empty_header.appendChild(cx.allocator, try ui.spacer(cx));
        self.empty_title = try text(cx, guide, "还没有主机", 13, 500, false);
        const explanation = try text(cx, guide, "添加连接配置后，主机会显示在这里。", 12, 400, true);
        self.empty_explanation = explanation;
        explanation.meta.ownership.meta.test_id = "sidebar.empty.explanation";
        explanation.setStyleInline(cx.allocator, .{ .width = .fill() });
        if (explanation.getText()) |current| {
            var next = current;
            next.wrap = .word;
            explanation.setText(next);
        }
        try empty.appendChild(cx.allocator, try self.footerButton(scope, "sidebar.empty.new", true));
        try root.appendChild(cx.allocator, empty);
        self.empty = empty;
        search_glass.bindInput(search);
        const search_focus = try ui.hooks.useFocusState(scope, cx, search.input_container);
        try scope.createEffect(.{ .view = self, .focused = search_focus.focused, .preferences = try cx.a11yPreferencesSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.preferences.get();
                ctx.view.paintSearch(ctx.focused.get());
            }
        }.run);
        try scope.createEffect(.{ .view = self, .value = search_value }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.value.get();
                ctx.view.syncSearchClear();
            }
        }.run);
        try scope.createEffect(.{ .view = self, .theme = try cx.themeSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.theme.get();
                ctx.view.retheme();
            }
        }.run);
        try cx.addAfterLayoutHook(self, afterLayout);
        try scope.onCleanup(View, self, cleanup);
        return self;
    }
    /// Immersive chrome hides the fixed title bar, so the rail card carries its
    /// own show/hide control again. Docked chrome hides this copy and leaves the
    /// control on the title bar above the rail.
    pub fn setImmersive(self: *View, immersive: bool) void {
        if (self.immersive == immersive) return;
        self.immersive = immersive;
        self.window_controls.setDisplay(if (immersive) .flex else .none);
        self.full.setStyle(self.cx.allocator, .padding, S.full().padding.?);
        self.cx.requestRedraw();
    }

    pub fn setSearchAvailable(self: *View, available: bool) void {
        if (self.search_available == available) return;
        self.search_available = available;
        if (!available) {
            self.dismissSearchHint();
            self.search_open = false;
            self.search_animating = false;
            self.search_width = 24;
            self.search.node.setDisplay(.none);
            self.search_clear.setDisplay(.none);
            self.header_leading.setStyle(self.cx.allocator, .width, .{ .grow = .{ .min = header_icon_size } });
            self.title.setDisplay(.flex);
            self.search_box.setStyle(self.cx.allocator, .width, .{ .px = 24 });
            self.paintSearch(false);
            if (self.search_value.peek().len != 0) {
                self.search_value.set("");
                self.actions.search_changed.call("");
            }
        }
        self.search_box.setDisplay(if (available) .flex else .none);
        self.releaseSearchHintAfterLeave();
    }
    pub fn focusSearchFallback(self: *View) void {
        if (self.search_available and self.full.style.display != .none) {
            self.cx.setFocus(if (self.search_open) self.search.input_container else self.search_button);
        }
    }
    fn searchHintCanOpen(self: *const View) bool {
        return self.search_available and !self.search_animating and self.search_hint_leave_rect == null;
    }
    fn releaseSearchHintAfterLeave(self: *View) void {
        if (self.search_hint_leave_rect) |rect| {
            if (!rect.contains(self.cx.mouse_x, self.cx.mouse_y)) self.search_hint_leave_rect = null;
        }
    }
    fn blockSearchHintForCurrentHover(self: *View) void {
        const rect = self.search_hint.trigger.globalRect();
        if (rect.contains(self.cx.mouse_x, self.cx.mouse_y)) self.search_hint_leave_rect = rect;
    }
    fn dismissSearchHint(self: *View) void {
        self.blockSearchHintForCurrentHover();
        self.search_hint.close.invoke();
    }
    fn searchHintEnter(self: *View) void {
        if (self.search_animating) self.blockSearchHintForCurrentHover();
        if (self.searchHintCanOpen()) self.search_hint.show.invoke();
    }
    fn searchHintLeave(self: *View) void {
        self.releaseSearchHintAfterLeave();
        self.search_hint.close.invoke();
    }
    fn toggleSearch(self: *View) void {
        self.search_width = self.search_box.globalRect().w;
        self.search_box.setStyle(self.cx.allocator, .width, .{ .px = self.search_width });
        self.header_leading.setStyle(self.cx.allocator, .width, .{ .grow = .{ .min = header_icon_size } });
        self.search_open = !self.search_open;
        self.search_start_width = self.search_width;
        self.search_start_ms = self.cx.eventTimeMs();
        self.search_animating = true;
        self.dismissSearchHint();
        if (self.search_open) {
            self.title.setDisplay(.none);
            self.search.node.setDisplay(.flex);
            self.paintSearch(true);
            self.cx.setFocus(self.search.input_container);
        } else {
            if (self.search_value.peek().len != 0) {
                self.search_value.set("");
                self.actions.search_changed.call("");
            }
            self.search.node.setDisplay(.none);
            self.cx.setFocus(self.search_button);
        }
        self.syncSearchClear();
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
    }
    fn searchPadding(width: f32) ui.Padding {
        return .{ .left = if (width > 28) @min(8, (width - 28) * 0.5) else 0 };
    }
    fn paintSearch(self: *View, focused: bool) void {
        const open = self.search_open or self.search_animating;
        const height: ui.Sizing = .{ .px = if (open) 26 else 24 };
        self.search_box.setStyleInline(self.cx.allocator, .{
            .height = height,
            .padding = searchPadding(self.search_width),
        });
        if (open) {
            search_glass.paint(self.search_box, self.cx.allocator, focused);
            self.search_box.setStyle(self.cx.allocator, .border, .{ .width = self.search_box.style.border.width, .radius = 13, .color = self.search_box.style.border.color });
        } else {
            shell.applyGlass(self.cx.allocator, self.search_box, null);
            self.search_box.setStyleInline(self.cx.allocator, .{ .background = ui.Color.TRANSPARENT, .border = .{ .radius = 12 } });
        }
    }
    fn syncSearchClear(self: *View) void {
        // An immediate keystroke during opening must not put two fixed 24pt
        // controls into a slot that can only hold one.
        const can_fit = self.search_width - searchPadding(self.search_width).left >= 48;
        self.search_clear.setDisplay(if (self.search_open and can_fit and self.search_value.peek().len != 0) .flex else .none);
    }
    fn clearSearch(self: *View) void {
        self.search_value.set("");
        self.actions.search_changed.call("");
        self.cx.setFocus(self.search.input_container);
    }
    fn animateSearch(self: *View) bool {
        if (!self.search_animating) return false;
        const target: f32 = if (self.search_open) @max(24, self.header.globalRect().w - header_icon_size - self.new_menu.wrapper.globalRect().w - 2 * self.header.style.gap) else 24;
        const elapsed = @max(0, self.cx.eventTimeMs() - self.search_start_ms);
        const progress: f32 = if (ui.a11y.preferences.reduceMotion()) 1 else @floatCast(@min(1, elapsed / 200.0));
        const eased = 1 - (1 - progress) * (1 - progress);
        const width = self.search_start_width + (target - self.search_start_width) * eased;
        const changed = @abs(width - self.search_width) > 0.01;
        if (changed) {
            self.search_width = width;
            self.search_box.setStyle(self.cx.allocator, .width, .{ .px = width });
            self.search_box.setStyleInline(self.cx.allocator, .{ .padding = searchPadding(width) });
            self.syncSearchClear();
        }
        if (progress >= 1) {
            self.search_animating = false;
            if (self.search_open) {
                self.header_leading.setStyle(self.cx.allocator, .width, .{ .px = header_icon_size });
                self.search_box.setStyle(self.cx.allocator, .width, .{ .grow = .{ .min = 24 } });
            } else {
                self.paintSearch(false);
                self.title.setDisplay(.flex);
            }
            return true;
        }
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        return changed;
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        var animated = self.animateSearch();
        self.releaseSearchHintAfterLeave();
        if (!animated and self.search_open and !self.search_animating) {
            const width = self.search_box.globalRect().w;
            if (width >= 24 and @abs(width - self.search_width) > 0.01) {
                self.search_width = width;
                self.search_box.setStyleInline(self.cx.allocator, .{ .padding = searchPadding(width) });
                self.syncSearchClear();
                animated = true;
            }
        }
        var visible = self.full.style.display != .none and self.root.globalRect().w > 0 and self.root.globalRect().h > 0;
        var ancestor: ?*ui.Node = self.root;
        while (ancestor) |node| : (ancestor = node.parent) if (node.style.display == .none) {
            visible = false;
            break;
        };
        if (visible == self.list_visible) return if (animated) .needs_layout else .done;
        self.list_visible = visible;
        if (!visible) return if (animated) .needs_layout else .done;
        // Rows rebuilt while hidden can retain zero-width layout entries.
        // Re-layout the list once when it becomes visible in either location.
        self.list.markLayoutDirty();
        return .needs_layout;
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
    }
    fn footerButton(self: *View, scope: *ui.Scope, id: []const u8, empty: bool) !*ui.Node {
        const slot = try ui.box(self.cx, S.footerSlot(empty), .{});
        try @import("sidebar_new_button.zig").mount(self.cx, scope, slot, id, empty, self.host_disabled, self.cx.on(View, self, View.newHost));
        return slot;
    }
    fn newItem(self: *View, scope: *ui.Scope, label: []const u8, icon_name: []const u8, group: bool) !void {
        var item = S.menuRow();
        item.font_size = 12;
        item.font_weight = 400;
        const button = try ui.widgets.Button(.{ .label = label, .icon_asset = ui.icons.get(icon_name), .icon_size = @as(f32, 14), .icon_tint = self.tint, .variant = .ghost, .a11y_label = label, .disabled = if (group) self.group_disabled else self.host_disabled, .base_style = item, .hover_style = self.hover, .on_click = if (group) self.cx.on(View, self, View.newGroup) else self.cx.on(View, self, View.newHost) }).mount(scope, self.cx);
        button.setStyleInline(self.cx.allocator, .{ .justify = .start });
        button.meta.ownership.meta.test_id = if (group) "sidebar.new.group" else "sidebar.new.host";
        if (button.behavior.interaction.a11y) |*a11y| a11y.role = .menuitem;
        try self.new_menu.content.appendChild(self.cx.allocator, button);
    }
    fn newLocal(self: *View) void {
        if (self.actions.local) |run| run(self.actions.context);
    }
    fn newHost(self: *View) void {
        self.new_menu.close.invoke();
        if (self.actions.bridge.new_host) |call| call(self.actions.bridge.context, null);
    }
    fn newGroup(self: *View) void {
        if (self.actions.bridge.set_anchor) |call| call(self.actions.bridge.context, self.new_menu.trigger.globalRect());
        self.new_menu.close.invoke();
        if (self.actions.bridge.new_group) |call| call(self.actions.bridge.context);
    }
    pub fn setBridge(self: *View, bridge: Bridge) void {
        self.actions.bridge = bridge;
        self.host_disabled.set(bridge.new_host == null);
        self.group_disabled.set(bridge.new_group == null);
    }
    /// Repaint every surface this view owns from its recipe. Nothing is inferred
    /// by matching a value painted with the previous palette, so two palettes
    /// that share (or nearly share) a color can neither skip nor cross-map a
    /// surface. Rows, group guides and their buttons repaint from their own
    /// retained theme effects; this function covers the shell around them.
    pub fn retheme(self: *View) void {
        const c = T.current();
        paint(self.root, self.cx.allocator, S.panel(self.cx.tokens));
        paint(self.new_menu.content, self.cx.allocator, S.menu(new_menu_height));
        _ = self.title_icon.setTint(S.headerIconInk());
        self.title.setTextColor(c.fg_1);
        self.menu_title.setTextColor(c.fg_2);
        _ = self.empty_icon.setTint(c.accent);
        self.empty_title.setTextColor(c.fg_1);
        self.empty_explanation.setTextColor(c.fg_2);
        self.tint.set(c.fg_2);
        self.hover.set(.{ .background = T.states().hover });
        self.full.setStyle(self.cx.allocator, .padding, S.full().padding.?);
        self.list.setStyleInline(self.cx.allocator, S.list());
        self.paintSearch(self.cx.focus_manager.getFocused() == self.search.input_container);
        self.search.state.tokens = self.cx.tokens;
        self.search.state.placeholder_color = c.fg_2;
        self.search.state.dirty = true;
        if (self.search.state.text_display_node) |label| if (label.getText()) |old| {
            var next = old;
            next.font_size = 12;
            next.font_weight = 400;
            next.line_height = 1.5;
            next.color = if (self.search_value.peek().len == 0) c.fg_2 else c.fg_1;
            label.setText(next);
        };
        self.cx.requestRedraw();
    }
};

/// Menu row recipe with its ink resolved from the current palette.
fn menuItemStyle(danger: bool) ui.BoxStyle {
    var style = S.menuRow();
    style.text_color = if (danger) T.current().danger_ink else T.current().fg_1;
    style.font_size = 12;
    style.font_weight = 400;
    return style;
}

/// Re-apply the paint half of a theme recipe to a live node: surface, rim,
/// shadow and material. Layout and geometry stay with the node, so a palette or
/// material switch can never rewrite them.
fn paint(node: *ui.Node, allocator: std.mem.Allocator, recipe: ui.BoxStyle) void {
    node.setStyleInline(allocator, .{
        .background = recipe.background,
        .border = recipe.border,
        .shadow = recipe.shadow,
    });
    // BoxStyle.applyTo only writes a non-null glass, so clearing the material
    // (a palette that has no glass) needs the explicit setter.
    shell.applyGlass(allocator, node, recipe.glass);
}

fn mountSearchInput(cx: *ui.Cx, scope: *ui.Scope, value: *ui.Signal([]const u8), changed: ui.Handler([]const u8), id: []const u8) !ui.widgets.input.InputResult {
    const input = try ui.widgets.Input(.{ .value = value, .placeholder = "搜索主机、标签、地址…", .placeholder_color = T.current().fg_2, .embedded = true, .on_change = changed }).mountResult(scope, cx);
    input.node.meta.ownership.meta.test_id = id;
    input.node.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_width = 0, .justify = .center });
    input.state.font_size = 12;
    input.state.line_height = 18;
    input.state.char_width = 12 * 0.6;
    input.state.dirty = true;
    if (input.state.text_display_node) |label| if (label.getText()) |old| {
        var next = old;
        next.font_size = 12;
        next.font_weight = 400;
        next.line_height = 1.5;
        next.color = T.current().fg_2;
        label.setText(next);
    };
    return input;
}

/// Single show/hide control for a left rail. It lives on the fixed title bar,
/// above the rail column, so it stays put while the rail card appears and
/// disappears; the icon, hint and accessible name always describe the action
/// the next press performs.
pub const RailToggle = struct {
    cx: *ui.Cx,
    button: *ui.Node,
    wrapper: *ui.Node,
    label: *ui.Node,
    tint: *ui.Signal(?ui.Color),
    icon: *ui.Signal(?ui.SvgAsset),
    a11y_label: *ui.Signal([]const u8),
    shown: bool = true,
    labels: ?Labels = null,

    /// Rail-specific wording. The control reads out the action its next press
    /// performs, so each rail names its own object and shortcut.
    pub const Labels = struct { show: []const u8 = "显示侧栏", hide: []const u8 = "隐藏侧栏", chord: keys.Chord = (keys.Map{}).get(.sidebar) };

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, id: []const u8, click: ui.Handler(void)) !*RailToggle {
        const tint = try scope.createSignal(?ui.Color, T.current().fg_2);
        const icon = try scope.createSignal(?ui.SvgAsset, ui.icons.panel_left_close);
        const a11y_label = try scope.createText("隐藏侧栏 ⌘B", .{});
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = false,
            .icon_asset = icon,
            .icon_size = @as(f32, 15),
            .icon_tint = tint,
            .a11y_label = a11y_label,
            .base_style = .{ .background = ui.Color.TRANSPARENT, .align_items = .center, .justify = .center },
            // The toolbar binding owns hover, press and keyboard focus.
            .hover_style = ui.BoxStyle{},
            .pressed_style = ui.BoxStyle{},
            .on_click = click,
        }).mount(scope, cx);
        button.meta.ownership.meta.test_id = id;
        shell.titleToolbarButton(cx.allocator, button);
        try @import("icon_button_feedback.zig").Binding.attach(cx, scope, button);
        const popup = try mountHintAnchored(cx, scope, button, "隐藏侧栏 ⌘B", .bottom, null, null);
        popup.content.meta.ownership.meta.test_id = "sidebar.collapse.hint";
        const label = popup.content.children.items[0];
        popup.wrapper.setStyleInline(cx.allocator, .{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .flex_shrink = 0 });
        // Keep the existing automation id on the unpainted layout slot.
        const slot = try ui.boxStyled(cx, shell.titleFloatingSquare, .{});
        slot.meta.ownership.meta.test_id = "sidebar.collapse.capsule";
        try slot.appendChild(cx.allocator, popup.wrapper);
        return scope.createState(RailToggle, .{ .cx = cx, .button = button, .wrapper = slot, .label = label, .tint = tint, .icon = icon, .a11y_label = a11y_label });
    }

    /// `shown` is the rail's current presence, not the control's own state.
    /// `labels` lets the owning rail supply its own wording and shortcut.
    pub fn setShown(self: *RailToggle, shown: bool) void {
        self.setLabels(shown, null);
    }

    pub fn setLabels(self: *RailToggle, shown: bool, labels: ?Labels) void {
        const changed = self.shown != shown or !std.meta.eql(self.labels, labels);
        self.shown = shown;
        self.labels = labels;
        if (!changed) return;
        self.paint(T.current());
        self.cx.requestRedraw();
    }

    pub fn retheme(self: *RailToggle) void {
        const c = T.current();
        self.tint.set(c.fg_2);
        self.paint(c);
        self.cx.requestRedraw();
    }

    fn paint(self: *RailToggle, colors: T.Colors) void {
        const pair: Labels = self.labels orelse .{};
        var buffer: [128]u8 = undefined;
        const hint_text = keys.hint(if (self.shown) pair.hide else pair.show, pair.chord, &buffer);
        const asset = if (self.shown) ui.icons.panel_left_close else ui.icons.panel_left_open;
        self.icon.set(asset);
        self.a11y_label.set(hint_text);
        self.label.setTextContent(self.cx.allocator, hint_text) catch {};
        self.label.setTextColor(colors.fg_1);
        // One node, two roles: while the rail is visible this is the collapse
        // entry, and while it is hidden it is the restore entry. Automation
        // therefore never has to guess which control is on screen.
        self.button.meta.ownership.meta.test_id = if (self.shown) "sidebar.collapse" else "sidebar.restore";
    }
};

pub const HostAction = enum { copy, edit };
pub const HostCallbacks = struct {
    action: ?*const fn (*anyopaque, HostAction) void = null,
    context: *anyopaque,
    select: *const fn (*anyopaque) void,
    connect: *const fn (*anyopaque) void,
    menu: *const fn (*anyopaque, *ui.Node) void,
    /// Opens the live connection chain for this host. Null keeps the route
    /// marker read-only (tests and hosts without a session owner).
    chain: ?*const fn (*anyopaque) void = null,
};
pub const ForwardBadge = struct { port: ?u16, phase: @import("socks_background_model.zig").Phase };
pub const HostData = struct { local: bool = false, notes: bool = false, protocol: []const u8 = "SSH", supports_route: bool = true, icon: ?ui.SvgAsset = null, kind: @import("session_icon.zig").Kind = .terminal, name: []const u8, detail: []const u8, route: []const u8, hops: usize, online: bool, selected: bool = false, forward: ?ForwardBadge = null };
pub const HostRow = struct {
    cx: *ui.Cx,
    node: *ui.Node,
    name: *ui.Node,
    trailing: *ui.Node,
    hops: usize,
    icon_frame: *ui.Node,
    chain_button: ?*ui.Node = null,
    hops_badge: ?*ui.Node = null,
    hops_label: ?*ui.Node = null,
    chain_hint: ?ui.widgets.popover.PopoverResult = null,
    actions: *ui.Node,
    dot: *ui.Node,
    online_dot: *ui.Node,
    online: bool,
    forward: *ui.Node,
    forward_label: *ui.Node,
    forward_badge: ?ForwardBadge = null,
    hot: bool = false,
    selected: *ui.Signal(bool),
    menu_open: *ui.Signal(bool),
    menu_trigger: *ui.Node = undefined,
    base: *ui.Signal(ui.BoxStyle),
    hover: *ui.Signal(?ui.BoxStyle),
    callbacks: HostCallbacks,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, data: HostData, callbacks: HostCallbacks) !*HostRow {
        const selected = try scope.createSignal(bool, data.selected);
        const menu_open = try scope.createSignal(bool, false);
        const base = try scope.createSignal(ui.BoxStyle, S.host(data.selected, false));
        const hover = try scope.createSignal(?ui.BoxStyle, .{ .background = T.states().hover });
        const connect_tint = try scope.createSignal(?ui.Color, T.current().accent_ink);
        const self = try scope.createState(HostRow, .{ .cx = cx, .node = undefined, .name = undefined, .trailing = undefined, .hops = data.hops, .icon_frame = undefined, .actions = undefined, .dot = undefined, .online_dot = undefined, .online = data.online, .forward = undefined, .forward_label = undefined, .selected = selected, .menu_open = menu_open, .base = base, .hover = hover, .callbacks = callbacks });
        const node = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = try scope.createText(data.name, .{}), .base_style = base, .hover_style = ui.BoxStyle{}, .on_click = cx.on(HostRow, self, HostRow.select), .on_event = onEvent, .event_context = @as(?*anyopaque, self) }).mount(scope, cx);
        node.meta.ownership.meta.test_id = if (data.local) "sidebar.local" else if (data.notes) "sidebar.notes" else "sidebar.host";
        node.behavior.events.on_event_capture = captureStatusClick;
        node.behavior.events.capture_context = self;
        setFocusRing(node);
        suppressFocusSurface(node);
        self.node = node;
        self.menu_trigger = node;
        const content = try ui.box(cx, S.content(), .{});
        try node.appendChild(cx.allocator, content);
        const icon_frame = try ui.box(cx, S.hostIconFrame(), .{});
        self.icon_frame = icon_frame;
        self.dot = try ui.iconTint(cx, data.icon orelse @import("session_icon.zig").resolve(data.kind), ui.Color.WHITE, S.icon(S.host_icon_size));
        @import("session_icon.zig").refreshHostTint(self.dot);
        self.dot.meta.ownership.meta.test_id = if (data.local) "sidebar.local.icon" else if (data.notes) "sidebar.notes.icon" else "sidebar.host.icon";
        // The hop count is a red dot on the icon's top-right corner. The badge
        // is a sibling of the icon button so the button's rounded clip never
        // crops it, and its centre sits on the icon's diagonal.
        const hops_badge = try ui.box(cx, S.hostHopsBadge(), .{});
        hops_badge.meta.ownership.meta.test_id = "sidebar.host.hops-badge";
        var count: [24]u8 = undefined;
        // One digit by design: a chain longer than nine jumps is not a case the
        // corner marker has to spell out, and the circle never grows.
        const hops_label = try ui.text(cx, try std.fmt.bufPrint(&count, "{d}", .{@min(data.hops, 9)}), S.hostHopsText());
        hops_label.meta.ownership.meta.test_id = "sidebar.host.hops";
        try hops_badge.appendChild(cx.allocator, hops_label);
        hops_badge.setDisplay(if (data.hops > 0) .flex else .none);
        self.hops_badge = hops_badge;
        self.hops_label = hops_label;
        var chain_hint_text: []const u8 = "";
        if (data.supports_route) {
            // A bare 15x15 hit box, not a Button: the control shell adds its own
            // padding and an empty content slot, which would push the artwork off
            // the icon slot and break the corner badge geometry.
            const chain = try ui.box(cx, S.hostChain(), .{});
            chain.meta.ownership.meta.test_id = "sidebar.host.chain";
            chain.setFocusable(true);
            chain.behavior.events.on_event = chainEvent;
            chain.behavior.events.event_context = @as(?*anyopaque, self);
            try chain.appendChild(cx.allocator, self.dot);
            try icon_frame.appendChild(cx.allocator, chain);
            self.chain_button = chain;
            const description = try chainHintText(cx.allocator, data);
            defer cx.allocator.free(description);
            chain_hint_text = (try scope.createText(description, .{})).peek();
            // The host icon is the per-host entry to the live chain card; the
            // corner badge only reports the hop count and never takes the pointer.
            chain.behavior.interaction.a11y = .{ .role = .button, .label = "连接链路", .description = chain_hint_text };
            const chain_hint = try mountHostChainHint(cx, scope, icon_frame, chain_hint_text, node);
            self.chain_hint = chain_hint;
            try content.appendChild(cx.allocator, chain_hint.wrapper);
        } else {
            try icon_frame.appendChild(cx.allocator, self.dot);
            try content.appendChild(cx.allocator, icon_frame);
        }
        try icon_frame.appendChild(cx.allocator, hops_badge);
        const metadata = try ui.box(cx, .{ .width = .{ .grow = .{ .min = 0 } }, .flex_shrink = 1, .height = .{ .px = 20 }, .direction = .row, .align_items = .center, .gap = 6, .min_width = 0 }, .{});
        const name = try ui.text(cx, data.name, S.hostName(data.selected));
        name.meta.ownership.meta.test_id = if (data.local) "sidebar.local.name" else if (data.notes) "sidebar.notes.name" else "sidebar.host.name";
        name.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0, .flex_shrink = 1, .overflow_hidden = true });
        self.name = name;
        try metadata.appendChild(cx.allocator, name);
        const identity = if (data.route.len > 0)
            try std.fmt.allocPrint(cx.allocator, "{s}\n{s}\n{s}", .{ data.name, data.detail, data.route })
        else
            try std.fmt.allocPrint(cx.allocator, "{s}\n{s}", .{ data.name, data.detail });
        defer cx.allocator.free(identity);
        const identity_hint = try mountHostHint(cx, scope, metadata, identity, node);
        if (data.local) identity_hint.content.meta.ownership.meta.test_id = "sidebar.local.info" else if (data.notes) identity_hint.content.meta.ownership.meta.test_id = "sidebar.notes.info";
        var metadata_viewport = S.titleViewport();
        metadata_viewport.height = .{ .px = 24 };
        identity_hint.wrapper.setStyleInline(cx.allocator, metadata_viewport);
        identity_hint.trigger.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .height = .fill(), .min_width = 0, .flex_shrink = 1, .direction = .row, .align_items = .center, .overflow = .hidden });
        try content.appendChild(cx.allocator, identity_hint.wrapper);
        const trailing = try ui.box(cx, S.hostTrailing(), .{});
        self.trailing = trailing;
        trailing.meta.ownership.meta.test_id = if (data.local) "sidebar.local.trailing" else if (data.notes) "sidebar.notes.trailing" else "sidebar.host.trailing";
        try content.appendChild(cx.allocator, trailing);
        self.forward = try ui.box(cx, .{ .width = .{ .px = S.forward_badge_width }, .height = .{ .px = 20 }, .direction = .row, .align_items = .center, .justify = .end, .flex_shrink = 0, .display = .none }, .{});
        self.forward.meta.ownership.meta.test_id = if (data.local) "sidebar.local.background" else if (data.notes) "sidebar.notes.background" else "sidebar.host.background";
        self.forward_label = try ui.text(cx, "", S.text(9, 500, true));
        self.forward_label.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try self.forward.appendChild(cx.allocator, self.forward_label);
        try trailing.appendChild(cx.allocator, self.forward);
        const actions = try ui.box(cx, S.hostConnect(), .{});
        self.actions = actions;
        const connect_label = if (data.local) "打开本地终端" else if (data.notes) "打开我的笔记" else "新标签连接";
        const connect_id = if (data.local) "sidebar.local.connect" else if (data.notes) "sidebar.notes.connect" else "sidebar.host.connect";
        const connect_button = try iconButtonWithSize(cx, scope, "play", connect_label, connect_id, S.action(S.host_connect_size), 13, connect_tint, hover, cx.on(HostRow, self, HostRow.connect), swallowDoubleClick);
        const connect_hint = try mountHint(cx, scope, connect_button, connect_label, .right, null);
        try actions.appendChild(cx.allocator, connect_hint.wrapper);
        // A pending hover timer may fire after the context menu opens.
        // Keep all hints for this row closed until the menu releases it.
        for ([_]?ui.widgets.popover.PopoverResult{ identity_hint, self.chain_hint, connect_hint }) |maybe_hint| {
            const popup = maybe_hint orelse continue;
            try popup.scope.watch(popup.open.?, .{ .menu = menu_open, .open = popup.open.? }, struct {
                fn changed(ctx: anytype, visible: bool, _: bool) void {
                    if (visible and ctx.menu.peek()) ctx.open.set(false);
                }
            }.changed);
            try popup.scope.watch(menu_open, popup.open.?, struct {
                fn changed(open: *ui.Signal(bool), visible: bool, _: bool) void {
                    if (visible) open.set(false);
                }
            }.changed);
        }
        try trailing.appendChild(cx.allocator, actions);
        self.online_dot = try ui.box(cx, S.status(true), .{});
        self.online_dot.meta.ownership.meta.test_id = if (data.local) "sidebar.local.online" else if (data.notes) "sidebar.notes.online" else "sidebar.host.online";
        try trailing.appendChild(cx.allocator, self.online_dot);
        const hovered = try ui.hooks.useHover(scope, node);
        const name_hover = try ui.hooks.useHover(scope, identity_hint.trigger);
        const connect_hover = try ui.hooks.useHover(scope, connect_button);
        const focus = try ui.hooks.useFocusState(scope, cx, node);
        const connect_focus = try ui.hooks.useFocusState(scope, cx, connect_button);
        const chain_focus = if (self.chain_button) |chain| (try ui.hooks.useFocusState(scope, cx, chain)).focused else null;
        if (self.chain_hint) |popup| try scope.createEffect(.{ .identity = identity_hint.open.?, .chain = popup.open.?, .was_chain = try scope.createState(bool, false) }, struct {
            fn run(ctx: anytype) void {
                const chain = ctx.chain.get();
                const identity_open = ctx.identity.get();
                if (chain and !ctx.was_chain.*) {
                    ctx.identity.set(false);
                } else if (identity_open) ctx.chain.set(false);
                ctx.was_chain.* = chain;
            }
        }.run);
        try scope.createEffect(.{ .self = self, .hovered = hovered, .name_hover = name_hover, .connect_hover = connect_hover, .focus = focus.focused, .focus_visible = focus.visible, .connect_focus = connect_focus.focused, .chain_focus = chain_focus, .connect_tint = connect_tint, .identity_open = identity_hint.open.?, .last_identity_focus = try scope.createState(bool, false), .theme = try cx.themeSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.theme.get();
                const picked = ctx.self.selected.get();
                const chain_focused = if (ctx.chain_focus) |focused| focused.get() else false;
                const hover_hot = ctx.hovered.get() or ctx.name_hover.get() or ctx.connect_hover.get() or ctx.self.menu_open.get();
                const hot = hover_hot or ctx.focus.get() or ctx.connect_focus.get() or chain_focused;
                const identity_focus = ctx.focus_visible.get() and @import("control_hint.zig").keyboardFocusOpens(ctx.self.cx);
                if (ctx.last_identity_focus.* != identity_focus) {
                    ctx.last_identity_focus.* = identity_focus;
                    ctx.identity_open.set(identity_focus);
                }
                // Explicit repaint: every themed surface below is rebuilt from
                // its recipe, never from a previous-palette color match.
                // The corner dot is themed: its fill, rim and digit ink are
                // rebuilt from the current palette on every theme change.
                if (ctx.self.hops_badge) |badge| {
                    badge.setBackground(T.current().danger);
                    badge.setBorderColor(S.hostHopsRing());
                }
                if (ctx.self.hops_label) |label| label.setTextColor(@import("theme_states.zig").foreground(T.current().danger));
                @import("session_icon.zig").refreshHostTint(ctx.self.dot);
                ctx.self.actions.setStyleInline(ctx.self.cx.allocator, S.hostConnect());
                ctx.connect_tint.set(T.current().accent_ink);
                ctx.self.hover.set(.{ .background = T.current().well });
                ctx.self.online_dot.setBackground(T.current().ok);
                const row_style = S.host(picked, hover_hot);
                ctx.self.base.set(row_style);
                ctx.self.node.setStyleInline(ctx.self.cx.allocator, row_style);
                setFocusRing(ctx.self.node);
                suppressFocusSurface(ctx.self.node);
                ctx.self.hot = hot;
                ctx.self.updateTrailing();
                if (ctx.self.forward_badge) |badge| ctx.self.forward_label.setTextColor(@import("socks_background_styles.zig").ink(badge.phase));
                if (ctx.self.name.getText()) |current| {
                    var next = current;
                    next.font_weight = S.hostName(picked).font_weight;
                    next.color = T.current().fg_1;
                    ctx.self.name.setText(next);
                }
                if (ctx.self.node.behavior.interaction.a11y) |*a11y| a11y.selected = picked;
            }
        }.run);
        self.setForwardBadge(data.forward);
        self.updateTrailing();
        return self;
    }
    pub fn setForwardBadge(self: *HostRow, badge: ?ForwardBadge) void {
        if (std.meta.eql(self.forward_badge, badge)) return;
        self.forward_badge = badge;
        var buffer: [64]u8 = undefined;
        const label = if (badge) |value| if (value.port) |port| std.fmt.bufPrint(&buffer, ":{d}后台", .{port}) catch "后台" else @import("socks_background_model.zig").phaseLabel(value.phase) else "";
        self.forward_label.setTextContent(self.cx.allocator, label) catch return;
        if (badge) |value| self.forward_label.setTextColor(@import("socks_background_styles.zig").ink(value.phase));
        self.updateTrailing();
        if (self.node.behavior.interaction.a11y) |*props| props.description = if (badge) |value| @import("socks_background_model.zig").phaseLabel(value.phase) else null;
    }
    fn updateTrailing(self: *HostRow) void {
        const show_forward = self.forward_badge != null and !self.hot;
        const show_online = self.online and !self.hot;
        self.forward.setDisplay(if (show_forward) .flex else .none);
        self.actions.setDisplay(if (self.hot) .flex else .none);
        self.online_dot.setDisplay(if (show_online) .flex else .none);
        self.trailing.setDisplay(if (show_forward or self.hot or show_online) .flex else .none);
    }
    pub fn setOnline(self: *HostRow, online: bool) void {
        if (self.online == online) return;
        self.online = online;
        self.updateTrailing();
    }
    pub fn setSelected(self: *HostRow, selected: bool) void {
        self.selected.set(selected);
    }
    pub fn setMenuOpen(self: *HostRow, open: bool) void {
        self.menu_open.set(open);
    }
    fn select(self: *HostRow) void {
        self.callbacks.select(self.callbacks.context);
    }
    fn connect(self: *HostRow) void {
        self.callbacks.connect(self.callbacks.context);
    }
    fn menu(self: *HostRow) void {
        self.callbacks.menu(self.callbacks.context, self.node);
    }
    fn captureStatusClick(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *HostRow = @ptrCast(@alignCast(raw orelse return .ignored));
        const click = switch (event) {
            .click => |value| value,
            else => return .ignored,
        };
        if (self.forward.style.display == .none and self.actions.style.display == .none) return .ignored;
        const trailing = self.trailing.globalRect();
        if (click.x < trailing.x or click.x >= trailing.x + trailing.w or click.y < trailing.y or click.y >= trailing.y + trailing.h) return .ignored;
        const actions = self.actions.globalRect();
        if (self.actions.style.display != .none and click.x >= actions.x and click.x < actions.x + actions.w and click.y >= actions.y and click.y < actions.y + actions.h) return .ignored;
        // A pass-through status node may hit the row itself. Capture must run
        // before Button's target on_click; a bubble handler would be too late.
        return .handled;
    }
    fn chainEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *HostRow = @ptrCast(@alignCast(raw orelse return .ignored));
        switch (event) {
            // Keep the row's Button press/select state out of the marker. The
            // dispatcher only halts bubble on .stop; .handled would still reach
            // the row Button and select the host.
            .mouse_down => return .stop,
            .click => |click| {
                if (click.button == .left) self.openChain();
                return .stop;
            },
            .key_down => |key| if (key.key == .@"return" or key.key == .space) {
                self.openChain();
                return .stop;
            },
            .double_click => return .stop,
            else => return .ignored,
        }
        return .ignored;
    }
    fn openChain(self: *HostRow) void {
        if (self.chain_hint) |*popup| popup.close.invoke();
        if (self.callbacks.chain) |open| open(self.callbacks.context);
    }
    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *HostRow = @ptrCast(@alignCast(raw orelse return .ignored));
        switch (event) {
            .mouse_down => |mouse| if (mouse.button == .right) {
                self.menu();
                return .handled;
            },
            .click => |click| {
                // The double-click event handles connection separately.
                if (click.click_count > 1) return .handled;
                // Child action buttons have already handled their own click.
                // Skip row selection when that click bubbles.
                if (self.cx.focus_manager.getFocused()) |focused| {
                    if (focused.isDescendantOf(self.actions)) return .handled;
                }
                const actions = self.actions.globalRect();
                if (self.actions.isDisplayedInTree() and click.x >= actions.x and click.x < actions.x + actions.w and click.y >= actions.y and click.y < actions.y + actions.h) return .handled;
            },
            .double_click => |click| {
                if (click.button != .left) return .handled;
                // Trailing controls and status badges keep their own behavior.
                if (self.trailing.isDisplayedInTree() and self.trailing.globalRect().contains(click.x, click.y)) return .handled;
                self.connect();
                return .handled;
            },
            .key_down => |key| {
                const focused = self.cx.focus_manager.getFocused();
                if (key.key == .@"return" and focused == self.node) {
                    self.connect();
                    return .handled;
                }
            },
            else => {},
        }
        return .ignored;
    }
};

pub const GroupData = struct { reference: ?GroupRef, name: []const u8, count: usize, collapsed: bool, color: ?ui.Color = null };
pub const GroupRow = struct {
    cx: *ui.Cx,
    root: *ui.Node,
    header: *ui.Node,
    members: *ui.Node,
    actions: *ui.Node,
    reference: ?GroupRef,
    bridge: Bridge,
    collapsed: bool,
    disclosure: *@import("layout_motion.zig").Disclosure = undefined,
    chevron: *ui.Node,
    name: *ui.Node,
    color: ?ui.Color,
    menu: ui.widgets.popover.PopoverResult,
    menu_caption: *ui.Node = undefined,
    menu_items: [5]MenuItem = undefined,
    menu_hover: *ui.Signal(?ui.BoxStyle),
    count: usize,
    /// One retained menu action. Its recipe and ink live in signals so a
    /// palette switch can restyle the row instead of leaving the color it was
    /// mounted with.
    pub const MenuItem = struct {
        base: *ui.Signal(ui.BoxStyle),
        tint: *ui.Signal(?ui.Color),
        danger: bool,
    };
    fn ink(self: *const GroupRow) ui.Color {
        return self.color orelse S.automaticGroupInk(if (self.reference) |ref| ref.id else null);
    }
    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, data: GroupData, bridge: Bridge) !*GroupRow {
        const root = try ui.box(cx, S.groupCard(), .{});

        root.meta.ownership.meta.test_id = "sidebar.group.card";
        const self = try scope.createState(GroupRow, .{ .cx = cx, .root = root, .header = undefined, .members = undefined, .actions = undefined, .reference = data.reference, .bridge = bridge, .collapsed = data.collapsed, .chevron = undefined, .name = undefined, .color = data.color, .menu = undefined, .menu_hover = try scope.createSignal(?ui.BoxStyle, .{ .background = T.states().hover }), .count = data.count });
        const header_hover = try scope.createSignal(?ui.BoxStyle, .{ .background = T.states().hover });
        const header = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = try scope.createText(data.name, .{}), .base_style = S.group(), .hover_style = header_hover, .on_click = cx.on(GroupRow, self, GroupRow.toggle), .on_event = groupEvent, .event_context = @as(?*anyopaque, self) }).mount(scope, cx);
        header.meta.ownership.meta.test_id = "sidebar.group";
        setFocusRing(header);
        self.header = header;
        try root.appendChild(cx.allocator, header);
        const content = try ui.box(cx, S.groupContent(), .{});
        try header.appendChild(cx.allocator, content);
        const chevron = try ui.iconTint(cx, ui.icons.chevron_down, self.ink(), S.icon(S.group_chevron_size));
        chevron.setStyle(cx.allocator, .rotate, if (data.collapsed) -std.math.pi / 2.0 else @as(f32, 0));
        self.chevron = chevron;
        try content.appendChild(cx.allocator, chevron);
        const name = try text(cx, content, data.name, 11, 500, true);
        name.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0, .flex = 1 });
        self.name = name;

        const tint = try scope.createSignal(?ui.Color, T.current().fg_2);
        const hover = try scope.createSignal(?ui.BoxStyle, .{ .background = T.current().well });
        const badge = try ui.box(cx, S.badge(data.count), .{});
        badge.meta.ownership.meta.test_id = "sidebar.group.badge";
        var count: [24]u8 = undefined;
        const count_label = try ui.text(cx, "", S.badgeText());
        const count_text = try std.fmt.bufPrint(&count, "{d}", .{data.count});
        try count_label.setTextContent(cx.allocator, count_text);
        count_label.setStyleInline(cx.allocator, S.badgeLabel());
        count_label.meta.ownership.meta.test_id = "sidebar.group.count";
        try badge.appendChild(cx.allocator, count_label);
        const trailing = try ui.box(cx, S.groupTrailing(), .{});
        try content.appendChild(cx.allocator, trailing);
        try trailing.appendChild(cx.allocator, badge);
        // Retain the 5pt hover-control inset while the resting badge uses 4pt.
        const actions = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 4, .padding = .{ .right = 1 }, .flex_shrink = 0 }, .{});
        self.actions = actions;
        const plus = try iconButton(cx, scope, "plus", "组内新建主机", "sidebar.group.new", S.action(24), tint, hover, cx.on(GroupRow, self, GroupRow.newHost), swallowDoubleClick);
        if (bridge.new_host == null) plus.behavior.interaction.focusable = false;
        try actions.appendChild(cx.allocator, try hint(cx, scope, plus, "组内新建主机", .right));
        const menu = try ui.widgets.Popover(.{ .group = @import("floating_surface.zig").workspace_popup, .trigger = .click, .position = .bottom_start, .close_on_escape = true, .close_on_outside_click = true, .width = @as(f32, 258), .max_width = @as(f32, 258), .max_height = @as(f32, group_menu_height) }).mount(scope, cx);
        menu.content.setStyleInline(cx.allocator, S.menu(group_menu_height));
        menu.content.meta.ownership.meta.test_id = "sidebar.group.menu";
        self.menu = menu;
        const more = try iconButton(cx, scope, "ellipsis", "更多分组操作", "sidebar.group.more", S.action(24), tint, hover, null, swallowDoubleClick);
        try menu.trigger.appendChild(cx.allocator, try hint(cx, scope, more, "更多分组操作", .right));
        try actions.appendChild(cx.allocator, menu.wrapper);
        try trailing.appendChild(cx.allocator, actions);
        const caption = try std.fmt.allocPrint(cx.allocator, "资产组 · {s}", .{data.name});
        defer cx.allocator.free(caption);
        self.menu_caption = try text(cx, menu.content, caption, 11, 500, true);
        self.menu_caption.setStyleInline(cx.allocator, .{ .margin = .{ .left = 10, .top = 3, .bottom = 8 } });
        for ([_]GroupAction{ .new_host, .toggle_collapsed, .rename, .color, .delete_empty }, [_][]const u8{ "组内新建主机", if (data.collapsed) "展开分组" else "折叠分组", "重命名分组", "更改组色", "删除空分组" }, [_][]const u8{ "server", if (data.collapsed) "chevron-down" else "chevron-up", "pencil", "palette", "trash-2" }, 0..) |action, label, icon_name, index| {
            if (action == .rename or action == .delete_empty) try menu.content.appendChild(cx.allocator, try ui.boxStyled(cx, @import("context_menu_styles.zig").separator, .{}));
            const control = try menu.scope.createState(GroupControl, .{ .group = self, .action = action });
            const enabled = if (action == .new_host) bridge.new_host != null else if (action == .toggle_collapsed and data.reference == null) true else bridge.group_action != null and data.reference != null and (action != .delete_empty or data.count == 0);
            const danger = enabled and action == .delete_empty;
            // The row recipe and its ink travel through signals: the button
            // resolves them on every theme publication, so the palette switch
            // reaches the open menu without a per-value remap.
            const base = try menu.scope.createSignal(ui.BoxStyle, menuItemStyle(danger));
            const item_tint = try menu.scope.createSignal(?ui.Color, if (danger) T.current().danger_ink else T.current().fg_2);
            const button = try ui.widgets.Button(.{ .label = label, .icon_asset = ui.icons.get(icon_name), .icon_size = @as(f32, 14), .icon_tint = item_tint, .variant = .ghost, .a11y_label = label, .disabled = !enabled, .base_style = base, .hover_style = self.menu_hover, .on_click = cx.on(GroupControl, control, GroupControl.run) }).mount(menu.scope, cx);
            button.setStyleInline(cx.allocator, .{ .justify = .start });
            if (button.behavior.interaction.a11y) |*a11y| a11y.role = .menuitem;
            self.menu_items[index] = .{ .base = base, .tint = item_tint, .danger = danger };
            try menu.content.appendChild(cx.allocator, button);
        }
        try MenuKeyboard.install(cx, menu);
        const members = try ui.box(cx, S.members(), .{});
        self.members = members;
        const frame = try ui.box(cx, S.guideFrame(), .{});
        frame.meta.ownership.meta.test_id = "sidebar.group.rail";
        try members.appendChild(cx.allocator, frame);
        const guide = try ui.box(cx, S.groupGuide(self.ink()), .{});
        guide.meta.ownership.meta.test_id = "sidebar.group.guide";
        try frame.appendChild(cx.allocator, guide);
        const bend = try ui.iconTintStyled(cx, S.guide_bend, self.ink().withAlpha(120), S.guideBend());
        bend.meta.ownership.meta.test_id = "sidebar.group.bend";
        try frame.appendChild(cx.allocator, bend);
        self.disclosure = try @import("layout_motion.zig").Disclosure.mount(cx, scope, members, !data.collapsed);
        try root.appendChild(cx.allocator, self.disclosure.root);
        const hovered = try ui.hooks.useHover(scope, header);
        const focused = try ui.hooks.useFocusState(scope, cx, header);
        const plus_focus = try ui.hooks.useFocusState(scope, cx, plus);
        const more_focus = try ui.hooks.useFocusState(scope, cx, more);
        try scope.createEffect(.{ .self = self, .hovered = hovered, .focused = focused.focused, .plus_focus = plus_focus.focused, .more_focus = more_focus.focused, .actions = actions, .badge = badge, .count_label = count_label, .open = menu.open.?, .tint = tint, .hover = hover, .header_hover = header_hover, .guide = guide, .frame = frame, .bend = bend, .theme = try cx.themeSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.theme.get();
                const hot = ctx.hovered.get() or ctx.focused.get() or ctx.plus_focus.get() or ctx.more_focus.get() or ctx.open.get();
                ctx.actions.setDisplay(if (hot) .flex else .none);
                ctx.badge.setDisplay(if (hot) .none else .flex);
                const group_ink = ctx.self.ink();
                ctx.badge.setBackground(S.badgeInk());
                ctx.count_label.setTextColor(T.current().fg_2);
                ctx.self.name.setTextColor(T.current().fg_2);
                _ = ctx.self.chevron.setTint(group_ink);
                ctx.tint.set(T.current().fg_2);
                ctx.hover.set(.{ .background = T.current().well });
                ctx.header_hover.set(.{ .background = T.states().hover });
                ctx.self.header.setStyle(ctx.self.cx.allocator, .height, .{ .px = S.groupHeight() });
                ctx.self.members.setStyleInline(ctx.self.cx.allocator, S.members());
                ctx.frame.setStyleInline(ctx.self.cx.allocator, S.guideFrame());
                ctx.guide.setBackground(group_ink.withAlpha(120));
                _ = ctx.bend.setTint(group_ink.withAlpha(120));
                paint(ctx.self.menu.content, ctx.self.cx.allocator, S.menu(group_menu_height));
                if (ctx.self.menu_caption.getText()) |caption_text| {
                    var next = caption_text;
                    next.color = T.current().fg_2;
                    ctx.self.menu_caption.setText(next);
                }
                ctx.self.menu_hover.set(.{ .background = T.states().hover });
                for (ctx.self.menu_items) |item| {
                    item.base.set(menuItemStyle(item.danger));
                    item.tint.set(if (item.danger) T.current().danger_ink else T.current().fg_2);
                }
            }
        }.run);
        return self;
    }
    fn toggle(self: *GroupRow) void {
        if (self.reference) |group| {
            if (self.bridge.group_action) |call| call(self.bridge.context, group, .toggle_collapsed);
        } else {
            self.collapsed = !self.collapsed;
            self.disclosure.setExpanded(!self.collapsed);
            self.header.behavior.interaction.a11y.?.expanded = !self.collapsed;
            self.chevron.setStyle(self.cx.allocator, .rotate, if (self.collapsed) -std.math.pi / 2.0 else @as(f32, 0));
        }
    }
    fn newHost(self: *GroupRow) void {
        if (self.bridge.new_host) |call| call(self.bridge.context, self.reference);
    }
    fn groupEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *GroupRow = @ptrCast(@alignCast(raw orelse return .ignored));
        switch (event) {
            .mouse_down => |mouse| if (mouse.button == .right) {
                self.menu.show.invoke();
                return .handled;
            },
            .click => |click| {
                if (self.cx.focus_manager.getFocused()) |focused| {
                    if (focused.isDescendantOf(self.actions)) return .handled;
                }
                const actions = self.actions.globalRect();
                if (self.actions.style.display != .none and click.x >= actions.x and click.x < actions.x + actions.w and click.y >= actions.y and click.y < actions.y + actions.h) return .handled;
            },
            .double_click => return .handled,
            else => {},
        }
        return .ignored;
    }
};
const GroupControl = struct {
    group: *GroupRow,
    action: GroupAction,
    fn run(self: *GroupControl) void {
        if (self.group.bridge.set_anchor) |call| call(self.group.bridge.context, self.group.menu.trigger.globalRect());
        self.group.menu.close.invoke();
        if (self.action == .new_host) return self.group.newHost();
        if (self.action == .toggle_collapsed and self.group.reference == null) return self.group.toggle();
        if (self.group.reference) |group| if (self.group.bridge.group_action) |call| call(self.group.bridge.context, group, self.action);
    }
};

// Menu's stock API has no header/content/style slots. The exact prototype
// headers therefore use Popover + Button, with this small focus adapter.
// Button still owns activation, focus rings, disabled state and accessibility.
const MenuKeyboard = struct {
    cx: *ui.Cx,
    popup: ui.widgets.popover.PopoverResult,
    focus_pending: bool = false,
    fn install(cx: *ui.Cx, popup: ui.widgets.popover.PopoverResult) !void {
        const state = try popup.scope.createState(MenuKeyboard, .{ .cx = cx, .popup = popup });
        popup.content.behavior.interaction.a11y = .{ .role = .menu };
        popup.content.behavior.events.on_key_down = onKey;
        popup.content.behavior.events.key_context = state;
        try cx.addAfterLayoutHook(state, afterLayout);
        try popup.scope.onCleanup(MenuKeyboard, state, cleanup);
        try popup.scope.createEffect(.{ .state = state, .open = popup.open.? }, struct {
            fn run(ctx: anytype) void {
                ctx.state.focus_pending = ctx.open.get();
            }
        }.run);
    }
    fn cleanup(self: *MenuKeyboard) void {
        self.cx.removeAfterLayoutHook(self);
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *MenuKeyboard = @ptrCast(@alignCast(raw));
        if (!self.focus_pending or !self.popup.open_read.peek()) return .done;
        if (self.popup.content.globalRect().w <= 0) return .done;
        self.focus_pending = false;
        for (self.popup.content.children.items) |node| if (enabled(node)) {
            self.cx.setFocus(node);
            break;
        };
        return .done;
    }
    fn enabled(node: *ui.Node) bool {
        const a11y = node.behavior.interaction.a11y orelse return false;
        const item = a11y.role == .menuitem or a11y.role == .button;
        if (item) node.behavior.interaction.a11y.?.role = .menuitem;
        return item and !a11y.disabled;
    }
    fn onKey(key: ui.events.KeyCode, _: ui.events.Modifiers, raw: ?*anyopaque) ui.events.EventResult {
        const state: *MenuKeyboard = @ptrCast(@alignCast(raw orelse return .ignored));
        if (key == .escape) {
            state.popup.close.invoke();
            return .stop;
        }
        if (key != .up and key != .down) return .ignored;
        const nodes = state.popup.content.children.items;
        if (nodes.len == 0) return .stop;
        var current: usize = if (key == .down) nodes.len - 1 else 0;
        for (nodes, 0..) |node, i| if (state.cx.isFocused(node)) {
            current = i;
            break;
        };
        for (0..nodes.len) |_| {
            current = if (key == .down) (current + 1) % nodes.len else (current + nodes.len - 1) % nodes.len;
            if (enabled(nodes[current])) {
                state.cx.setFocus(nodes[current]);
                break;
            }
        }
        return .stop;
    }
};

pub fn text(cx: *ui.Cx, parent: *ui.Node, value: []const u8, size: f32, weight: u16, secondary: bool) !*ui.Node {
    const node = try ui.text(cx, "", S.text(size, weight, secondary));
    try node.setTextContent(cx.allocator, value);
    try parent.appendChild(cx.allocator, node);
    return node;
}
pub fn iconButton(cx: *ui.Cx, scope: *ui.Scope, icon_name: []const u8, label: []const u8, id: []const u8, base: ui.BoxStyle, tint: *ui.Signal(?ui.Color), hover: *ui.Signal(?ui.BoxStyle), click: ?ui.Handler(void), event: ?*const fn (ui.events.Event, ?*anyopaque) ui.events.EventResult) !*ui.Node {
    return iconButtonWithSize(cx, scope, icon_name, label, id, base, 16, tint, hover, click, event);
}
fn iconButtonWithSize(cx: *ui.Cx, scope: *ui.Scope, icon_name: []const u8, label: []const u8, id: []const u8, base: ui.BoxStyle, icon_size: f32, tint: *ui.Signal(?ui.Color), hover: *ui.Signal(?ui.BoxStyle), click: ?ui.Handler(void), event: ?*const fn (ui.events.Event, ?*anyopaque) ui.events.EventResult) !*ui.Node {
    const node = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.get(icon_name), .icon_size = icon_size, .icon_tint = tint, .a11y_label = label, .base_style = base, .hover_style = hover, .on_click = click, .on_event = event }).mount(scope, cx);
    node.meta.ownership.meta.test_id = id;
    setFocusRing(node);
    try @import("icon_button_feedback.zig").Binding.attach(cx, scope, node);
    return node;
}
pub fn setFocusRing(node: *ui.Node) void {
    // Button owns this public hook state. Adjust its existing ring rather than
    // installing another focus handler with an independent lifetime.
    if (node.meta.per_frame.hooks.slots.focus_ring_anim) |raw| {
        const state: *ui.hooks.FocusRingAnimState = @ptrCast(@alignCast(raw));
        state.focus_width = 0;
        state.focus_offset = -1;
        state.focus_color = ui.Color.TRANSPARENT;
    }
}
fn suppressFocusSurface(node: *ui.Node) void {
    // Host rows paint their own selection/hover states; keep the theme focus
    // hook from replacing a focused selected row with list_selection_hover_bg.
    if (node.meta.per_frame.hooks.slots.focus_ring_anim) |raw| {
        const state: *ui.hooks.FocusRingAnimState = @ptrCast(@alignCast(raw));
        state.surface_cx = null;
    }
}
fn swallowDoubleClick(event: ui.events.Event, _: ?*anyopaque) ui.events.EventResult {
    return switch (event) {
        .double_click, .mouse_down => .handled,
        else => .ignored,
    };
}
pub fn hint(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, value: []const u8, position: ui.widgets.PopoverPosition) !*ui.Node {
    return (try mountHint(cx, scope, node, value, position, null)).wrapper;
}
fn mountHint(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, value: []const u8, position: ui.widgets.PopoverPosition, search: ?*View) !ui.widgets.popover.PopoverResult {
    return mountHintAnchored(cx, scope, node, value, position, null, search);
}
fn mountHintAnchored(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, value: []const u8, position: ui.widgets.PopoverPosition, anchor: ?*HostHintAnchor, search: ?*View) !ui.widgets.popover.PopoverResult {
    const props: ui.widgets.popover.PopoverProps = .{
        .trigger = if (search != null) .manual else .hover,
        .position = position,
        .anchor = if (anchor) |host| @as(ui.widgets.popover.Anchor, .{ .virtual = .{ .ctx = host, .getRect = HostHintAnchor.rect } }) else null,
        .offset = .{ .static = 8 },
        .tier = .tooltip,
        .open_delay_ms = @as(f32, 450),
        .exit_transition = if (search != null) .none else .scale_fade,
        .close_on_escape = false,
        .close_on_outside_click = false,
        .max_width = @as(f32, 320),
        .max_height = if (anchor != null) null else 120,
        .size_policy = .fit_content,
    };
    const popup = try ui.widgets.Popover(props).mount(scope, cx);
    popup.content.setStyleInline(cx.allocator, S.hint());
    popup.content.behavior.interaction.a11y = .{ .role = .tooltip };
    const label = try text(cx, popup.content, value, 11, 400, true);
    if (label.getText()) |old| {
        var next = old;
        next.wrap = .word;
        next.text_overflow = .clip;
        label.setText(next);
    }
    label.setStyleInline(cx.allocator, .{ .max_width = 300 });
    try popup.trigger.appendChild(cx.allocator, node);
    // Keep the wrapped control's own slot so a tight row never shrinks the hint
    // shell to zero and steals its neighbours' hit area.
    popup.wrapper.setStyleInline(cx.allocator, @import("control_hint.zig").slotStyle(node));
    const focus = try ui.hooks.useFocusState(scope, cx, node);
    const last = try scope.createState(bool, false);
    try scope.createEffect(.{ .cx = cx, .focus = focus.visible, .open = popup.open.?, .last = last, .search = search, .theme = try cx.themeSignal(scope), .content = popup.content, .label = label }, struct {
        fn run(ctx: anytype) void {
            _ = ctx.theme.get();
            const focused = ctx.focus.get() and @import("control_hint.zig").keyboardFocusOpens(ctx.cx);
            if (focused != ctx.last.*) {
                const can_open = if (ctx.search) |view| view.searchHintCanOpen() else true;
                ctx.open.set(focused and can_open);
                // Consume the suppressed focus edge. Completing a resize is
                // not a focus event and must not replay it.
                ctx.last.* = focused;
            }
            paint(ctx.content, ctx.cx.allocator, S.hint());
            ctx.label.setTextColor(T.current().fg_2);
        }
    }.run);
    return popup;
}

const HostHintAnchor = struct {
    row: *ui.Node,
    fn rect(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const row = self.row.globalRect();
        var parent: ?*ui.Node = self.row;
        while (parent) |node| : (parent = node.parent) {
            if (node.meta.ownership.meta.test_id) |id| if (std.mem.eql(u8, id, "workspace.sidebar")) {
                const panel = node.globalRect();
                return .{ .x = panel.x + panel.w, .y = row.y, .w = 0, .h = row.h };
            };
        }
        return .{ .x = row.x + row.w, .y = row.y, .w = 0, .h = row.h };
    }
};
fn mountHostHint(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, value: []const u8, row: *ui.Node) !ui.widgets.popover.PopoverResult {
    const anchor = try scope.createState(HostHintAnchor, .{ .row = row });
    const popup = try mountHintAnchored(cx, scope, node, value, .right, anchor, null);
    popup.content.meta.ownership.meta.test_id = "sidebar.host.info";
    return popup;
}
/// Marker hint for the row-tail route badge. The row body keeps its full
/// identity hint; this one names the icon itself and states that it opens the
/// live chain card.
fn chainHintText(allocator: std.mem.Allocator, data: HostData) ![]u8 {
    const action = if (std.ascii.eqlIgnoreCase(data.protocol, "sftp")) "SFTP 暂不支持查看实时连接链路" else if (std.ascii.eqlIgnoreCase(data.protocol, "bmc_ikvm")) "点击查看连接详情" else "点击查看连接链路";
    if (data.hops == 0) return std.fmt.allocPrint(allocator, "连接链路 · 直连\n{s}\n{s}", .{ data.route, action });
    return std.fmt.allocPrint(allocator, "连接链路 · 经 {d} 台跳板\n{s}\n{s}", .{ data.hops, data.route, action });
}
fn mountHostChainHint(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, value: []const u8, row: *ui.Node) !ui.widgets.popover.PopoverResult {
    const anchor = try scope.createState(HostHintAnchor, .{ .row = row });
    const popup = try mountHintAnchored(cx, scope, node, value, .right, anchor, null);
    popup.content.meta.ownership.meta.test_id = "sidebar.host.chain-hint";
    return popup;
}
