//! V3 member list over the existing captured, single-source broadcast approval.
const std = @import("std");
const ui = @import("ui");
const S = @import("broadcast_styles.zig");
const Handle = @import("../host/identity.zig").SessionHandle;
pub const Member = struct { id: u64, owner: ?Handle = null, name: []const u8, endpoint: []const u8, source: bool = false, selected: bool = false, available: bool = false, unavailable_reason: []const u8 = "不可用" };
pub const Snapshot = struct { group: u32, name: []const u8, running: bool, can_enable: bool, members: []const Member };
const Owned = struct {
    arena: std.heap.ArenaAllocator,
    snapshot: Snapshot,
    fn init(allocator: std.mem.Allocator, source: Snapshot) !Owned {
        var self: Owned = .{ .arena = .init(allocator), .snapshot = source };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.snapshot.name = try a.dupe(u8, source.name);
        const members = try a.dupe(Member, source.members);
        self.snapshot.members = members;
        for (members) |*member| {
            member.name = try a.dupe(u8, member.name);
            member.endpoint = try a.dupe(u8, member.endpoint);
            member.unavailable_reason = try a.dupe(u8, member.unavailable_reason);
        }
        return self;
    }
};
pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    root: *ui.Node,
    open: *ui.Signal(bool),
    content: *ui.Node,
    control: *ui.Node,
    summary: *ui.Node = undefined,
    minimum: *ui.Node = undefined,
    close_hint: *ui.Signal([]const u8) = undefined,
    control_label: *ui.Signal([]const u8),
    control_style: *ui.Signal(@FieldType(ui.widgets.ControlShellConfig, "style")),
    disabled: *ui.Signal(bool),
    control_hover: *ui.Signal(?@FieldType(ui.widgets.ControlShellConfig, "style")),
    render_scope: ?*ui.Scope = null,
    current: ?Owned = null,
    pending: ?Owned = null,
    anchor_id: ?u32 = null,
    mascot: ?*@import("mascot_island.zig").View = null,
    chrome: *ui.Node = undefined,
    anchor_rect: ui.widgets.popover.AnchorRect = .{ .x = 8, .y = 8, .w = 0, .h = 0 },
    focus_member: ?u64 = null,
    requested: bool = false,
    group_id: u32 = 0,
    running: bool = false,
    hooks: struct { context: *anyopaque, resolve: *const fn (*anyopaque, u32, bool) void, select: ?*const fn (*anyopaque, u32, Handle, bool) void = null },

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, hooks: @FieldType(View, "hooks")) !*View {
        return mountDocked(cx, scope, hooks, null);
    }
    pub fn mountDocked(cx: *ui.Cx, scope: *ui.Scope, hooks: @FieldType(View, "hooks"), mascot: ?*@import("mascot_island.zig").View) !*View {
        const self = try cx.allocator.create(View);
        self.* = .{ .cx = cx, .scope = undefined, .root = undefined, .open = try scope.createSignal(bool, false), .content = undefined, .control = undefined, .control_label = try scope.createText("全部开启", .{}), .control_style = try scope.createSignal(@FieldType(ui.widgets.ControlShellConfig, "style"), S.control(true)), .disabled = try scope.createSignal(bool, false), .control_hover = try scope.createSignal(?@FieldType(ui.widgets.ControlShellConfig, "style"), S.controlHover(true)), .hooks = hooks, .mascot = mascot };
        try scope.onCleanup(View, self, cleanup);
        const popup_props: ui.widgets.popover.PopoverProps = .{ .trigger = .manual, .position = @as(ui.widgets.popover.PopoverPosition, if (mascot != null) .bottom_start else .top_end), .open = .bindTo(self.open), .width = if (mascot != null) null else S.width, .max_height = S.maximum_height, .offset = .{ .static = if (mascot != null) 0 else @as(f32, 6) }, .constrain_width_to_viewport = mascot == null, .viewport_padding = if (mascot != null) 0 else 8, .flip = mascot == null, .clip_subtree_to_chrome = mascot != null, .enter_transition = @as(@FieldType(ui.widgets.popover.PopoverProps, "enter_transition"), if (mascot != null) .none else .scale_fade), .exit_transition = @as(@FieldType(ui.widgets.popover.PopoverProps, "exit_transition"), if (mascot != null) .none else .scale_fade), .on_open_change = cx.on(View, self, changed), .anchor = .{ .virtual = .{ .ctx = self, .getRect = anchorRect } } };
        const popup = try ui.widgets.Popover(popup_props).mount(scope, cx);
        self.scope = popup.scope;
        self.root = popup.content;
        self.chrome = popup.chrome;
        self.root.setStyleInline(cx.allocator, S.panel());
        try cx.root.?.appendChild(cx.allocator, popup.wrapper);
        self.root.meta.ownership.meta.test_id = "group.broadcast.card";
        const head = try ui.box(cx, S.header(), .{});
        try head.appendChild(cx.allocator, try S.theme.icon(cx, ui.icons.get("radio").?, "accent_ink", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 } }));
        try head.appendChild(cx.allocator, try ui.textStyled(cx, S.titleText, "输入广播"));
        try head.appendChild(cx.allocator, try ui.spacer(cx));
        self.summary = try ui.text(cx, "", .{ .font_size = 11, .font_weight = 500, .color = S.theme.current().fg_2 });
        self.summary.meta.ownership.meta.test_id = "group.broadcast.summary";
        try head.appendChild(cx.allocator, self.summary);
        const close = try ui.widgets.Button(.{ .icon_only = true, .icon_asset = ui.icons.x, .variant = .ghost, .a11y_label = "收起广播信息", .base_style = try S.theme.paintSignal(@FieldType(ui.widgets.ControlShellConfig, "style"), cx, self.scope, S.close, .{}), .hover_style = try S.theme.paintSignal(?@FieldType(ui.widgets.ControlShellConfig, "style"), cx, self.scope, S.controlHover, .{false}), .on_click = cx.on(View, self, hide) }).mount(self.scope, cx);
        close.meta.ownership.meta.test_id = "group.broadcast.close";
        self.close_hint = try self.scope.createText("收起广播信息", .{});
        const close_tip = try @import("control_hint.zig").mount(cx, self.scope, close, self.close_hint, .{ .id = "group.broadcast.close.tooltip", .visible = self.open, .layout = .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .flex_shrink = 0 } });
        try head.appendChild(cx.allocator, close_tip.wrapper);
        try self.root.appendChild(cx.allocator, head);
        const scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical, .rubber_band_y = false }).mount(self.scope, cx);
        scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .min_height = 0 });
        scroll.container.meta.ownership.meta.test_id = "group.broadcast.viewport";
        scroll.content.setStyleInline(cx.allocator, S.body());
        self.content = scroll.content;
        try self.root.appendChild(cx.allocator, scroll.container);
        const footer = try ui.box(cx, S.row(), .{});
        footer.meta.ownership.meta.test_id = "group.broadcast.footer";
        const minimum = try ui.textStyled(cx, S.secondaryText, "没有在线可写会话");
        self.minimum = minimum;
        minimum.meta.ownership.meta.test_id = "group.broadcast.requirement";
        minimum.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0, .height = .{ .px = 16 } });
        try footer.appendChild(cx.allocator, minimum);
        self.control = try ui.widgets.Button(.{ .label = self.control_label, .variant = .primary, .base_style = self.control_style, .hover_style = self.control_hover, .disabled = self.disabled, .on_click = cx.on(View, self, accept) }).mount(self.scope, cx);
        try @import("app_theme.zig").stylePrimary(cx, self.scope, self.control, self.disabled);
        self.control.meta.ownership.meta.test_id = "group.broadcast.accept";
        try footer.appendChild(cx.allocator, self.control);
        try self.root.appendChild(cx.allocator, footer);
        if (mascot == null) try @import("compact_overlay_layout.zig").mount(cx, self.scope, self.root, scroll.container, scroll.content, S.fixed_height, S.maximum_height - S.fixed_height, null, 0);
        try scope.createEffect(.{ .view = self, .publication = try cx.themeSignal(scope) }, struct {
            fn paint(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.view.root.setStyleInline(ctx.view.cx.allocator, S.panel());
                ctx.view.control_style.set(S.control(true));
                ctx.view.control_hover.set(S.controlHover(true));
            }
        }.paint);
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }
    pub fn show(self: *View, snapshot: Snapshot, trigger: *ui.Node) !void {
        var owned = try Owned.init(self.cx.allocator, snapshot);
        errdefer owned.arena.deinit();
        if (self.pending) |*old| old.arena.deinit();
        self.pending = owned;
        self.group_id = snapshot.group;
        self.running = snapshot.running;
        self.anchor_id = trigger.id;
        self.control_label.set(if (snapshot.running) "全部关闭" else "全部开启");
        self.control_style.set(S.control(true));
        self.control_hover.set(S.controlHover(true));
        self.disabled.set(!snapshot.running and !snapshot.can_enable);
        try self.minimum.setTextContent(self.cx.allocator, if (!snapshot.running and !snapshot.can_enable) "没有在线可写会话" else "仅同步 Shell 输入，不广播内置指令。");
        self.close_hint.set(if (snapshot.running) "收起广播信息，广播继续" else "收起广播信息");
        if (!self.open.peek()) self.requested = true;
        self.root.markLayoutDirty();
        self.cx.requestRedraw();
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.pending != null) {
            self.render() catch return .done;
            return .needs_layout;
        }
        if (!self.open.peek() and !self.requested) return .done;
        const trigger = find(self.cx.root orelse return .done, self.anchor_id orelse return .done) orelse {
            self.dismiss();
            return .done;
        };
        if (!trigger.isDisplayedInTree() or trigger.globalRect().w <= 0) {
            if (self.open.peek()) self.dismiss();
            return .done;
        }
        const rect = trigger.globalRect();
        if (self.mascot != null) {
            const r = self.docked() orelse {
                self.dismiss();
                return .done;
            };
            const w = self.root.style.width;
            const h = self.root.style.height;
            if (w != .px or h != .px or w.px != r.w or h.px != r.h) {
                self.root.setStyleInline(self.cx.allocator, .{ .width = .{ .px = r.w }, .height = .{ .px = r.h } });
                self.chrome.setStyleInline(self.cx.allocator, .{ .width = .{ .px = r.w }, .height = .{ .px = r.h } });
            }
            @import("mascot_island.zig").View.publishPanelOrigin(self.chrome, r);
        }
        const next: ui.widgets.popover.AnchorRect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
        if (self.requested) {
            self.requested = false;
            self.anchor_rect = next;
            self.root.setDisplay(.flex);
            self.open.set(true);
            self.cx.setFocus(self.control);
            self.cx.requestRedraw();
            return .needs_layout;
        }
        if (!std.meta.eql(next, self.anchor_rect)) {
            self.anchor_rect = next;
            self.root.markLayoutDirty();
            self.cx.requestRedraw();
            return .needs_layout;
        }
        return .done;
    }
    fn render(self: *View) !void {
        self.cx.invalidateReferencesTo(self.content);
        if (self.render_scope) |old| old.dispose();
        self.render_scope = null;
        while (self.content.children.items.len > 0) {
            const child = self.content.children.items[self.content.children.items.len - 1];
            self.cx.detachChild(self.content, child);
            self.cx.destroyDetached(child);
        }
        if (self.current) |*old| old.arena.deinit();
        self.current = self.pending;
        self.pending = null;
        const scope = try self.scope.childScope();
        self.render_scope = scope;
        const snapshot = self.current.?.snapshot;
        var count: usize = 0;
        for (snapshot.members) |member| if (member.selected) {
            count += 1;
        };
        var buffer: [64]u8 = undefined;
        try self.summary.setTextContent(self.cx.allocator, if (snapshot.running) try std.fmt.bufPrint(&buffer, "{d}/{d} 已开启", .{ count, snapshot.members.len }) else "已关闭");
        self.summary.setTextColor(if (snapshot.running) S.theme.current().ok_ink else S.theme.current().fg_2);
        if (snapshot.running) S.theme.bindInk(self.summary, "ok_ink") else S.theme.bindInk(self.summary, "fg_2");
        const group = try ui.textStyled(self.cx, S.groupName, snapshot.name);
        group.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 16 }, .min_width = 0 });
        try self.content.appendChild(self.cx.allocator, group);
        const members = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 4, .flex_shrink = 0 }, .{});
        for (snapshot.members) |member| {
            const row = try ui.boxStyled(self.cx, S.memberPaint, .{});
            row.meta.ownership.meta.test_id = try std.fmt.allocPrint(self.current.?.arena.allocator(), "group.broadcast.member.{d}", .{member.id});
            const action = try scope.createState(Selection, .{ .view = self, .group = snapshot.group, .owner = member.owner, .id = member.id });
            const selected = try scope.createSignal(bool, member.selected);
            const check = try ui.widgets.Checkbox(.{ .checked = ui.split(selected, self.cx.on(Selection, action, Selection.changed)), .disabled = !member.available, .box_size = @as(f32, 14) }).mount(scope, self.cx);
            check.meta.ownership.meta.test_id = try std.fmt.allocPrint(self.current.?.arena.allocator(), "group.broadcast.member.{d}.select", .{member.id});
            if (check.behavior.interaction.a11y) |*attrs| attrs.label = member.name;
            try row.appendChild(self.cx.allocator, check);
            const dot = try ui.box(self.cx, .{ .width = .{ .px = 5 }, .height = .{ .px = 5 }, .background = if (member.available) S.theme.current().ok_ink else S.theme.current().fg_3, .border = .{ .radius = 3 }, .flex_shrink = 0 }, .{});
            dot.meta.per_frame.hooks.on_theme = if (member.available) onlineDot else unavailableDot;
            try row.appendChild(self.cx.allocator, dot);
            const identity = try ui.box(self.cx, .{ .width = .fill(), .flex = 1, .min_width = 0, .direction = .column, .gap = 1 }, .{});
            const name = try ui.textStyled(self.cx, S.memberName, member.name);
            name.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 16 }, .min_width = 0 });
            try identity.appendChild(self.cx.allocator, name);
            const endpoint = try ui.textStyled(self.cx, S.memberEndpoint, member.endpoint);
            endpoint.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 14 }, .min_width = 0 });
            try identity.appendChild(self.cx.allocator, endpoint);
            try row.appendChild(self.cx.allocator, identity);
            if (!member.available or member.source) try row.appendChild(self.cx.allocator, try ui.textStyled(self.cx, S.secondaryText, if (member.available) "当前" else member.unavailable_reason));
            try members.appendChild(self.cx.allocator, row);
            if (self.focus_member == member.id) {
                self.cx.setFocus(check);
                self.focus_member = null;
            }
        }
        try self.content.appendChild(self.cx.allocator, members);
    }
    pub fn dismiss(self: *View) void {
        self.requested = false;
        self.open.set(false);
        self.root.setDisplay(.none);
        self.cx.requestRedraw();
    }
    pub fn hide(self: *View) void {
        self.dismiss();
        if (!self.running) self.hooks.resolve(self.hooks.context, self.group_id, false);
    }
    fn docked(self: *View) ?ui.ComputedRect {
        const m = self.mascot orelse return null;
        const height = @min(S.maximum_height, S.fixed_height + self.content.globalRect().h);
        return m.workspacePanelRect(m.slot(.broadcast).globalRect(), S.width, @max(155, height), 272, 155);
    }

    fn anchorRect(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.mascot != null) {
            const r = self.docked() orelse return .{ .x = -1e6, .y = -1e6, .w = 0, .h = 0 };
            return .{ .x = r.x, .y = r.y, .w = 0, .h = 0 };
        }
        if (self.cx.root) |root| if (self.anchor_id) |id| if (find(root, id)) |trigger| {
            const rect = trigger.globalRect();
            if (trigger.isDisplayedInTree() and rect.w > 0) return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
        };
        return self.anchor_rect;
    }
    fn changed(self: *View, value: bool) void {
        if (!value) self.hide();
    }
    fn accept(self: *View) void {
        if (!self.disabled.peek()) self.hooks.resolve(self.hooks.context, self.group_id, true);
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        if (self.current) |*owned| owned.arena.deinit();
        if (self.pending) |*owned| owned.arena.deinit();
        self.cx.allocator.destroy(self);
    }
    const Selection = struct {
        view: *View,
        group: u32,
        owner: ?Handle,
        id: u64,
        fn changed(self: *Selection, value: bool) void {
            const callback = self.view.hooks.select orelse return;
            const owner = self.owner orelse return;
            self.view.focus_member = self.id;
            callback(self.view.hooks.context, self.group, owner, value);
        }
    };
    fn find(node: *ui.Node, id: u32) ?*ui.Node {
        if (node.id == id) return node;
        for (node.children.items) |child| if (find(child, id)) |found| return found;
        return null;
    }
};

fn onlineDot(node: *ui.Node, _: *const ui.ThemeTokens, _: std.mem.Allocator) void {
    node.setBackground(S.theme.current().ok_ink);
}
fn unavailableDot(node: *ui.Node, _: *const ui.ThemeTokens, _: std.mem.Allocator) void {
    node.setBackground(S.theme.current().fg_3);
}
