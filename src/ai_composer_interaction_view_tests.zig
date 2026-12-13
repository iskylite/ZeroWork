//! Native layout and actual Button/Radio/Input event tests for composer requests.
const std = @import("std");
const ui = @import("ui");
const V = @import("ui/ai_composer_interaction_view.zig");
const S = @import("ui/ai_assistant_styles.zig");
const a = std.testing.allocator;
const Fixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    view: *V.View,
    composer: *ui.Node,
    calls: usize = 0,
    ticket: ?V.Ticket = null,
    fn init(self: *Fixture) !void {
        self.* = .{ .cx = try ui.Cx.init(a, std.testing.io), .scope = undefined, .view = undefined, .composer = undefined };
        self.cx.setViewport(600, 456);
        self.cx.root = try ui.box(self.cx, .{ .width = .fill(), .height = .fill(), .direction = .column, .justify = .end }, .{});
        self.scope = try ui.Scope.init(a, null, self.cx.owner);
        self.composer = try ui.boxStyled(self.cx, S.composer, .{});
        self.composer.setStyleInline(a, .{ .position = .relative });
        try self.cx.root.?.appendChild(a, self.composer);
        self.view = try V.View.mount(self.cx, self.scope, .{ .context = self, .act = act });
        try self.composer.appendChild(a, self.view.panel);
        try self.composer.appendChild(a, self.view.actions);
        try self.composer.appendChild(a, self.view.pending);
    }
    fn deinit(self: *Fixture) void {
        self.cx.clearFocus();
        self.scope.dispose();
        self.cx.deinit();
    }
    fn act(raw: *anyopaque, ticket: V.Ticket, _: V.Action) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.ticket == null or !ticket.eql(self.ticket.?)) return error.StaleApproval;
        self.calls += 1;
    }
    fn show(self: *Fixture, snapshot: ?V.Snapshot) !void {
        self.ticket = if (snapshot) |value| value.ticket else null;
        _ = try self.view.update(snapshot);
        self.settle();
    }
    fn settle(self: *Fixture) void {
        self.cx.setTestFrameStep(16) catch unreachable;
        for (0..6) |_| {
            self.cx.advanceFrameClock();
            self.composer.setStyleInline(a, .{ .height = if (self.view.expanded()) self.view.expandedSizing() else .{ .px = 90 } });
            self.cx.layout();
            _ = self.cx.render();
        }
    }
    fn click(self: *Fixture, target: *ui.Node) void {
        const r = target.globalRect();
        self.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
        self.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
        self.settle();
    }
    fn node(self: *Fixture, id: []const u8) *ui.Node {
        return find(self.cx.root.?, id) orelse @panic("missing node");
    }
};
fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}
fn approval(sequence: u64) V.Snapshot {
    return .{ .ticket = .{ .host = .{ .sequence = sequence, .hash = @splat(7) } }, .title = "确认执行命令", .target = "prod-web-01", .detail = "printf approval", .impact = "影响尚未核实。" };
}
fn question() V.Snapshot {
    return .{ .ticket = .{ .question = .{ .context = .{ .conversation_id = .{ .bytes = @splat(1) }, .task_id = .{ .bytes = @splat(2) }, .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 }, .sequence = 1, .operation_id = 1, .turn_id = 1, .arguments_hash = @splat(1) } }, .title = "如何处理？", .options = &.{ .{ .id = "reload", .label = "重载配置", .description = "保留连接" }, .{ .id = "restart", .label = "重启服务" } } };
}
test "composer interaction postpones without a decision and retains question draft and selection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.show(question());
    f.click(f.view.option_rows[1]);
    try std.testing.expectEqualStrings("1", f.view.selected.peek().?);
    f.view.setVisible(false);
    try std.testing.expect(!f.view.expanded());
    f.view.setVisible(true);
    try std.testing.expectEqualStrings("1", f.view.selected.peek().?);
    f.view.custom_text.set("保留自定义答案");
    f.click(f.node("ai.interaction.postpone"));
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    try std.testing.expect(f.view.pendingVisible());
    const pending = f.view.pending.globalRect();
    const composer = f.composer.globalRect();
    try std.testing.expectEqual(@as(f32, 26), pending.h);
    try std.testing.expectApproxEqAbs(composer.y - 8, pending.y + pending.h, 0.1);
    f.click(f.view.pending);
    try std.testing.expect(f.view.expanded());
    try std.testing.expectEqualStrings("1", f.view.selected.peek().?);
    try std.testing.expectEqualStrings("保留自定义答案", f.view.custom_text.peek());
    f.click(f.view.submit_button);
    f.click(f.view.submit_button);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
}
test "composer interaction cancels an in-flight old press before replacing request" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.show(approval(1));
    const r = f.view.accept.globalRect();
    f.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
    try f.show(approval(2));
    f.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
    f.settle();
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.click(f.view.accept);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try f.show(null);
    try std.testing.expect(!f.view.expanded());
    try std.testing.expect(!f.view.pendingVisible());
}
test "composer interaction validates empty custom answer and keeps action row outside long content" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.show(question());
    try std.testing.expect(f.view.panel.globalRect().h > 0 and f.view.panel.globalRect().h < 180);
    try std.testing.expectApproxEqAbs(f.view.panel.globalRect().h + 51, f.composer.globalRect().h, 0.5);
    f.click(f.view.submit_button);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    try std.testing.expect(f.view.error_label.style.display == .flex);
    try std.testing.expect(f.view.custom.node.style.display == .none);
    f.click(f.view.option_rows[6]);
    try std.testing.expect(f.view.custom.node.style.display == .flex);
    try std.testing.expect(f.view.custom_label.style.display == .none);
    try std.testing.expect(f.cx.focus_manager.current_focus == f.view.custom.input_container);
    try std.testing.expectEqualStrings("custom", f.view.selected.peek().?);
    f.click(f.view.submit_button);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    var long = approval(1);
    const detail = try a.alloc(u8, 8000);
    defer a.free(detail);
    @memset(detail, 'x');
    long.detail = detail;
    try f.show(long);
    try std.testing.expectEqual(@as(f32, 190), f.view.panel.globalRect().h);
    const button = f.view.accept.globalRect();
    try std.testing.expect(button.y >= f.view.panel.globalRect().y + 190);
    try std.testing.expect(button.y + button.h <= 456);
    f.cx.setViewport(360, 358);
    f.settle();
    for ([_]*ui.Node{ f.node("ai.interaction.postpone"), f.view.reject, f.view.accept }) |node| {
        const bounds = node.globalRect();
        try std.testing.expect(bounds.x >= 0 and bounds.x + bounds.w <= 346.1);
    }
    try f.show(approval(2));
    try std.testing.expect(f.view.panel.globalRect().h < 180);
    try std.testing.expectApproxEqAbs(f.view.panel.globalRect().h + 51, f.composer.globalRect().h, 0.5);
}

test "composer interaction conflict captions reset for ordinary approval" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const snapshot: V.Snapshot = .{
        .ticket = .{ .conflict = .{ .context = question().ticket.question.context, .sequence = 1, .kind = .paste } },
        .title = "有未确认的粘贴内容",
        .accept_label = "清除粘贴并继续",
        .reject_label = "取消",
    };
    try f.show(snapshot);
    try std.testing.expectEqualStrings("清除粘贴并继续", f.view.accept_text.?.getText().?.content);
    try std.testing.expectEqualStrings("取消", f.view.reject_text.?.getText().?.content);
    try std.testing.expectEqualStrings("取消", f.view.reject.behavior.interaction.a11y.?.label.?);
    f.click(f.view.reject);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expectEqualStrings("取消", f.view.reject.behavior.interaction.a11y.?.label.?);
    try f.show(approval(2));
    try std.testing.expectEqualStrings("允许执行", f.view.accept_text.?.getText().?.content);
    try std.testing.expectEqualStrings("拒绝", f.view.reject_text.?.getText().?.content);
    try std.testing.expectEqualStrings("拒绝执行", f.view.reject.behavior.interaction.a11y.?.label.?);
}

test "composer arbitration pointer decisions preserve terminal focus until normal approval" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const terminal_input = try ui.box(f.cx, .{ .width = .fill(), .height = .{ .px = 120 } }, .{});
    terminal_input.behavior.interaction.focusable = true;
    try f.cx.root.?.appendChild(a, terminal_input);

    var snapshot: V.Snapshot = .{
        .ticket = .{ .conflict = .{ .context = question().ticket.question.context, .sequence = 1, .kind = .ime } },
        .title = "终端输入被组字暂存占用",
        .accept_label = "清除组字并继续",
        .reject_label = "取消",
    };
    for ([_]*ui.Node{ f.view.accept, f.view.reject }, 1..) |button, sequence| {
        snapshot.ticket.conflict.sequence = sequence;
        try f.show(snapshot);
        f.cx.setFocus(terminal_input);
        const r = button.globalRect();
        f.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
        try std.testing.expect(f.cx.focus_manager.current_focus == terminal_input);
        try std.testing.expectEqual(sequence - 1, f.calls);
        f.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
        try std.testing.expect(f.cx.focus_manager.current_focus == terminal_input);
        try std.testing.expectEqual(sequence, f.calls);
    }

    snapshot.ticket.conflict.sequence = 3;
    try f.show(snapshot);
    try std.testing.expect(f.view.accept.behavior.interaction.focusable);
    try std.testing.expect(f.view.accept.behavior.interaction.a11y != null);
    f.cx.setFocus(f.view.accept);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expectEqual(@as(usize, 3), f.calls);

    try f.show(approval(4));
    f.cx.setFocus(terminal_input);
    const r = f.view.accept.globalRect();
    f.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
    try std.testing.expect(f.cx.focus_manager.current_focus == f.view.accept);
    f.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
    try std.testing.expectEqual(@as(usize, 4), f.calls);
}

test "composer interaction keeps route choices beside decisions only when both fit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = approval(1);
    snapshot.route_selectable = true;
    snapshot.route = .batch;
    snapshot.impact = "";
    try f.show(snapshot);
    for ([_]f32{ 600, 360, 600 }) |width| {
        f.cx.setViewport(width, 456);
        f.settle();
        const last = f.view.route_buttons[2].globalRect();
        const first_action = f.view.postpone_button.globalRect();
        try std.testing.expectEqual(@as(f32, 26), first_action.h);
        if (width == 600) {
            try std.testing.expectApproxEqAbs(first_action.y, last.y, 0.1);
            try std.testing.expect(last.x + last.w < first_action.x);
        } else {
            try std.testing.expect(last.y + last.h < first_action.y);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), f.calls);
}
