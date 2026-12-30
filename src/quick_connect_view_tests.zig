const std = @import("std");
const ui = @import("ui");
const V = @import("ui/quick_connect_view.zig");
const search_glass = @import("ui/search_glass.zig");
const identity = @import("host/identity.zig");
const parser = @import("ui/quick_connect.zig");
const T = V.styles.theme;
const owner_a: identity.AssetOwner = .{ .id = @fromBackingInt(81), .revision = 7 };
const owner_b: identity.AssetOwner = .{ .id = @fromBackingInt(92), .revision = 3 };
const assets = [_]V.SavedAsset{
    .{ .owner = owner_a, .name = "DB-Master", .host = "10.200.4.18", .user = "admin", .group = "Production", .hops = 2 },
    .{ .owner = owner_b, .name = "K8s-Node01", .host = "10.200.4.25", .user = "ubuntu", .hops = 1 },
    .{ .owner = .{ .id = @fromBackingInt(105), .revision = 2 }, .name = "Files", .host = "10.200.4.30", .user = "deploy", .protocol = .sftp },
};
const Probe = struct {
    local_count: usize = 0,
    saved_count: usize = 0,
    temporary_count: usize = 0,
    profile_count: usize = 0,
    closed_count: usize = 0,
    fail_saved: bool = false,
    owner: ?identity.AssetOwner = null,
    target_port: u16 = 0,
    target_host: [256]u8 = @splat(0),
    target_host_len: usize = 0,
    target_user: [128]u8 = @splat(0),
    target_user_len: usize = 0,
    profile_query: [256]u8 = @splat(0),
    profile_query_len: usize = 0,
    profile_has_target: bool = false,
    fn local(raw: *anyopaque) !void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.local_count += 1;
    }
    fn saved(raw: *anyopaque, owner: identity.AssetOwner) !void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.saved_count += 1;
        self.owner = owner;
        if (self.fail_saved) return error.StaleAsset;
    }
    fn temporary(raw: *anyopaque, target: parser.ParsedTarget) !void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.temporary_count += 1;
        self.target_port = target.port;
        self.target_host_len = target.host.len;
        @memcpy(self.target_host[0..target.host.len], target.host);
        const user = target.user orelse "";
        self.target_user_len = user.len;
        @memcpy(self.target_user[0..user.len], user);
    }
    fn profile(raw: *anyopaque, target: ?parser.ParsedTarget, query: []const u8) !void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.profile_count += 1;
        self.profile_has_target = target != null;
        self.profile_query_len = query.len;
        @memcpy(self.profile_query[0..query.len], query);
    }
    fn closed(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.closed_count += 1;
    }
};
const H = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    view: *V.View,
    anchor: *ui.Node,
    fn init(probe: *Probe) !H {
        const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
        errdefer cx.deinit();
        cx.setViewport(1440, 900);
        cx.bindFrameClock();
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        cx.svg_textures.setLoader(.{ .load_fn = struct {
            fn load(_: ?*anyopaque, _: []const u8, _: u32, _: u32) !u32 {
                return 9001;
            }
        }.load });
        const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
        const anchor = try ui.widgets.Button(.{ .label = "连接" }).mount(scope, cx);
        try cx.root.?.appendChild(cx.allocator, anchor);
        const view = try V.View.mount(cx, scope, .{ .context = probe, .saved = Probe.saved, .temporary = Probe.temporary, .new_profile = Probe.profile, .closed = Probe.closed });
        try cx.root.?.appendChild(cx.allocator, view.root);
        const result: H = .{ .cx = cx, .scope = scope, .view = view, .anchor = anchor };
        result.frames();
        cx.setFocus(anchor);
        try view.update(1, &assets);
        try view.show();
        result.frames();
        return result;
    }
    fn deinit(self: H) void {
        self.scope.dispose();
        self.cx.deinit();
    }
    fn frames(self: H) void {
        for (0..12) |_| {
            self.cx.frame_count += 1;
            self.cx.frame_time_ms += 16;
            self.cx.bindFrameClock();
            _ = self.cx.render();
        }
    }
    fn key(self: H, code: ui.events.KeyCode) void {
        self.cx.handleKeyDown(code, .{});
        self.frames();
    }
    fn click(self: H, node: *ui.Node) void {
        const r = node.globalRect();
        self.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
        self.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
        self.frames();
    }
    fn query(self: H, value: []const u8) void {
        self.view.setQuery(value);
        self.frames();
    }
};
fn near(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 0.1);
}
fn part(node: *ui.Node, parent: *ui.Node, x: f32, y: f32, width: f32, height: f32) !void {
    const a = node.globalRect();
    const b = parent.globalRect();
    try near(x, a.x - b.x);
    try near(y, a.y - b.y);
    try near(width, a.w);
    try near(height, a.h);
}
fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}
test "quick connect saved row click opens captured connection without a second submit" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const row = h.view.scroll.content.children.items[1];
    h.click(row);
    try std.testing.expectEqual(@as(usize, 1), probe.saved_count);
    try std.testing.expectEqual(owner_b, probe.owner.?);
    try std.testing.expect(!h.view.isOpen());
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 1), probe.saved_count);
}

test "quick connect native saved prototype geometry and keyboard submit use captured owner" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    try near(520, view.chrome.globalRect().w);
    try near(282, view.chrome.globalRect().h);
    try part(view.input.node, view.chrome, 16, 46, 488, 36);
    try part(view.input.input_container, view.chrome, 16, 46, 488, 36);
    try std.testing.expect(view.clear.style.display == .none);
    try part(view.scroll.container, view.chrome, 16, 92, 488, 130);
    try part(view.secondary, view.chrome, 16, 238, 100, 28);
    try part(view.primary, view.chrome, 432, 238, 72, 28);
    const row = view.scroll.content.children.items[0];
    try near(42, row.globalRect().h);
    try std.testing.expectEqual(owner_a, view.selected.?);
    const pieces = row.children.items[row.children.items.len - 1].children.items;
    try part(pieces[0], row, 10, 11, 20, 20);
    try part(pieces[1], row, 38, 4, 362, 34);
    try part(pieces[1].children.items[0], row, 38, 4, 362, 18);
    try part(pieces[1].children.items[1], row, 38, 22, 362, 16);
    try part(pieces[2], row, 408, 9, 46, 24);
    try part(pieces[3], row, 462, 13, 16, 16);
    try std.testing.expect(pieces[1].children.items[1].getText().?.use_monospace_font);
    h.key(.@"return");
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 1), probe.saved_count);
    try std.testing.expectEqual(owner_a, probe.owner.?);
    try std.testing.expect(!view.isOpen());
    try std.testing.expectEqual(@as(usize, 1), probe.closed_count);
}
test "quick connect two matches use the compact panel and keep the profile action" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    try h.view.update(3, assets[0..2]);
    h.query("10.200.4.");
    try near(238, h.view.chrome.globalRect().h);
    try part(h.view.primary, h.view.chrome, 432, 194, 72, 28);
    try std.testing.expectEqualStrings("连接", h.view.primary_label.peek());
    try std.testing.expect(h.view.secondary_icon.style.display == .flex);
    h.click(h.view.secondary);
    try std.testing.expectEqual(@as(usize, 1), probe.profile_count);
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count);
}
test "quick connect empty query highlights first result for immediate Enter and wraps with arrows" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    try std.testing.expectEqual(owner_a, view.selected.?);
    try std.testing.expect(!view.disabled.peek());

    h.key(.down);
    try std.testing.expectEqual(owner_b, view.selected.?);
    h.key(.up);
    try std.testing.expectEqual(owner_a, view.selected.?);
    h.key(.up);
    try std.testing.expectEqual(assets[2].owner, view.selected.?);

    h.query("DB");
    try std.testing.expectEqual(owner_a, view.selected.?);
    h.query("");
    try std.testing.expectEqual(owner_a, view.selected.?);
    try std.testing.expect(!view.disabled.peek());
    h.key(.up);
    try std.testing.expectEqual(assets[2].owner, view.selected.?);

    view.hide();
    try view.show();
    h.frames();
    try std.testing.expectEqual(owner_a, view.selected.?);
    try std.testing.expect(!view.disabled.peek());
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 1), probe.saved_count);
    try std.testing.expectEqual(owner_a, probe.owner.?);
    try std.testing.expect(!view.isOpen());
}
test "quick connect native invalid raw port remains editable and corrected fields submit structured IPv6" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    h.query("ssh root@[2001:db8::1]:70000");
    try std.testing.expectEqual(V.Mode.invalid, view.mode);
    try std.testing.expectEqualStrings("70000", view.port_value.peek());
    try std.testing.expect(view.disabled.peek());
    try std.testing.expect(view.port_error.style.display == .flex);
    try near(296, view.chrome.globalRect().h);
    try part(view.notice, view.chrome, 16, 222, 488, 14);
    try part(view.host_input.node, view.chrome, 16, 114, 332, 32);
    try part(view.port_input.node, view.chrome, 360, 114, 144, 32);
    try part(view.user_input.node, view.chrome, 16, 180, 488, 32);
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 0), probe.temporary_count);
    try std.testing.expect(view.isOpen());
    h.cx.setFocus(view.port_input.input_container);
    h.cx.handleKeyDown(.a, .{ .super = true });
    h.cx.handleTextInput("2222");
    h.frames();
    try std.testing.expectEqual(V.Mode.temporary, view.mode);
    try std.testing.expect(view.port_error.style.display == .none);
    try std.testing.expectEqualStrings("root@[2001:db8::1]:2222", view.query.peek());
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 1), probe.temporary_count);
    try std.testing.expectEqual(@as(u16, 2222), probe.target_port);
    try std.testing.expectEqualStrings("2001:db8::1", probe.target_host[0..probe.target_host_len]);
    try std.testing.expectEqualStrings("root", probe.target_user[0..probe.target_user_len]);
    try std.testing.expectEqual(@as(usize, 0), probe.profile_count);
}
test "quick connect native no match preserves query explicit profile and clear search" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    h.query("no-such-host");
    // Revised centered connection guide, inline clear and one action.
    try near(238, view.chrome.globalRect().h);
    try part(view.input.input_container, view.chrome, 16, 46, 488, 36);
    try part(view.clear, view.chrome, 472, 52, 24, 24);
    try std.testing.expect(view.secondary.style.display == .none);
    try part(view.primary, view.chrome, 400, 194, 104, 28);
    const primary_rect = view.primary.globalRect();
    h.cx.handleMouseMove(primary_rect.x + primary_rect.w / 2, primary_rect.y + primary_rect.h / 2);
    for (0..4) |_| h.frames();
    if (find(h.cx.root.?, "quick.submit.tooltip")) |tip| try std.testing.expect(tip.getOpacity() < 0.01);
    h.query("ssh root@192.0.2.1:22");
    const input_rect = view.input.input_container.globalRect();
    h.cx.handleMouseMove(input_rect.x + 20, input_rect.y + 20);
    const temporary_rect = view.primary.globalRect();
    h.cx.handleMouseMove(temporary_rect.x + temporary_rect.w / 2, temporary_rect.y + temporary_rect.h / 2);
    for (0..4) |_| h.frames();
    const temporary_tip = find(h.cx.root.?, "quick.submit.tooltip").?;
    try std.testing.expect(temporary_tip.getOpacity() > 0.9);
    try std.testing.expect(std.mem.indexOf(u8, view.primary_hint.peek(), "SSH Agent") != null);
    h.query("no-such-host");
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 0), probe.profile_count);
    try std.testing.expectEqualStrings("no-such-host", view.query.peek());
    h.click(find(view.chrome, "quick.clear").?);
    try std.testing.expectEqualStrings("", view.query.peek());
    try std.testing.expectEqual(@as(usize, 3), view.matches.items.len);
    try std.testing.expect(view.clear.style.display == .none);
    try part(view.input.input_container, view.chrome, 16, 46, 488, 36);
    try std.testing.expectEqual(view.input.input_container, h.cx.focused_node.?);
    h.query("another-missing-host");
    h.click(view.primary);
    try std.testing.expectEqual(@as(usize, 1), probe.profile_count);
    try std.testing.expect(!probe.profile_has_target);
    try std.testing.expectEqualStrings("another-missing-host", probe.profile_query[0..probe.profile_query_len]);
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count);
    try std.testing.expectEqual(@as(usize, 0), probe.temporary_count);
}
test "quick connect native failed callback keeps input owner and retry until receipt" {
    var probe: Probe = .{ .fail_saved = true };
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    h.query("Production");
    h.key(.@"return");
    try std.testing.expect(view.isOpen());
    try std.testing.expectEqual(error.StaleAsset, view.last_problem.?);
    try std.testing.expectEqual(owner_a, view.selected.?);
    try std.testing.expectEqualStrings("Production", view.query.peek());
    try std.testing.expectEqual(@as(usize, 0), probe.closed_count);
    probe.fail_saved = false;
    h.click(view.primary);
    try std.testing.expect(!view.isOpen());
    try std.testing.expectEqual(@as(usize, 2), probe.saved_count);
    try std.testing.expectEqual(@as(usize, 1), probe.closed_count);
}
test "quick connect native composition enter belongs to input escape restores previous focus" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    const events = view.input.input_container.behavior.events;
    _ = events.on_event.?(.{ .ime_preedit = .{ .text = "zhong", .cursor_utf8_offset = 5 } }, events.event_context);
    h.key(.@"return");
    try std.testing.expect(view.input.state.imeIsComposing());
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count);
    _ = events.on_event.?(.{ .ime_commit = .{ .text = "中" } }, events.event_context);
    h.frames();
    try std.testing.expectEqualStrings("中", view.query.peek());
    h.key(.escape);
    try std.testing.expect(!view.isOpen());
    try std.testing.expectEqual(h.anchor, h.cx.focused_node.?);
    try std.testing.expectEqual(@as(usize, 1), probe.closed_count);
}
test "quick connect native snapshots copy labels and reject stale row while registry changes" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    var name = [_]u8{ 'F', 'i', 'r', 's', 't' };
    var source: V.SavedAsset = .{ .owner = owner_a, .name = &name, .host = "host.example", .user = "ops" };
    try view.update(2, &.{source});
    @memset(&name, 'X');
    h.frames();
    h.query("First");
    try std.testing.expectEqual(@as(usize, 1), view.matches.items.len);
    const old_rect = view.scroll.content.children.items[0].globalRect();
    source.owner.revision += 1;
    source.name = "First";
    try view.update(3, &.{source});
    h.cx.handleMouseDown(old_rect.x + 30, old_rect.y + 14, .{});
    h.cx.handleMouseUp(old_rect.x + 30, old_rect.y + 14);
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count);
    h.frames();
    h.key(.@"return");
    try std.testing.expectEqual(source.owner, probe.owner.?);
    try std.testing.expectEqual(@as(usize, 1), probe.saved_count);
}
test "quick connect native theme material changes preserve active draft and selection" {
    const previous = T.currentName();
    const previous_material = T.materialVisible();
    const previous_parameters = T.materialParameters();
    defer {
        T.select(previous);
        _ = T.setMaterialVisible(previous_material);
        _ = T.setMaterialParameters(previous_parameters.transparency, previous_parameters.blur);
    }
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const view = h.view;
    const publication = try h.cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
    h.query("DB");
    const input = view.input;
    try std.testing.expect(input.state.setAccessibilitySelection(0, 1));
    const selection_start = input.state.selection_anchor;
    const cursor = input.state.cursor_pos;
    const chrome_id = view.chrome.id;
    var registry = try @import("config/theme_registry.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    for (registry.records.items) |record| {
        T.selectTokens(record.ui_tokens);
        _ = T.setMaterialVisible(true);
        _ = T.setMaterialParameters(50, 32);
        publication.publish(h.cx, T.widgetTheme(T.currentName()));
        h.frames();
        try std.testing.expectEqual(chrome_id, view.chrome.id);
        try std.testing.expectEqualStrings("DB", view.query.peek());
        try std.testing.expect(h.cx.isFocused(input.input_container));
        try std.testing.expectEqualStrings("DB", input.state.getText());
        try std.testing.expectEqual(selection_start, input.state.selection_anchor);
        try std.testing.expectEqual(cursor, input.state.cursor_pos);
        try std.testing.expectEqual(owner_a, view.selected.?);
        try std.testing.expectEqual(T.current().overlay, view.chrome.getBackground());
        const well = search_glass.style(18, true);
        try std.testing.expectEqual(well.background.?, input.node.getBackground());
        try std.testing.expectEqual(well.border.?.width, input.node.style.border.width);
        try std.testing.expectEqual(well.border.?.color, input.node.style.border.color);
        try std.testing.expectEqual(well.border.?.radius, input.node.style.effectiveRadius());
        try std.testing.expectEqual(well.glass.?, input.node.style.glass_params().?);
        try std.testing.expectEqual(V.styles.selectedFill(), view.scroll.content.children.items[0].getBackground());
        try std.testing.expectEqual(@import("ui/search_glass.zig").readableCoat(T.popupSelection(), 225), view.scroll.content.children.items[0].getBackground());
        try std.testing.expect(view.scroll.content.children.items[0].getBackground().a < 255);
        try std.testing.expectEqual(V.styles.actionFill(), view.primary.getBackground());
        try std.testing.expect(view.chrome.getBackground().a < 255);
    }
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count);
}

test "quick connect initial empty state distinguishes absent saved hosts from failed search" {
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    try h.view.update(2, &.{});
    h.frames();
    try std.testing.expectEqualStrings("输入 SSH 地址，直接连接", h.view.empty_title.getText().?.content);
    try std.testing.expect(h.view.clear.style.display == .none);
    h.query("missing");
    try std.testing.expectEqualStrings("未找到匹配的主机", h.view.empty_title.getText().?.content);
    try std.testing.expect(h.view.clear.style.display == .flex);
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count + probe.temporary_count);
}

test "quick connect native local search keyboard click and empty registry" {
    const session_icon = @import("ui/session_icon.zig");
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    h.view.callbacks.local = Probe.local;
    try h.view.show();
    h.frames();
    try std.testing.expect(h.view.local_matches);
    try std.testing.expect(h.view.local_selected);
    try std.testing.expectEqual(session_icon.resolve(.local).icon_id.?, find(h.view.chrome, "quick.local.icon").?.getIcon().?.icon_id);
    try std.testing.expectEqual(ui.Color.WHITE, find(h.view.chrome, "quick.local.icon").?.getIcon().?.tint);
    h.key(.down);
    try std.testing.expect(!h.view.local_selected);
    try std.testing.expectEqual(owner_a, h.view.selected.?);
    h.key(.up);
    try std.testing.expect(h.view.local_selected);
    h.key(.@"return");
    try std.testing.expectEqual(@as(usize, 1), probe.local_count);
    try std.testing.expectEqual(@as(usize, 0), probe.saved_count);
    try std.testing.expect(!h.view.isOpen());
    for ([_][]const u8{ "本地", "local", "zsh" }) |query| {
        try h.view.show();
        h.frames();
        h.query(query);
        try std.testing.expect(h.view.local_selected);
        try std.testing.expectEqualStrings("打开本地终端", h.view.primary_label.peek());
        h.key(.@"return");
        try std.testing.expect(!h.view.isOpen());
    }
    try h.view.update(2, &.{});
    try h.view.show();
    h.frames();
    try std.testing.expect(h.view.local_matches);
    try std.testing.expect(h.view.empty_area.style.display == .none);
    h.click(h.view.scroll.content.children.items[0]);
    h.frames();
    try std.testing.expectEqual(@as(usize, 5), probe.local_count);
    try std.testing.expect(!h.view.isOpen());
}

test "quick connect refreshes host icons when cached OS changes within same revision" {
    const session_icon = @import("ui/session_icon.zig");
    var probe: Probe = .{};
    const h = try H.init(&probe);
    defer h.deinit();
    const initial = [_]V.SavedAsset{
        .{ .owner = owner_a, .name = "Kylin-Node", .host = "10.17.50.193", .user = "root", .os = .unknown, .icon = session_icon.forHost(.{}, "ssh", .unknown) },
        .{ .owner = owner_b, .name = "Web-Admin", .host = "web.local", .user = "", .icon = ui.icons.globe },
    };
    try h.view.update(10, &initial);
    h.frames();
    try std.testing.expectEqual(@as(usize, 2), h.view.row_icons.items.len);
    try std.testing.expectEqual(session_icon.forHost(.{}, "ssh", .unknown).icon_id.?, h.view.row_icons.items[0].getIcon().?.icon_id);
    try std.testing.expectEqual(ui.Color.WHITE, h.view.row_icons.items[0].getIcon().?.tint);
    try std.testing.expectEqual(session_icon.browserInk(), h.view.row_icons.items[1].getIcon().?.tint);

    // OS discovery updates cached OS without bumping registry revision.
    const discovered = [_]V.SavedAsset{
        .{ .owner = owner_a, .name = "Kylin-Node", .host = "10.17.50.193", .user = "root", .os = .kylin, .icon = session_icon.forHost(.{}, "ssh", .kylin) },
        .{ .owner = owner_b, .name = "Web-Admin", .host = "web.local", .user = "", .icon = ui.icons.globe },
    };
    try h.view.update(10, &discovered);
    h.frames();
    try std.testing.expectEqual(session_icon.forHost(.{}, "ssh", .kylin).icon_id.?, h.view.row_icons.items[0].getIcon().?.icon_id);
    try std.testing.expectEqual(ui.Color.WHITE, h.view.row_icons.items[0].getIcon().?.tint);
}
