const std = @import("std");
const menus = @import("context_menus.zig");
const state = @import("context_menu_state.zig");
const anchor = @import("overlay_anchor.zig");

pub const ItemView = struct { action: menus.Action, label: []const u8, shortcut: ?[]const u8, enabled: bool, separator_before: bool, danger: bool, selected: bool };
pub const Snapshot = struct { visible: bool, kind: ?menus.Kind, rect: anchor.Rect, items: []const ItemView };

pub fn snapshot(allocator: std.mem.Allocator, menu_state: state.State, pane: anchor.Rect, window: anchor.Size) !Snapshot {
    const kind = menu_state.open orelse return .{ .visible = false, .kind = null, .rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 }, .items = &.{} };
    const context = menu_state.context;
    const source = menus.items(kind, context);
    var count: usize = 0;
    for (source) |item| {
        if (menus.isVisible(item.action, context)) count += 1;
    }
    const views = try allocator.alloc(ItemView, count);
    var visible: usize = 0;
    var separator = false;
    for (source, 0..) |item, index| {
        separator = separator or item.separator_before;
        if (!menus.isVisible(item.action, context)) continue;
        views[visible] = .{ .action = item.action, .label = item.label, .shortcut = item.shortcut, .enabled = menus.isEnabled(item.action, context), .separator_before = separator and visible > 0, .danger = item.danger, .selected = index == menu_state.selected_index };
        visible += 1;
        separator = false;
    }
    return .{ .visible = true, .kind = kind, .rect = anchor.place(.pane_center, pane, menus.panelSize(kind, context), window, 8), .items = views };
}

test "menu snapshot projects selection, disabled actions and clamped rect" {
    var menu_state: state.State = .{};
    menu_state.show(.terminal, .{});
    const views = try snapshot(std.testing.allocator, menu_state, .{ .x = 0, .y = 0, .width = 400, .height = 300 }, .{ .width = 420, .height = 320 });
    defer std.testing.allocator.free(views.items);
    try std.testing.expect(views.visible);
    try std.testing.expectEqual(menus.Action.copy, views.items[0].action);
    try std.testing.expect(!views.items[0].enabled);
    try std.testing.expect(views.items[1].selected);
    try std.testing.expect(views.rect.x >= 8 and views.rect.y >= 8);
}

test "hidden menu action carries its divider to the next visible row" {
    var menu_state: state.State = .{};
    menu_state.show(.terminal, .{ .local_session = true, .single_session = false });
    const views = try snapshot(std.testing.allocator, menu_state, .{ .x = 0, .y = 0, .width = 500, .height = 500 }, .{ .width = 500, .height = 500 });
    defer std.testing.allocator.free(views.items);
    try std.testing.expectEqual(@as(usize, 9), views.items.len);
    try std.testing.expectEqual(menus.Action.toggle_timestamp, views.items[7].action);
    try std.testing.expect(views.items[7].separator_before);
    try std.testing.expectEqual(@as(f32, 280), views.rect.width);
    try std.testing.expectEqual(@as(f32, 306), views.rect.height);
}
