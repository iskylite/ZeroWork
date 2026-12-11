const std = @import("std");
const ui = @import("ui");
const V = @import("ui/ai_recovery_view.zig");
fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |value| return value;
    return null;
}
test "recovery buttons keep captured group and turn and explain unknown plans and cooldown" {
    const Probe = struct {
        count: usize = 0,
        last: ?V.Envelope = null,
        fn enqueue(raw: *anyopaque, envelope: V.Envelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            self.last = envelope;
        }
    };
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 358);
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    var probe: Probe = .{};
    const root = try V.mount(cx, scope, .{ .ticket = .{ .owner = .{ .group = 7 }, .turn = 83 }, .reason = "部分工具执行结果待核实\nToolOutcomeUnknown", .has_tool_calls = true, .retries = 0, .max_retries = 3, .retry_enabled = false, .regenerate_enabled = false, .regenerate_disabled_reason = "新计划不可用：请先核实结果未知的操作。", .cooldown_seconds = 2 }, .{ .context = &probe, .enqueue = Probe.enqueue });
    try cx.root.?.appendChild(cx.allocator, root);
    cx.layout();
    const details = find(root, "ai.recovery.details").?;
    try std.testing.expectEqual(ui.types.Display.flex, details.style.display);
    const summary = find(root, "ai.recovery.reason").?;
    try std.testing.expectEqualStrings("部分工具执行结果待核实", summary.getText().?.content);
    try std.testing.expectEqualStrings("服务冷却中，2 秒后可重试。", find(root, "ai.recovery.cooldown").?.getText().?.content);
    try std.testing.expectEqualStrings("新计划不可用：请先核实结果未知的操作。", find(root, "ai.recovery.regenerate.disabled_reason").?.getText().?.content);
    try std.testing.expectEqualStrings("ToolOutcomeUnknown", details.children.items[0].children.items[0].getText().?.content);
    const toggle = find(root, "ai.recovery.details.toggle").?;
    try std.testing.expect(toggle.behavior.interaction.a11y.?.expanded.?);
    toggle.behavior.events.on_click.?.invoke();
    cx.layout();
    try std.testing.expectEqual(ui.types.Display.none, details.style.display);
    toggle.behavior.events.on_click.?.invoke();
    cx.layout();
    try std.testing.expectEqual(ui.types.Display.flex, details.style.display);
    const retry = find(root, "ai.recovery.answer").?;
    const retry_label = retry.children.items[retry.children.items.len - 1];
    const retry_rect = retry.globalRect();
    const label_rect = retry_label.globalRect();
    try std.testing.expect(label_rect.x >= retry_rect.x);
    try std.testing.expect(label_rect.x + label_rect.w <= retry_rect.x + retry_rect.w);
    const edit = find(root, "ai.recovery.edit").?;
    const rect = edit.globalRect();
    cx.handleClick(rect.x + rect.w / 2, rect.y + rect.h / 2);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expectEqual(@as(u64, 83), probe.last.?.ticket.turn);
    try std.testing.expectEqual(@as(u64, 7), probe.last.?.ticket.owner.group);
    try std.testing.expectEqual(V.Action.edit, probe.last.?.action);
    for ([_][]const u8{ "ai.recovery.answer", "ai.recovery.regenerate" }) |id| {
        const r = find(root, id).?.globalRect();
        cx.handleClick(r.x + r.w / 2, r.y + r.h / 2);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.count);
}

test "recovery HTTP diagnostics omit the summary and hide empty disclosure" {
    const Ignore = struct {
        fn enqueue(_: *anyopaque, _: V.Envelope) void {}
    };
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    for ([_][]const u8{ "HTTP 429 · 请求被限流，请稍后重试\nRate limit exceeded", "HTTP 400 · 服务端拒绝请求参数" }, 0..) |reason, index| {
        const root = try V.mount(cx, scope, .{ .ticket = .{ .owner = .{ .session = 1 }, .turn = 1 }, .reason = reason, .detail = reason, .retries = 0, .max_retries = 3, .retry_enabled = true, .regenerate_enabled = true, .cooldown_seconds = 0 }, .{ .context = cx, .enqueue = Ignore.enqueue });
        try cx.root.?.appendChild(cx.allocator, root);
        try std.testing.expectEqualStrings(if (index == 0) "请求被限流，请稍后重试" else "服务端拒绝请求参数", find(root, "ai.recovery.reason").?.getText().?.content);
        if (index == 0) {
            const details = find(root, "ai.recovery.details").?;
            try std.testing.expectEqualStrings("Rate limit exceeded", details.children.items[0].children.items[0].getText().?.content);
            try std.testing.expectEqualStrings("HTTP 429", find(root, "ai.recovery.http").?.getText().?.content);
            try std.testing.expectEqualStrings("Rate limit exceeded", find(root, "ai.recovery.provider.message").?.getText().?.content);
        } else try std.testing.expect(find(root, "ai.recovery.details.toggle") == null);
    }
}

test "enabled answer recovery click enqueues its captured conversation and turn" {
    const Probe = struct {
        last: ?V.Envelope = null,
        fn enqueue(raw: *anyopaque, envelope: V.Envelope) void {
            @as(*@This(), @ptrCast(@alignCast(raw))).last = envelope;
        }
    };
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 358);
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    var probe: Probe = .{};
    const ticket: V.Ticket = .{ .owner = .{ .session = 101 }, .turn = 85, .conversation_id = @import("host/identity.zig").ConversationId.generate() };
    const root = try V.mount(cx, scope, .{ .ticket = ticket, .reason = "部分工具执行结果待核实", .has_tool_calls = true, .retries = 0, .max_retries = 3, .retry_enabled = true, .regenerate_enabled = false, .regenerate_disabled_reason = "新计划不可用：请先核实结果未知的操作。", .cooldown_seconds = 0 }, .{ .context = &probe, .enqueue = Probe.enqueue });
    try cx.root.?.appendChild(cx.allocator, root);
    cx.layout();
    const rect = find(root, "ai.recovery.answer").?.globalRect();
    cx.handleClick(rect.x + rect.w / 2, rect.y + rect.h / 2);
    try std.testing.expectEqual(V.Action.answer, probe.last.?.action);
    try std.testing.expectEqual(ticket.turn, probe.last.?.ticket.turn);
    try std.testing.expect(ticket.owner.eql(probe.last.?.ticket.owner));
    try std.testing.expect(ticket.conversation_id.?.eql(probe.last.?.ticket.conversation_id.?));
    try std.testing.expectEqualStrings("仅根据已有结果生成答复，不执行命令。", find(root, "ai.recovery.answer.hint").?.getText().?.content);
    try std.testing.expectEqualStrings("仅重试答复", find(root, "ai.recovery.answer").?.behavior.interaction.a11y.?.label.?);
    probe.last = null;
    const regenerate = find(root, "ai.recovery.regenerate").?.globalRect();
    cx.handleClick(regenerate.x + regenerate.w / 2, regenerate.y + regenerate.h / 2);
    try std.testing.expect(probe.last == null);
}

test "PATCH recovery details keep an idle thumb and contain boundary input inside the conversation" {
    const a = std.testing.allocator;
    const reason = try std.mem.join(a, "\n", &@as([35][]const u8, @splat("HTTP failure detail retained for inspection")));
    defer a.free(reason);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 400);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const outer = try ui.widgets.ScrollArea(.{ .width = 600, .height = 400 }).mount(scope, cx);
    cx.root = outer.container;
    const Ignore = struct {
        fn enqueue(_: *anyopaque, _: V.Envelope) void {}
    };
    const root = try V.mount(cx, scope, .{ .ticket = .{ .owner = .{ .session = 1 }, .turn = 1 }, .reason = reason, .retries = 0, .max_retries = 3, .retry_enabled = false, .regenerate_enabled = false, .cooldown_seconds = 0 }, .{ .context = cx, .enqueue = Ignore.enqueue });
    try outer.content.appendChild(a, root);
    try outer.content.appendChild(a, try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 800 }, .flex_shrink = 0 }, .{}));
    for (0..3) |_| {
        cx.layout();
        _ = cx.render();
    }
    const details = find(root, "ai.recovery.details").?;
    const rect = details.globalRect();
    try std.testing.expectEqual(@as(f32, 120), rect.h);
    const thumb = details.children.items[1];
    try std.testing.expect(thumb.rectFromWorldOrFallback().w > 0 and thumb.getBackground().a > 0);
    const ctx: *ui.widgets.scroll_area.ScrollEventCtx = @ptrCast(@alignCast(details.behavior.events.event_context.?));
    cx.handleScroll(.{ .x = rect.x + 30, .y = rect.y + rect.h / 2, .dx = 0, .dy = -100000 });
    cx.handleScroll(.{ .x = rect.x + 30, .y = rect.y + rect.h / 2, .dx = 0, .dy = -30 });
    try std.testing.expectEqual(ctx.state.maxScrollY(), ctx.state.scroll_y);
    try std.testing.expectEqual(@as(f32, 0), outer.state.scroll_y);
}
