//! Confirmation shown before a SOCKS listener is bound to 0.0.0.0.
//!
//! This is a stateful production view, rather than a design annotation: the
//! red warning is only mounted when the caller has explicitly requested a
//! LAN-facing bind.  Enter is deliberately ignored; the destructive action
//! is available through the visible confirmation button only.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const forwarding = @import("../proto/ssh/socks5_listener.zig");

/// A session's frozen route plus exit index identifies the actual SSH exit.
pub const ApprovalScope = struct {
    owner: @import("../host/identity.zig").SessionHandle,
    mode: forwarding.ForwardMode,
    exit_index: ?usize,
    port: u16,
    target: forwarding.Target,

    pub fn eql(self: ApprovalScope, other: ApprovalScope) bool {
        return std.meta.eql(self, other);
    }
};

pub const Hooks = struct {
    context: *anyopaque,
    confirm: *const fn (*anyopaque, []const u8) void,
    cancel: *const fn (*anyopaque) void,
    overlay_owner: ?*const fn (*anyopaque) ?*ui.Node = null,
};

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    hooks: Hooks,
    root: *ui.Node,
    card: *ui.Node,
    frame: *ui.Node = undefined,
    open: *ui.Signal(bool) = undefined,
    portaled: bool = false,
    body: ui.widgets.ScrollAreaResult,
    bind_text: *ui.Node,
    heading: *ui.Node = undefined,
    intro: *ui.Node = undefined,
    confirm_button: *ui.Node,
    visible: bool = false,
    pending_bind: std.ArrayList(u8) = .empty,
    focus_pending: bool = false,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, hooks: Hooks) !*View {
        const self = try cx.allocator.create(View);
        self.* = .{
            .cx = cx,
            .scope = scope,
            .hooks = hooks,
            .root = undefined,
            .card = undefined,
            .body = undefined,
            .bind_text = undefined,
            .confirm_button = undefined,
        };
        try scope.onCleanup(View, self, cleanup);

        self.open = try scope.createSignal(bool, false);
        const modal = try ui.widgets.Modal(.{ .open = self.open, .width = 430, .max_height = 450, .background = theme.current().overlay, .managed_focus = hooks.overlay_owner == null, .close_on_overlay = false, .enter_transition = .scale_fade, .exit_transition = .scale_fade, .on_open_change = cx.on(View, self, modalChanged) }).mount(scope, cx);
        if (hooks.overlay_owner) |get| _ = try @import("scoped_modal.zig").bind(cx, scope, modal, .{ .owner = .{ .resolve = .{ .context = hooks.context, .get = get } } });
        self.root = modal.overlay;
        self.root.setDisplay(.none);
        self.card = modal.dialog;
        self.frame = modal.body;
        self.portaled = modal.portaled;
        self.root.meta.ownership.meta.test_id = "forward.exposure";
        self.card.meta.ownership.meta.test_id = "forward.exposure.card";
        self.card.setStyleInline(cx.allocator, .{ .width = .{ .px = 430 }, .direction = .column });
        try scope.createEffect(.{ .cx = cx, .card = self.card, .publication = try cx.themeSignal(scope) }, struct {
            fn paint(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.card.setStyleInline(ctx.cx.allocator, shellStyle());
            }
        }.paint);
        self.frame.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .column, .gap = 0 });
        self.frame.setStyleInline(cx.allocator, .{ .padding = ui.Padding.all(20) });
        self.card.behavior.interaction.focusable = true;
        self.card.behavior.events.on_key_down = onKeyDown;
        self.card.behavior.events.key_context = @ptrCast(self);

        const heading = try ui.text(cx, "确认开放局域网访问", .{
            .font_size = 15,
            .font_weight = 700,
            .color = theme.current().danger_ink,
            .wrap = .word,
        });
        theme.bindInk(heading, "danger_ink");
        self.heading = heading;
        self.body = try ui.widgets.ScrollArea(.{ .direction = .vertical }).mount(scope, cx);
        self.body.container.style.width = .fill();
        self.body.container.style.height = .{ .fit = .{} };
        self.body.content.style.width = .fill();
        self.body.content.style.flex_shrink = 0;
        try self.frame.appendChild(cx.allocator, self.body.container);
        const title_row = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 }, .{});
        try title_row.appendChild(cx.allocator, try theme.icon(cx, ui.icons.shield_alert, "danger_ink", .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 }));
        try title_row.appendChild(cx.allocator, heading);
        try self.body.content.appendChild(cx.allocator, title_row);
        const intro = try ui.text(cx, "转发将绑定到 0.0.0.0。局域网内的其他设备可以访问此监听端口。", .{
            .font_size = 12,
            .color = theme.current().fg_2,
            .wrap = .word,
            .line_height = 1.45,
        });
        theme.bindInk(intro, "fg_2");
        self.intro = intro;
        intro.style.margin = .{ .top = 8, .bottom = 0, .left = 0, .right = 0 };
        try self.body.content.appendChild(cx.allocator, intro);

        self.bind_text = try ui.text(cx, "绑定地址：0.0.0.0", .{ .font_size = 11.5, .color = theme.current().fg_1, .use_monospace_font = true });
        theme.bindInk(self.bind_text, "fg_1");
        if (self.bind_text.getText()) |copy| {
            var wrapped = copy;
            wrapped.wrap = .word;
            self.bind_text.setText(wrapped);
        }
        try self.body.content.appendChild(cx.allocator, self.bind_text);

        const foot = try ui.box(cx, .{
            .width = .fill(),
            .direction = .row,
            .justify = .end,
            .gap = 9,
            .margin = .{ .top = 16, .bottom = 0, .left = 0, .right = 0 },
            .flex_shrink = 0,
        }, .{});
        _ = try button(self, foot, "取消", false);
        self.confirm_button = try button(self, foot, "确认开放", true);
        try self.frame.appendChild(cx.allocator, foot);
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }

    /// Copies the requested bind address. Caller may release its draft after return.
    pub fn show(self: *View, bind: []const u8) !void {
        try self.heading.setTextContent(self.cx.allocator, "确认开放局域网访问");
        try self.intro.setTextContent(self.cx.allocator, "转发将绑定到本机的 0.0.0.0。其他设备可通过此端口访问转发目标，无需额外认证。");
        self.pending_bind.clearRetainingCapacity();
        try self.pending_bind.appendSlice(self.cx.allocator, bind);
        var buf: [96]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "绑定地址：{s}", .{bind});
        try self.bind_text.setTextContent(self.cx.allocator, label);
        self.visible = true;
        self.open.set(true);
        self.focus_pending = true;
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    pub fn showScoped(self: *View, bind: []const u8, request: ApprovalScope, exit_name: []const u8) !void {
        try self.show(bind);
        if (request.mode == .remote) {
            try self.heading.setTextContent(self.cx.allocator, "确认开放 SSH 端监听");
            try self.intro.setTextContent(self.cx.allocator, "将在所选 SSH 出口申请 0.0.0.0 监听，连接会转发到本机目标。实际可访问范围受服务端 GatewayPorts 与网络策略限制。");
        }
        const label = try std.fmt.allocPrint(self.cx.allocator, "{s} · 出口 {s} · {s}:{d}", .{ switch (request.mode) {
            .socks5 => @as([]const u8, "SOCKS5"),
            .local => "Local",
            .remote => "Remote",
        }, exit_name, bind, request.port });
        defer self.cx.allocator.free(label);
        try self.bind_text.setTextContent(self.cx.allocator, label);
    }

    pub fn showBackground(self: *View, bind: []const u8, port: u16, name: []const u8) !void {
        try self.show(bind);
        const label = try std.fmt.allocPrint(self.cx.allocator, "后台转发 · {s} · {s}:{d}", .{ name, bind, port });
        defer self.cx.allocator.free(label);
        try self.bind_text.setTextContent(self.cx.allocator, label);
    }

    fn modalChanged(self: *View, value: bool) void {
        if (!value and self.visible) self.cancelNow();
    }
    pub fn hide(self: *View) void {
        self.visible = false;
        self.open.set(false);
        self.root.setDisplay(.none);
        self.cx.requestRedraw();
    }

    fn confirmNow(self: *View) void {
        if (!self.visible or self.pending_bind.items.len == 0) return;
        self.hide();
        self.hooks.confirm(self.hooks.context, self.pending_bind.items);
    }

    fn cancelNow(self: *View) void {
        if (!self.visible) return;
        self.hide();
        self.hooks.cancel(self.hooks.context);
    }

    fn onConfirmClick(self: *View) void {
        self.confirmNow();
    }
    fn onCancelClick(self: *View) void {
        self.cancelNow();
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        return if (self.updateGeometry()) .needs_layout else .done;
    }

    pub fn updateGeometry(self: *View) bool {
        if (!self.visible) return false;
        const bounds: ui.ComputedRect = if (self.hooks.overlay_owner) |get| blk: {
            const owner = get(self.hooks.context) orelse return false;
            if (!owner.isDisplayedInTree()) return false;
            break :blk owner.globalRect();
        } else .{ .x = 0, .y = 0, .w = self.cx.viewport.width, .h = self.cx.viewport.height };
        const width = @max(@as(f32, 1), @min(@as(f32, 430), bounds.w - 32));
        const natural = self.body.content.globalRect().h;
        const body_h = @max(@as(f32, 1), @min(natural, bounds.h - 122));
        var changed = false;
        if (self.frame.style.padding.left != 20) {
            self.frame.setStyleInline(self.cx.allocator, .{ .padding = ui.Padding.all(20) });
            changed = true;
        }
        const total = body_h + 90;
        if (self.card.style.height != .px or @abs(self.card.style.height.px - total) > 0.5) {
            self.card.setStyleInline(self.cx.allocator, .{ .height = .{ .px = total } });
            changed = true;
        }
        if (self.card.style.width != .px or @abs(self.card.style.width.px - width) > 0.5) {
            self.card.setStyleInline(self.cx.allocator, .{ .width = .{ .px = width } });
            changed = true;
        }
        if (self.body.container.style.height != .px or @abs(self.body.container.style.height.px - body_h) > 0.5) {
            self.body.container.setStyleInline(self.cx.allocator, .{ .height = .{ .px = body_h } });
            changed = true;
        }
        if (changed) {
            self.card.markLayoutDirty();
            self.cx.requestRedraw();
            return true;
        }
        if (self.focus_pending and self.card.isDisplayedInTree()) {
            self.cx.setFocus(self.card);
            self.focus_pending = false;
        }
        return false;
    }

    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        self.pending_bind.deinit(self.cx.allocator);
        self.cx.allocator.destroy(self);
    }
};

/// Floating pane shell: shared pane glass, 14pt radius and pane shadow. Republished
/// from the theme publication so a palette switch repaints this dialog in place.
fn shellStyle() ui.BoxStyle {
    return .{ .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .shadow = theme.floatingPaneShadow() };
}

/// Action recipe; the danger fill keeps a readable ink on every imported palette.
fn actionStyle(danger: bool) @FieldType(ui.widgets.ControlShellConfig, "style") {
    const fill = if (danger) theme.current().danger_ink else theme.current().well;
    return .{ .width = .{ .px = 112 }, .height = .{ .px = 34 }, .background = fill, .text_color = if (danger) theme.actionForeground(fill) else theme.current().fg_1, .font_size = 12, .corner_radius = 8, .border_width = 0 };
}

fn button(self: *View, parent: *ui.Node, label: []const u8, comptime danger: bool) !*ui.Node {
    const base_style = try theme.paintSignal(@FieldType(ui.widgets.ControlShellConfig, "style"), self.cx, self.scope, actionStyle, .{danger});
    const node = try ui.widgets.Button(.{ .label = label, .variant = @as(ui.widgets.ButtonVariant, if (danger) .danger else .secondary), .base_style = base_style, .on_click = self.cx.on(View, self, if (danger) View.onConfirmClick else View.onCancelClick), .on_event = if (danger) pointerOnly else null }).mount(self.scope, self.cx);
    node.meta.ownership.meta.test_id = if (danger) "forward.exposure.confirm" else "forward.exposure.cancel";
    try parent.appendChild(self.cx.allocator, node);
    return node;
}
fn pointerOnly(event: ui.events.Event, _: ?*anyopaque) ui.events.EventResult {
    switch (event) {
        .key_down => |key| if (key.key == .@"return" or key.key == .space) return .stop,
        .key_up => |key| if (key.key == .@"return" or key.key == .space) return .stop,
        else => {},
    }
    return .ignored;
}

fn onKeyDown(key: ui.events.KeyCode, _: ui.events.Modifiers, raw: ?*anyopaque) ui.events.EventResult {
    const self: *View = @ptrCast(@alignCast(raw orelse return .ignored));
    if (key == .escape) {
        self.cancelNow();
        return .stop;
    }
    // Enter intentionally does not confirm: only an explicit click opens LAN access.
    return if (key == .@"return") .stop else .ignored;
}

pub fn mount(cx: *ui.Cx, scope: *ui.Scope, hooks: Hooks) !*View {
    return View.mount(cx, scope, hooks);
}
