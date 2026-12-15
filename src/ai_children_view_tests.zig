const std = @import("std");
const ui = @import("ui");
const View = @import("ui/ai_children_view.zig").View;
const projection = @import("ai/child_projection.zig");
const identity = @import("host/identity.zig");
const theme = @import("ui/app_theme.zig");
const a = std.testing.allocator;
const Selection = struct {
    agent: ?identity.AgentId = null,
    revision: u64 = 0,
    fn select(raw: *anyopaque, agent: identity.AgentId, revision: u64) void {
        const self: *Selection = @ptrCast(@alignCast(raw));
        self.* = .{ .agent = agent, .revision = revision };
    }
};
fn find(node: *ui.Node, key: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, key)) return node;
    for (node.children.items) |child| if (find(child, key)) |found| return found;
    return null;
}
test "v0.4 child list retains exact identity under updates, hides removed rows and follows theme" {
    defer theme.select(.sauber);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    defer cx.clearFocus();
    const button = try ui.widgets.Button(.{ .label = "子智能体" }).mount(scope, cx);
    try cx.root.?.appendChild(a, button);
    var selection: Selection = .{};
    const view = try View.mount(cx, scope, button, .{ .context = &selection, .select = Selection.select });
    try cx.root.?.appendChild(a, view.root);
    view.open.set(true);
    try view.update(&.{});
    for (0..4) |_| cx.layout();
    try std.testing.expectEqual(@as(f32, 180), view.chrome.globalRect().w);
    try std.testing.expectEqualStrings("暂无子智能体", view.content.children.items[0].getText().?.content);
    const first: projection.Entry = .{ .agent = .generate(), .conversation = .generate(), .revision = 1, .name = "很长的日志核验名称 / 包含多字节 UTF-8 的独立任务", .summary = "核验明确授权范围", .status = "等待用户", .group = .attention, .running = false, .reusable = false };
    const second: projection.Entry = .{ .agent = .generate(), .conversation = .generate(), .revision = 1, .name = "运行任务", .status = "运行中", .group = .active, .running = true, .reusable = true };
    view.open.set(false);
    try view.update(&.{ first, second });
    try std.testing.expect(view.badge.style.display == .none);
    var approval = first;
    approval.awaiting_approval = true;
    approval.group = .approval;
    try view.updateWithCount(&.{ approval, second }, 1);
    try std.testing.expectEqualStrings("1", view.badge.getText().?.content);
    try std.testing.expect(view.badge.style.display == .flex);
    try view.updateWithCount(&.{second}, 1);
    try std.testing.expect(view.badge.style.display == .none);
    view.open.set(true);
    try view.update(&.{ first, second });
    var key: [64]u8 = undefined;
    const row = find(view.content, try std.fmt.bufPrint(&key, "ai.child.{s}", .{std.fmt.bytesToHex(first.agent.bytes, .lower)})).?;
    for (0..8) |_| cx.layout();
    var second_key: [64]u8 = undefined;
    const second_row = find(view.content, try std.fmt.bufPrint(&second_key, "ai.child.{s}", .{std.fmt.bytesToHex(second.agent.bytes, .lower)})).?;
    const logo = find(row, "ai.child.logo").?.globalRect();
    const name = find(row, "ai.child.row.name").?.globalRect();
    const status = find(row, "ai.child.row.status").?.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 32), logo.w, 0.1);
    try std.testing.expectApproxEqAbs(name.x, find(second_row, "ai.child.row.name").?.globalRect().x, 0.1);
    try std.testing.expect(find(cx.root.?, "ai.children.title").?.globalRect().x < name.x);
    try std.testing.expectApproxEqAbs(status.x, find(second_row, "ai.child.row.status").?.globalRect().x, 0.1);
    try std.testing.expectApproxEqAbs(logo.y + logo.h / 2, status.y + status.h / 2, 0.1);
    try std.testing.expect(name.x + name.w <= status.x);
    try std.testing.expect(find(row, "ai.child.status.icon").?.getText() == null);
    const spinner = find(second_row, "ai.child.status.spinner").?;
    const second_icon = find(second_row, "ai.child.status.icon").?;
    try std.testing.expect(spinner.style.display == .flex and spinner.hasBeforeRenderHooks());
    try std.testing.expect(second_icon.style.display == .none);
    var finished = second;
    finished.running = false;
    finished.group = .recent;
    finished.status = "已完成";
    try view.update(&.{ first, finished });
    try std.testing.expect(spinner.style.display == .none);
    try std.testing.expect(second_icon.style.display == .flex);
    try std.testing.expectEqual(ui.icons.get("circle-check").?.icon_id.?, second_icon.getIcon().?.icon_id);
    const old_logo = find(row, "ai.child.logo").?;
    const old_icon = old_logo.children.items[0].getIcon().?.icon_id;
    var changed = first;
    changed.revision = 2;
    changed.group = .recent;
    changed.status = "已完成";
    changed.name = "改名后保留原标识";
    try view.update(&.{ second, changed });
    try std.testing.expect(row == find(view.content, key[0..41]).?);
    try std.testing.expect(old_logo == find(row, "ai.child.logo").?);
    try std.testing.expectEqual(old_icon, old_logo.children.items[0].getIcon().?.icon_id);
    for (0..8) |_| cx.layout();
    cx.setFocus(row);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(selection.agent != null and selection.agent.?.eql(first.agent));
    try std.testing.expectEqual(@as(u64, 2), selection.revision);
    view.open.set(true);
    try view.update(&.{second});
    try std.testing.expect(row.style.display == .none);
    theme.select(.light);
    try view.update(&.{second});
    try std.testing.expectEqualDeep(theme.current().overlay, view.chrome.getBackground());
    cx.clearFocus();
}

test "v0.4 shared assistant header and floating shadows retain the same geometry" {
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1280, 720);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row }, .{});
    const S = @import("ui/ai_assistant_styles.zig");
    const child_styles = @import("ui/ai_children_styles.zig");
    const Header = @import("ui/ai_assistant_header.zig");
    const parent_panel = try ui.boxStyled(cx, S.panel, .{});
    const child_panel = try ui.boxStyled(cx, S.panel, .{});
    try cx.root.?.appendChild(a, parent_panel);
    try cx.root.?.appendChild(a, child_panel);
    const parent = try Header.mount(cx, parent_panel, "Local Terminal");
    const child = try Header.mount(cx, child_panel, "日志核验");
    for (0..8) |_| cx.layout();
    try std.testing.expectApproxEqAbs(parent.bar.globalRect().y, child.bar.globalRect().y, 0.1);
    try std.testing.expectApproxEqAbs(parent.bar.globalRect().h, child.bar.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(parent.owner.globalRect().y, child.owner.globalRect().y, 0.1);
    try std.testing.expectApproxEqAbs(parent_panel.globalRect().h, child_panel.globalRect().h, 0.1);
    for ([_]ui.BoxStyle{ child_styles.popup(cx.tokens), child_styles.settings(cx.tokens), S.panel(cx.tokens) }) |style| {
        const panel = try ui.box(cx, style, .{});
        try cx.root.?.appendChild(a, panel);
        const shadows = panel.style.shadowSlice();
        try std.testing.expect(shadows.len != 0 and shadows[0].color.a > 0 and shadows[0].blur >= 16);
    }
}

test "v0.7 panel pages: tabs gate on children, switch exclusively, stall banner toggles" {
    defer theme.select(.sauber);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    defer cx.clearFocus();
    const button = try ui.widgets.Button(.{ .label = "子智能体" }).mount(scope, cx);
    try cx.root.?.appendChild(a, button);
    var selection: Selection = .{};
    const view = try View.mount(cx, scope, button, .{ .context = &selection, .select = Selection.select });
    try cx.root.?.appendChild(a, view.root);
    view.open.set(true);
    try view.update(&.{});
    view.setPagesAvailable(.auto, 2, 2);
    try std.testing.expect(find(cx.root.?, "ai.children.tabs").?.style.display == .none);
    view.setPagesAvailable(.swarm, 2, 1);
    const board = find(cx.root.?, "ai.children.tab.board").?;
    const graph = find(cx.root.?, "ai.children.tab.graph").?;
    const rounds = find(cx.root.?, "ai.children.tab.rounds").?;
    try std.testing.expect(board.style.display == .flex and graph.style.display == .none and rounds.style.display == .none);
    view.setPagesAvailable(.swarm, 2, 2);
    try std.testing.expect(graph.style.display == .flex);
    for (0..8) |_| cx.layout();
    cx.setFocus(board);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(view.content.style.display == .none and view.board_list.?.style.display == .flex);
    try view.updateDecisions(&.{.{ .at_ms = 1, .reason = "parallel" }});
    try view.updateBoard(&.{.{ .kind = "post", .origin = 1, .category = "note", .to = "全体", .text = "message" }});
    try std.testing.expect(find(view.board_list.?, "ai.children.decision") != null);
    view.setPagesAvailable(.boost, 2, 2);
    try std.testing.expect(graph.style.display == .none and rounds.style.display == .flex);
    cx.setFocus(rounds);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(view.content.style.display == .none and view.board_list.?.style.display == .none and view.rounds_list.?.style.display == .flex);
    view.setPagesAvailable(.auto, 2, 2);
    try std.testing.expect(view.content.style.display == .flex and view.rounds_list.?.style.display == .none);
    // 停滞警示条：默认隐藏，升级后显示。
    const banner = find(cx.root.?, "ai.children.stall").?;
    try std.testing.expect(banner.style.display == .none);
    view.setStallTask(.generate());
    try std.testing.expect(banner.style.display == .flex);
    try std.testing.expectEqual(@as(f32, 232), view.scroll.container.style.height.fit.max);
    try std.testing.expect(find(cx.root.?, "ai.children.stall.urge") != null);
    try std.testing.expect(find(cx.root.?, "ai.children.stall.stop") != null);
    view.setStallTask(null);
    try std.testing.expect(banner.style.display == .none);
}

test "v0.7 graph ring keeps the deterministic ≤16 member cap" {
    defer theme.select(.sauber);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    defer cx.clearFocus();
    const button = try ui.widgets.Button(.{ .label = "子智能体" }).mount(scope, cx);
    try cx.root.?.appendChild(a, button);
    var selection: Selection = .{};
    const view = try View.mount(cx, scope, button, .{ .context = &selection, .select = Selection.select });
    try cx.root.?.appendChild(a, view.root);
    view.open.set(true);
    var entries: [20]projection.Entry = undefined;
    for (&entries, 0..) |*entry, index| {
        entry.* = .{ .agent = .generate(), .conversation = .generate(), .revision = 1, .seq = @intCast(index + 1), .name = "成员任务", .status = "运行中", .group = .active, .running = true, .reusable = false };
    }
    try view.updateGraph(&entries, &.{});
    // §14.2: 固定环形坐标最多画 16 个成员节点；其余成员留在成员列表页。
    var members: usize = 0;
    for (view.graph_canvas.?.children.items) |child| if (child.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, "ai.children.graph.member")) {
        members += 1;
    };
    try std.testing.expectEqual(@as(usize, 16), members);
    entries[0].name = "重新投影的成员任务";
    try view.updateGraph(&entries, &.{});
    const updated = find(view.graph_canvas.?, "ai.children.graph.member").?;
    try std.testing.expectEqualStrings("#1 重新投影的成员任务，运行中", updated.behavior.interaction.a11y.?.label.?);
    try view.updateGraph(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), view.graph_canvas.?.children.items.len);
}
