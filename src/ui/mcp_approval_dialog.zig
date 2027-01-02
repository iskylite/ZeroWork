//! Desktop confirmation modal for external Streamable HTTP MCP actions.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const mcp = @import("../mcp_server/server.zig");

pub const Callbacks = struct {
    context: *anyopaque,
    on_decide: *const fn (*anyopaque, u64, bool) void,
    on_disconnect_all: *const fn (*anyopaque) void,
};

pub const View = struct {
    cx: *ui.Cx,
    parent_scope: *ui.Scope,
    body_scope: ?*ui.Scope = null,
    callbacks: Callbacks,
    open: *ui.Signal(bool),
    dialog: *ui.Node,
    body_host: *ui.Node,
    current_id: u64 = 0,
    last_pending: ?mcp.approval.PendingView = null,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const self = try cx.allocator.create(View);
        errdefer cx.allocator.destroy(self);
        const open = try scope.createSignal(bool, false);
        const modal = try ui.widgets.Modal(.{
            .managed_focus = false,
            .open = open,
            .width = 468,
            .max_height = 460,
            .background = theme.current().overlay,
            .close_on_overlay = false,
            .on_open_change = cx.on(View, self, onOpenChange),
        }).mount(scope, cx);
        if (!modal.portaled) if (cx.root) |root| try root.appendChild(cx.allocator, modal.overlay);

        modal.dialog.meta.ownership.meta.test_id = "mcp.approval.dialog";
        modal.dialog.setStyleInline(cx.allocator, .{
            .width = .{ .px = 468 },
            .max_height = 460,
            .padding = .{ .left = 20, .right = 20, .top = 18, .bottom = 18 },
            .border = .{ .radius = 15, .width = 0.9, .color = theme.current().border.withAlpha(140) },
        });
        const body_host = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 12, .flex_shrink = 0 }, .{});
        try modal.body.appendChild(cx.allocator, body_host);

        self.* = .{
            .cx = cx,
            .parent_scope = scope,
            .callbacks = callbacks,
            .open = open,
            .dialog = modal.dialog,
            .body_host = body_host,
        };
        try scope.onCleanup(View, self, cleanup);
        return self;
    }

    fn cleanup(self: *View) void {
        if (self.body_scope) |s| s.dispose();
        self.cx.allocator.destroy(self);
    }

    fn onOpenChange(self: *View, is_open: bool) void {
        if (!is_open and self.current_id != 0) {
            self.callbacks.on_decide(self.callbacks.context, self.current_id, false);
        }
    }

    pub fn sync(self: *View, pending_opt: ?mcp.approval.PendingView) void {
        const pending = pending_opt orelse {
            if (self.open.get()) {
                self.current_id = 0;
                self.last_pending = null;
                self.open.set(false);
                self.cx.requestRedraw();
            }
            return;
        };
        const needs_rebuild = !self.open.get() or self.current_id != pending.id or
            (self.last_pending == null or self.last_pending.?.remaining_sec != pending.remaining_sec or self.last_pending.?.pending_count != pending.pending_count);
        self.current_id = pending.id;
        self.last_pending = pending;
        if (needs_rebuild) {
            self.rebuild(pending) catch {};
            if (!self.open.get()) self.open.set(true);
            self.cx.requestRedraw();
        }
    }

    fn onReject(self: *View) void {
        if (self.current_id != 0) self.callbacks.on_decide(self.callbacks.context, self.current_id, false);
    }

    fn onApprove(self: *View) void {
        if (self.current_id != 0) self.callbacks.on_decide(self.callbacks.context, self.current_id, true);
    }

    fn onDisconnect(self: *View) void {
        self.callbacks.on_disconnect_all(self.callbacks.context);
    }

    fn rebuild(self: *View, p: mcp.approval.PendingView) !void {
        if (self.body_scope) |old| old.dispose();
        while (self.body_host.children.items.len != 0) {
            const child = self.body_host.children.items[self.body_host.children.items.len - 1];
            self.cx.detachChild(self.body_host, child);
            self.cx.destroyDetached(child);
        }
        const scope = try self.parent_scope.childScope();
        self.body_scope = scope;
        const c = theme.current();

        // Header
        const header = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .justify = .space_between }, .{});
        const title = try ui.text(self.cx, "外部 MCP 操作确认", .{ .font_size = 15, .font_weight = 650, .color = c.fg_1 });
        theme.bindInk(title, "fg_1");
        try header.appendChild(self.cx.allocator, title);

        var badge_buf: [64]u8 = undefined;
        const badge_txt = try scope.allocator.dupe(u8, std.fmt.bufPrint(&badge_buf, "待审批 {d} · 剩余 {d}s", .{ p.pending_count, p.remaining_sec }) catch "");
        const badge = try ui.text(self.cx, badge_txt, .{ .font_size = 11.5, .color = c.fg_2 });
        theme.bindInk(badge, "fg_2");
        try header.appendChild(self.cx.allocator, badge);
        try self.body_host.appendChild(self.cx.allocator, header);

        // Details card
        const card = try ui.box(self.cx, .{
            .width = .fill(),
            .direction = .column,
            .gap = 8,
            .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
            .background = c.surface_2,
            .border = .{ .width = 0.75, .color = c.border.withAlpha(115), .radius = 10 },
        }, .{});
        const client_line = try scope.allocator.dupe(u8, std.fmt.bufPrint(&badge_buf, "来源：{s}", .{p.clientName()}) catch "来源：外部客户端");
        const c_node = try ui.text(self.cx, client_line, .{ .font_size = 12, .font_weight = 500, .color = c.fg_1 });
        theme.bindInk(c_node, "fg_1");
        try card.appendChild(self.cx.allocator, c_node);

        const tool_line = try std.fmt.allocPrint(scope.allocator, "工具：{s}", .{p.toolName()});
        const t_node = try ui.text(self.cx, tool_line, .{ .font_size = 12, .color = c.fg_1 });
        theme.bindInk(t_node, "fg_1");
        try card.appendChild(self.cx.allocator, t_node);

        const target_line = try std.fmt.allocPrint(scope.allocator, "目标：{s}", .{p.targetSlice()});
        const tg_node = try ui.text(self.cx, target_line, .{ .font_size = 12, .color = c.fg_2, .wrap = .word });
        theme.bindInk(tg_node, "fg_2");
        try card.appendChild(self.cx.allocator, tg_node);

        const summary_node = try ui.text(self.cx, try scope.allocator.dupe(u8, p.summarySlice()), .{ .font_size = 11.5, .color = c.fg_2, .wrap = .word });
        theme.bindInk(summary_node, "fg_2");
        try card.appendChild(self.cx.allocator, summary_node);
        try self.body_host.appendChild(self.cx.allocator, card);

        // Actions
        const actions = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .justify = .space_between, .gap = 8 }, .{});
        const disconnect_btn = try ui.widgets.Button(.{
            .label = "断开全部 MCP",
            .variant = .ghost,
            .on_click = self.cx.on(View, self, onDisconnect),
        }).mount(scope, self.cx);
        try actions.appendChild(self.cx.allocator, disconnect_btn);

        const right = try ui.box(self.cx, .{ .direction = .row, .gap = 8, .flex_shrink = 0 }, .{});
        const reject_btn = try ui.widgets.Button(.{
            .label = "拒绝",
            .variant = .secondary,
            .on_click = self.cx.on(View, self, onReject),
        }).mount(scope, self.cx);
        const approve_btn = try ui.widgets.Button(.{
            .label = "批准执行",
            .variant = .primary,
            .on_click = self.cx.on(View, self, onApprove),
        }).mount(scope, self.cx);
        try right.appendChild(self.cx.allocator, reject_btn);
        try right.appendChild(self.cx.allocator, approve_btn);
        try actions.appendChild(self.cx.allocator, right);
        try self.body_host.appendChild(self.cx.allocator, actions);
    }
};
