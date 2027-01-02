//! In-panel read-only history surface. It replaces the Composer while the
//! panel shows a conversation this Tab does not own (bound elsewhere, or whose
//! original environment can no longer be verified). Entering or leaving it
//! never touches the Owner's running background sessions.
const ui = @import("ui");
const T = @import("app_theme.zig");
const S = @import("ai_sessions_styles.zig");
const theme = @import("../ui/app_theme.zig");

pub const Action = enum { back, locate, copy_text, use_copy, restore, dismiss };

pub const Status = enum {
    bound_elsewhere,
    environment_unknown,
    unbound_history,
    loading,
    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .bound_elsewhere => "已绑定于其他标签页 · 只读查看",
            .environment_unknown => "原环境无法核实 · 只读查看",
            .unbound_history => "历史环境 · 只读查看",
            .loading => "正在加载…",
        };
    }
    pub fn testId(self: Status) []const u8 {
        return switch (self) {
            .bound_elsewhere => "ai.readonly.status.bound_elsewhere",
            .environment_unknown => "ai.readonly.status.environment_unknown",
            .unbound_history => "ai.readonly.status.unbound",
            .loading => "ai.readonly.status.loading",
        };
    }
};

pub const Hooks = struct {
    context: *anyopaque,
    act: *const fn (*anyopaque, Action) void,
};

const Button = struct {
    hooks: Hooks,
    action: Action,
    fn run(self: *Button) void {
        self.hooks.act(self.hooks.context, self.action);
    }
};

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    hooks: Hooks,
    root: *ui.Node,
    status_text: *ui.Node,
    status_icon: *ui.Node,
    actions: *ui.Node,
    /// Per-mount button scopes, disposed before the action row is rebuilt.
    row_scope: ?*ui.Scope = null,
    painted_status: ?Status = null,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, anchor: *ui.Node, hooks: Hooks) !*View {
        const root = try ui.box(cx, barStyle(), .{});
        root.meta.ownership.meta.test_id = "ai.readonly";
        root.setDisplay(.none);
        const heading = try ui.box(cx, S.actions(), .{});
        heading.setStyleInline(cx.allocator, .{ .justify = .start, .height = .{ .fit = .{} }, .align_items = .center });
        const status_icon = try ui.iconTint(cx, ui.icons.get("eye").?, T.current().fg_2, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 });
        status_icon.meta.ownership.meta.test_id = "ai.readonly.icon";
        try heading.appendChild(cx.allocator, status_icon);
        const status_text = try ui.text(cx, "", statusStyle());
        status_text.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try heading.appendChild(cx.allocator, status_text);
        const dismiss = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = 14, .a11y_label = "退出只读查看", .base_style = S.rowAction(), .on_click = cx.on(Button, try scope.createState(Button, .{ .hooks = hooks, .action = .dismiss }), Button.run) }).mount(scope, cx);
        dismiss.meta.ownership.meta.test_id = "ai.readonly.close";
        try heading.appendChild(cx.allocator, dismiss);
        try root.appendChild(cx.allocator, heading);
        const actions = try ui.box(cx, S.actions(), .{});
        actions.setStyleInline(cx.allocator, .{ .justify = .end, .height = .{ .fit = .{} }, .flex_wrap = .wrap });
        actions.meta.ownership.meta.test_id = "ai.readonly.actions";
        try root.appendChild(cx.allocator, actions);
        const self = try scope.createState(View, .{ .cx = cx, .scope = scope, .hooks = hooks, .root = root, .status_text = status_text, .status_icon = status_icon, .actions = actions });
        try scope.createEffect(.{ .publication = try cx.themeSignal(scope), .view = self }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.view.retheme();
            }
        }.run);
        try anchor.appendChild(cx.allocator, root);
        return self;
    }

    pub fn show(self: *View, status: Status, options: struct { can_back: bool, can_locate: bool, can_copy_text: bool, can_use_copy: bool, can_restore: bool }) !void {
        try self.status_text.setTextContent(self.cx.allocator, status.label());
        self.status_text.meta.ownership.meta.test_id = status.testId();
        self.painted_status = status;
        if (self.row_scope) |old| old.dispose();
        const scope = try self.scope.childScope();
        self.row_scope = scope;
        while (self.actions.children.items.len != 0) {
            const child = self.actions.children.items[0];
            self.cx.detachChild(self.actions, child);
            self.cx.destroyDetached(child);
        }
        if (options.can_back) try self.button(scope, .back, "返回当前会话", "arrow-left", false, "ai.readonly.back");
        if (options.can_locate) try self.button(scope, .locate, "定位原持有者", "locate-fixed", false, "ai.readonly.locate");
        if (options.can_copy_text) try self.button(scope, .copy_text, "仅复制对话文本", "copy", false, "ai.readonly.copy");
        if (options.can_use_copy) try self.button(scope, .use_copy, "使用会话副本", "copy-plus", false, "ai.readonly.copy_use");
        if (options.can_restore) try self.button(scope, .restore, "恢复到原环境", "rotate-ccw", false, "ai.readonly.restore");
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    pub fn hide(self: *View) void {
        self.root.setDisplay(.none);
    }

    fn button(self: *View, scope: *ui.Scope, action: Action, label: []const u8, icon: []const u8, primary: bool, test_id: []const u8) !void {
        const state = try scope.createState(Button, .{ .hooks = self.hooks, .action = action });
        var style = S.control(false);
        if (primary) style.background = T.current().accent.withAlpha(36);
        const node = try ui.widgets.Button(.{ .label = label, .a11y_label = label, .icon_asset = ui.icons.get(icon), .icon_size = 13, .variant = .secondary, .base_style = style, .on_click = self.cx.on(Button, state, Button.run) }).mount(scope, self.cx);
        node.meta.ownership.meta.test_id = test_id;
        try self.actions.appendChild(self.cx.allocator, node);
    }

    fn retheme(self: *View) void {
        if (self.painted_status) |status| self.status_text.setTextContent(self.cx.allocator, status.label()) catch {};
        self.status_text.setTextColor(T.current().fg_2);
        _ = self.status_icon.setTint(T.current().fg_2);
        self.cx.requestRedraw();
    }
};

fn barStyle() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .flex_shrink = 0, .direction = .column, .gap = 8, .padding = .{ .left = 14, .right = 14, .top = 8, .bottom = 8 }, .background = theme.popupInset(), .border = .{ .radius = theme.radius.inset_card } };
}
fn statusStyle() ui.TextStyle {
    return .{ .font_size = 11, .line_height = 16.0 / 11.0, .font_weight = 500, .color = T.current().fg_2, .wrap = .word };
}
