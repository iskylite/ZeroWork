const ui = @import("ui");
const theme = @import("app_theme.zig");

pub fn separator(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 1 }, .margin = .{ .top = 4, .bottom = 4, .left = 8, .right = 8 }, .background = theme.current().border, .flex_shrink = 0 };
}

/// Keep Zenit's menu focus, keyboard routing and disabled-item handling.
/// These static entries have one caption and no icon or shortcut slots.
pub fn memberMenu(menu: ui.widgets.menu.MenuResult) !*ui.widgets.MenuState {
    const state: *ui.widgets.MenuState = @ptrCast(@alignCast(menu.wrapper.meta.ownership.debug_slots.state_ptrs[0].?));
    const scope = menu.wrapper.meta.ownership.scope.scope.?;
    try scope.createEffect(.{ .open = menu.open.?, .state = state }, struct {
        fn opened(ctx: anytype) void {
            if (ctx.open.get()) ctx.state.highlightIndex(0);
        }
    }.opened);
    const a = state.cx.allocator;
    const panel = state.menu_node.?;
    panel.meta.ownership.meta.test_id = "groups.member_menu";
    panel.setStyleInline(a, .{ .padding = ui.Padding.symmetric(9, 8), .gap = 0, .border = .{ .radius = 12 } });
    try theme.bindMaterial(state.cx, scope, panel, "overlay");
    for (state.item_nodes[0..state.item_count], state.items, 0..) |entry, item, index| {
        const row = entry orelse continue;
        if (index == 0) if (row.parent) |list| list.setStyleInline(a, .{ .padding = .ZERO, .gap = 0 });
        if (item.kind == .separator) {
            row.setStyleInline(a, .{ .padding = ui.Padding.symmetric(4, 8) });
            for (row.children.items) |line| try theme.bindMaterial(state.cx, scope, line, "border");
            continue;
        }
        row.setStyleInline(a, .{ .height = .{ .px = 28 }, .margin = ui.Padding.symmetric(1, 0), .padding = ui.Padding.symmetric(0, 10), .corner_radius = 6, .flex_shrink = 0 });
        // The built-in recipe reapplies 13pt on every highlight change.
        // Supply just the caption, keeping the original accessible menuitem.
        for (row.children.items) |child| child.setDisplay(.none);
        const label = try ui.text(state.cx, item.label, .{ .font_size = 12, .font_weight = 450, .line_height = 1.5, .color = if (item.disabled) theme.current().fg_3 else if (item.danger) theme.current().danger_ink else theme.current().fg_1, .selectable = false });
        label.setHitTestVisible(false);
        if (item.disabled) theme.bindInk(label, "fg_3") else if (item.danger) theme.bindInk(label, "danger_ink") else theme.bindInk(label, "fg_1");
        try row.appendChild(a, label);
    }
    return state;
}

test "member menu keeps compact rows when keyboard selection skips unavailable broadcast" {
    const std = @import("std");
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.setViewport(860, 480);
    const items = [_]ui.widgets.MenuItem{
        .{ .label = "置顶成员" },
        .{ .label = "开启广播", .disabled = true },
        .{ .kind = .separator },
        .{ .label = "全部改为左右排列" },
    };
    const menu = try ui.widgets.Menu(.{ .trigger = .manual, .items = @as([]const ui.widgets.MenuItem, &items), .width = @as(f32, 220) }).mount(scope, cx);
    const state = try memberMenu(menu);
    try cx.root.?.appendChild(a, menu.wrapper);
    menu.open.?.set(true);
    cx.layout();
    cx.handleKeyDown(.down, .{});
    cx.layout();
    try std.testing.expectEqual(@as(usize, 3), state.highlighted_index);
    for ([_]usize{ 0, 1, 3 }) |i| {
        const row = state.item_nodes[i].?;
        try std.testing.expectEqual(@as(f32, 28), row.globalRect().h);
        try std.testing.expectEqual(@as(f32, 12), row.children.items[row.children.items.len - 1].getText().?.font_size);
    }
    try std.testing.expectEqual(@as(f32, 9), state.item_nodes[2].?.globalRect().h);
    cx.handleKeyDown(.up, .{});
    try std.testing.expectEqual(@as(usize, 0), state.highlighted_index);
}
