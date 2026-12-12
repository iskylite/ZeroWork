const std = @import("std");
const ui = @import("ui");
const Group = @import("ui/group_status_view.zig");
const S = @import("ui/group_status_styles.zig");
const a = std.testing.allocator;

const Fixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    trigger: *ui.Node,
    view: *Group.View,
    selected: ?u64 = null,

    fn init(self: *Fixture) !void {
        self.* = .{ .cx = try ui.Cx.init(a, std.testing.io), .scope = undefined, .trigger = undefined, .view = undefined };
        self.cx.setViewport(1280, 900);
        self.cx.root = try ui.box(self.cx, .{ .width = .fill(), .height = .fill() }, .{});
        self.scope = try ui.Scope.init(a, null, self.cx.owner);
        const bar = try ui.box(self.cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 320 }, .top = .{ .px = 40 } }, .width = .{ .px = 200 }, .height = .{ .px = 28 } }, .{});
        self.trigger = try ui.box(self.cx, .{ .width = .fill(), .height = .fill() }, .{});
        self.trigger.meta.ownership.meta.test_id = "fixture.group.trigger";
        try bar.appendChild(a, self.trigger);
        try self.cx.root.?.appendChild(a, bar);
        self.view = try Group.View.mount(self.cx, self.scope, .{ .context = self, .select = select });
        try self.cx.root.?.appendChild(a, self.view.root);
        self.cx.layout();
    }

    fn deinit(self: *Fixture) void {
        self.scope.dispose();
        self.cx.deinit();
    }

    fn settle(self: *Fixture) void {
        self.cx.layout();
        _ = self.cx.render();
    }

    fn settlePopup(self: *Fixture) !void {
        try self.cx.setTestFrameStep(16);
        for (0..20) |_| {
            self.cx.advanceFrameClock();
            self.settle();
        }
    }

    fn click(self: *Fixture, node: *ui.Node) void {
        const rect = node.globalRect();
        self.cx.handleMouseDown(rect.x + rect.w / 2, rect.y + rect.h / 2, .{});
        self.cx.handleMouseUp(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.settle();
    }

    fn select(raw: *anyopaque, pane_id: u64) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.selected = pane_id;
    }
};

fn member(pane: u64, name: []const u8, address: []const u8, state: Group.State, latency: ?u64, current: bool) Group.Member {
    return .{ .pane_id = pane, .name = Group.textOf(name), .address = Group.textOf(address), .state = state, .latency_ms = latency, .current = current };
}

fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |name| if (std.mem.eql(u8, name, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |found| return found;
    return null;
}

fn fourMembers() Group.Snapshot {
    var snapshot: Group.Snapshot = .{ .group_id = 3, .name = Group.textOf("HPCLAB-Admin") };
    snapshot.members[0] = member(11, "HPCLAB-Admin01-MN", "root@10.17.50.193:22", .online, 26, true);
    snapshot.members[1] = member(12, "R97N0", "root@10.17.50.186:22", .offline, null, false);
    snapshot.members[2] = member(13, "ScaleX40-A01-BMC", "https://10.17.50.201", .connecting, null, false);
    snapshot.members[2].terminal = false;
    snapshot.members[3] = member(14, "HPCLAB-Admin01", "root@10.17.50.194:22", .online, 31, false);
    snapshot.count = 4;
    snapshot.online = 2;
    snapshot.connecting = 1;
    snapshot.offline = 1;
    return snapshot;
}

test "group status bubble lists every member with aggregate counts" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.view.show(fourMembers(), fixture.trigger, 40);
    fixture.settle();

    try std.testing.expect(fixture.view.isVisible());
    try std.testing.expect(find(fixture.view.chrome, "status.group") != null);
    try std.testing.expectEqualStrings("HPCLAB-Admin", find(fixture.view.chrome, "status.group.title").?.getText().?.content);
    try std.testing.expectEqualStrings("4 个会话", find(fixture.view.chrome, "status.group.total").?.getText().?.content);
    try std.testing.expectEqualStrings("2 在线", find(fixture.view.chrome, "status.group.online").?.getText().?.content);
    try std.testing.expectEqualStrings("1 连接中", find(fixture.view.chrome, "status.group.connecting").?.getText().?.content);
    try std.testing.expectEqualStrings("1 已断开", find(fixture.view.chrome, "status.group.offline").?.getText().?.content);
    try std.testing.expectEqual(.flex, find(fixture.view.chrome, "status.group.online").?.style.display);
    try std.testing.expectApproxEqAbs(S.height(4, false, true), fixture.view.chrome.style.height.px, 0.01);

    // The focused member leads, then failures, then pending, then the rest.
    const first = find(fixture.view.chrome, "status.group.row.0").?;
    const second = find(fixture.view.chrome, "status.group.row.1").?;
    const third = find(fixture.view.chrome, "status.group.row.2").?;
    const fourth = find(fixture.view.chrome, "status.group.row.3").?;
    try std.testing.expectEqual(.flex, first.style.display);
    try std.testing.expectEqual(.flex, fourth.style.display);
    try std.testing.expectEqual(.none, find(fixture.view.chrome, "status.group.row.4").?.style.display);
    try std.testing.expectEqualStrings("HPCLAB-Admin01-MN", first.children.items[1].children.items[0].children.items[0].getText().?.content);
    try std.testing.expectEqualStrings("R97N0", second.children.items[1].children.items[0].children.items[0].getText().?.content);
    try std.testing.expectEqualStrings("ScaleX40-A01-BMC", third.children.items[1].children.items[0].children.items[0].getText().?.content);
    try std.testing.expectEqualStrings("HPCLAB-Admin01", fourth.children.items[1].children.items[0].children.items[0].getText().?.content);
    try std.testing.expectEqual(S.currentRow(), first.getBackground());
    try std.testing.expectEqual(ui.Color.TRANSPARENT, second.getBackground());
    try std.testing.expectEqual(ui.icons.monitor.icon_id.?, third.children.items[0].getIcon().?.icon_id);
    try std.testing.expectEqualStrings("在线", first.children.items[2].children.items[0].getText().?.content);
    try std.testing.expectEqualStrings("26 ms", first.children.items[2].children.items[1].getText().?.content);
    try std.testing.expectEqualStrings("已断开", second.children.items[2].children.items[0].getText().?.content);
    try std.testing.expectEqualStrings("—", second.children.items[2].children.items[1].getText().?.content);
    try std.testing.expectEqual(.none, find(fixture.view.chrome, "status.group.more").?.parent.?.parent.?.style.display);
}

test "group status bubble caps rows and reports the remainder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var snapshot = fourMembers();
    snapshot.members[4] = member(15, "ScaleX40-V3-JUMP", "root@10.17.50.180:22", .online, 48, false);
    snapshot.members[5] = member(16, "Seafile", "root@10.17.50.190:22", .online, 22, false);
    snapshot.members[6] = member(17, "Gitea", "root@10.17.50.191:22", .online, 19, false);
    snapshot.count = 7;
    snapshot.online = 5;
    try fixture.view.show(snapshot, fixture.trigger, 40);
    fixture.settle();
    try std.testing.expectEqual(.flex, find(fixture.view.chrome, "status.group.row.4").?.style.display);
    try std.testing.expect(find(fixture.view.chrome, "status.group.row.5") == null);
    try std.testing.expectEqualStrings("还有 2 个会话", find(fixture.view.chrome, "status.group.more").?.getText().?.content);
    try std.testing.expectApproxEqAbs(S.height(5, true, true), fixture.view.chrome.style.height.px, 0.01);
}

test "group status bubble hides zero counts and reports an empty roster" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var snapshot: Group.Snapshot = .{ .group_id = 5, .name = Group.textOf("空组") };
    snapshot.members[0] = member(21, "R97N0", "root@10.17.50.186:22", .offline, null, false);
    snapshot.count = 1;
    snapshot.offline = 1;
    try fixture.view.show(snapshot, fixture.trigger, 40);
    fixture.settle();
    try std.testing.expectEqual(.none, find(fixture.view.chrome, "status.group.online").?.style.display);
    try std.testing.expectEqual(.flex, find(fixture.view.chrome, "status.group.offline").?.style.display);
    try std.testing.expectEqual(.none, find(fixture.view.chrome, "status.group.more").?.parent.?.parent.?.style.display);

    fixture.view.hide();
    var empty: Group.Snapshot = .{ .group_id = 6, .name = Group.textOf("空组") };
    empty.count = 0;
    try fixture.view.show(empty, fixture.trigger, 40);
    fixture.settle();
    try std.testing.expectEqual(.flex, find(fixture.view.chrome, "status.group.empty").?.style.display);
    try std.testing.expectEqualStrings("组内暂无会话", find(fixture.view.chrome, "status.group.empty").?.children.items[0].getText().?.content);
    try std.testing.expectEqual(.none, find(fixture.view.chrome, "status.group.row.0").?.style.display);
}

test "group status row switches to its member and closes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.view.show(fourMembers(), fixture.trigger, 40);
    fixture.settle();
    const row = find(fixture.view.chrome, "status.group.row.1").?;
    try std.testing.expect(row.behavior.events.on_click != null);
    row.behavior.events.on_click.?.invoke();
    fixture.settle();
    try std.testing.expectEqual(@as(?u64, 12), fixture.selected);
    try std.testing.expect(!fixture.view.isVisible());
}

test "group status bubble follows the group and rejects another one" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.view.show(fourMembers(), fixture.trigger, 40);
    fixture.settle();
    var next = fourMembers();
    next.members[1].state = .online;
    next.members[1].latency_ms = 41;
    next.online = 3;
    next.offline = 0;
    try fixture.view.update(next);
    try fixture.view.flush();
    fixture.settle();
    try std.testing.expectEqualStrings("3 在线", find(fixture.view.chrome, "status.group.online").?.getText().?.content);
    try std.testing.expectEqual(.none, find(fixture.view.chrome, "status.group.offline").?.style.display);
    try std.testing.expectEqualStrings("41 ms", find(fixture.view.chrome, "status.group.row.2").?.children.items[2].children.items[1].getText().?.content);
    var foreign = fourMembers();
    foreign.group_id = 99;
    try std.testing.expectError(error.GroupChanged, fixture.view.update(foreign));
}
const Workspace = @import("ui/workspace.zig").Workspace;
const app_theme = @import("ui/app_theme.zig");

test "group tab badge aggregates the worst member health" {
    const c = app_theme.current();
    try std.testing.expectEqual(c.ok, Workspace.aggregateHealthColor(2, false, false));
    try std.testing.expectEqual(c.warn, Workspace.aggregateHealthColor(2, true, false));
    try std.testing.expectEqual(c.danger, Workspace.aggregateHealthColor(2, true, true));
    try std.testing.expectEqual(c.danger, Workspace.aggregateHealthColor(1, false, true));
    try std.testing.expectEqual(c.fg_3, Workspace.aggregateHealthColor(0, false, false));
}

test "group status single-line summary, path bounds and narrow viewport" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var snapshot = fourMembers();
    snapshot.count = 3;
    snapshot.online = 3;
    snapshot.connecting = 0;
    snapshot.offline = 0;
    for (snapshot.members[0..3]) |*item| item.state = .online;
    snapshot.members[0].name = Group.textOf("ScaleX40-This-is-an-extremely-long-session-name-with-a-suffix");
    snapshot.members[0].pane_id = 82;
    snapshot.members[0].path = Group.textOf("/root");
    snapshot.members[1].path = Group.textOf("/long-directory/long-directory/long-directory/long-directory/long-directory/long-directory/long-directory/long-directory/long-directory/long-directory/long-directory");
    try fixture.view.show(snapshot, fixture.trigger, 40);
    fixture.settle();
    const view = fixture.view;
    try std.testing.expectApproxEqAbs(@as(f32, 197), view.chrome.style.height.px, 0.01);
    try std.testing.expectEqualStrings("/root", view.rows[0].path.getText().?.content);
    try std.testing.expectEqual(.none, view.rows[2].path.style.display);
    try std.testing.expectEqual(.row, view.header.style.direction);
    try std.testing.expectApproxEqAbs(@as(f32, 311), view.chrome.style.width.px, 0.01);
    try std.testing.expectEqualDeep(S.theme.popoverGlass(), view.chrome.style.glass_params().?);
    for ([_]f32{ 1280, 262 }) |width| {
        fixture.cx.setViewport(width, 420);
        try view.flush();
        fixture.settle();
        fixture.settle();
        const row = view.rows[1];
        const path = row.path.globalRect();
        const long = view.rows[0];
        try std.testing.expectEqualStrings("#82", long.number.getText().?.content);
        const number = long.number.globalRect();
        try std.testing.expect(number.w >= fixture.cx.text.measureTextWidth("#82", 13, 500, false));
        try std.testing.expect(long.name.globalRect().x + long.name.globalRect().w <= number.x);
        try std.testing.expect(number.x + number.w <= long.state.globalRect().x);
        try std.testing.expect(long.name.globalRect().x + long.name.globalRect().w <= long.state.globalRect().x);
        try std.testing.expect(path.w > 0);
        try std.testing.expect(path.x + path.w <= row.state.globalRect().x + 0.1);
        try std.testing.expect(row.state.globalRect().x + row.state.globalRect().w <= view.chrome.globalRect().x + view.chrome.globalRect().w);
    }
    try std.testing.expectEqual(.column, view.header.style.direction);
}

test "group status accepts startup theme before popover dimensions resolve" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const view = fixture.view;
    view.chrome.setStyleInline(a, .{ .height = .fill(), .width = .fill() });
    try std.testing.expect(view.chrome.style.height == .grow);
    try view.retheme();
    try std.testing.expect(!view.isVisible());
    try view.show(fourMembers(), fixture.trigger, 40);
    fixture.settle();
    try view.retheme();
    fixture.settle();
    try std.testing.expectApproxEqAbs(S.height(4, false, true), view.chrome.style.height.px, 0.01);
    try std.testing.expectApproxEqAbs(S.width, view.chrome.style.width.px, 0.01);
}

test "group status anchors to the tab, refreshes in place and handles pointer selection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = f.trigger.parent.?;
    tab.meta.ownership.meta.test_id = "tabs.tab.7";
    tab.setStyleInline(a, .{ .inset = .{ .left = .{ .px = 410 }, .top = .{ .px = 9 } }, .width = .{ .px = 282 }, .height = .{ .px = 30 } });
    f.trigger.setStyleInline(a, .{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .margin = .{ .left = 12 } });
    f.settle();
    const snapshot = fourMembers();
    try f.view.show(snapshot, f.trigger, 0);
    try f.settlePopup();
    const bounds = f.view.chrome.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 404), bounds.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 47), bounds.y, 0.1);
    try f.view.update(snapshot);
    try std.testing.expect(!f.view.dirty);
    const row = f.view.rows[1];
    f.cx.handleMouseMove(row.box.globalRect().x + 20, row.box.globalRect().y + 10);
    f.settle();
    try std.testing.expectEqual(S.rowHover(), row.box.getBackground());
    try std.testing.expectEqual(S.currentRow(), f.view.rows[0].box.getBackground());
    try f.view.retheme();
    try f.settlePopup();
    try std.testing.expectEqual(bounds, f.view.chrome.globalRect());
    f.click(row.number);
    try std.testing.expectEqual(@as(?u64, 12), f.selected);
    try std.testing.expect(!f.view.isVisible());
}

test "group status respects short viewport and closes on Escape and outside click" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.cx.setViewport(524, 329);
    f.settle();
    try f.view.show(fourMembers(), f.trigger, 40);
    try f.settlePopup();
    const panel = f.view.chrome.globalRect();
    try std.testing.expectEqual(@as(usize, 3), f.view.row_count);
    try std.testing.expect(panel.y + panel.h <= 329 - S.margin);
    try std.testing.expect(panel.x + panel.w <= 524 - S.margin);
    f.cx.handleKeyDown(.escape, .{});
    try f.settlePopup();
    try std.testing.expect(!f.view.isVisible());
    try f.view.show(fourMembers(), f.trigger, 40);
    try f.settlePopup();
    f.cx.handleMouseDown(20, 20, .{});
    f.cx.handleMouseUp(20, 20);
    try f.settlePopup();
    try std.testing.expect(!f.view.isVisible());
}

test "group status affords the full measured host, session number and working directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = fourMembers();
    snapshot.members[0].name = Group.textOf("ScaleX40-VM01");
    snapshot.members[0].pane_id = 3;
    snapshot.members[0].path = Group.textOf("/root");
    try f.view.show(snapshot, f.trigger, 40);
    try f.settlePopup();
    const row = f.view.rows[0];
    const expected = @ceil(f.cx.text.measureTextWidth("ScaleX40-VM01", 13, 500, false)) + 4;
    try std.testing.expect(row.name.globalRect().w >= expected);
    try std.testing.expectEqualStrings("#3", row.number.getText().?.content);
    try std.testing.expect(row.path.globalRect().w >= f.cx.text.measureTextWidth("/root", 13, 400, false));
    snapshot.members[0].path = Group.textOf("/this/path/should/be/ellipsized/before/the/hostname");
    try f.view.update(snapshot);
    try f.view.flush();
    try f.settlePopup();
    try std.testing.expect(row.name.globalRect().w >= expected);
    try std.testing.expect(row.path.globalRect().x + row.path.globalRect().w <= row.state.globalRect().x);
}
