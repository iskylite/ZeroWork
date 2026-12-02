const std = @import("std");
const ui = @import("ui");
const shell = @import("ui/shell_styles.zig");
const sidebar = @import("ui/sidebar_styles.zig");
const ai = @import("ui/ai_workspace_shell.zig");
const a = std.testing.allocator;

fn settle(cx: *ui.Cx) void {
    for (0..5) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
}

test "workspace rails retain AI navigation in the same full height sidebar geometry" {
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    const root = try ui.boxStyled(cx, shell.root, .{});
    cx.root = root;
    const row = try ui.boxStyled(cx, shell.body, .{});
    try root.appendChild(a, row);
    const rail_slot = try ui.box(cx, .{ .width = .{ .px = sidebar.expanded_width }, .height = .fill(), .flex_shrink = 0 }, .{});
    rail_slot.setDisplay(.none);
    try row.appendChild(a, rail_slot);
    const content = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .direction = .column }, .{});
    try row.appendChild(a, content);
    const titlebar = try ui.boxStyled(cx, shell.title, .{});
    try content.appendChild(a, titlebar);
    const page = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0 }, .{});
    try content.appendChild(a, page);
    const view = try ai.mount(.{ .cx = cx, .scope = scope, .parent = page });
    settle(cx);
    const rail_id = view.left_rail.id;
    const input_id = view.search_input.node.id;
    view.shared_header.setExpanded(true);
    settle(cx);
    cx.setFocus(view.search_input.node);
    try std.testing.expect(ai.set_workspace_rail_host(view, rail_slot));
    rail_slot.setDisplay(.flex);
    settle(cx);
    const rect = view.left_rail.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 12), rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 12), rect.y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 238), rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 876), rect.h, 0.01);
    try std.testing.expectEqual(rail_slot, view.left_rail.parent.?);
    try std.testing.expectEqual(rail_id, view.left_rail.id);
    try std.testing.expectEqual(input_id, view.search_input.node.id);
    try std.testing.expectEqual(view.search_input.node, cx.focus_manager.getFocused().?);
    const header = view.left_rail.children.items[0].globalRect();
    try std.testing.expectApproxEqAbs(rect.y + sidebar.full().padding.?.top, header.y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 24), header.h, 0.01);
    const collapse = view.collapse_button.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 30), collapse.y + collapse.h / 2, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 228), collapse.x + collapse.w / 2, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 274), view.center.globalRect().x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 60), view.center.globalRect().y, 0.01);

    // The whole-window host's narrow width policy applies to plugin rails too.
    cx.setViewport(860, 630);
    rail_slot.setStyle(a, .width, .{ .px = 220 });
    settle(cx);
    try std.testing.expect(!view.left_collapsed);
    try std.testing.expectApproxEqAbs(@as(f32, 220), view.left_rail.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 256), view.center.globalRect().x, 0.01);
    try std.testing.expect(view.center.globalRect().w >= 360);

    ai.set_left_collapsed(view, true);
    rail_slot.setDisplay(.none);
    settle(cx);
    try std.testing.expectApproxEqAbs(@as(f32, 12), view.center.globalRect().x, 0.01);
    ai.set_left_collapsed(view, false);
    rail_slot.setDisplay(.flex);
    settle(cx);
    try std.testing.expectApproxEqAbs(@as(f32, 256), view.center.globalRect().x, 0.01);
    try std.testing.expectEqual(rail_id, view.left_rail.id);

    // Returning to a group page restores the same child before its own center.
    try std.testing.expect(ai.set_workspace_rail_host(view, null));
    rail_slot.setDisplay(.none);
    settle(cx);
    try std.testing.expectEqual(view.root, view.left_rail.parent.?);
    try std.testing.expectEqual(view.left_rail, view.root.children.items[0]);
    try std.testing.expectEqual(rail_id, view.left_rail.id);
    try std.testing.expectEqual(view.left_rail.children.items[0], view.collapse_button.parent.?);
    try std.testing.expectApproxEqAbs(@as(f32, 8), view.left_rail.style.padding.top, 0.01);
    try std.testing.expect(!ai.set_workspace_rail_host(view, null));

    // On a tab switch the newly selected page can still have the previous
    // content width while its external slot has a hidden zero-sized rect.
    // Do not turn that intermediate frame into a persisted collapse choice.
    content.setStyle(a, .width, .{ .px = 592 });
    try std.testing.expect(ai.set_workspace_rail_host(view, rail_slot));
    settle(cx);
    try std.testing.expectEqual(@as(f32, 0), rail_slot.globalRect().w);
    try std.testing.expect(!view.left_collapsed);
    rail_slot.setDisplay(.flex);
    content.setStyle(a, .width, .fill());
    settle(cx);
    try std.testing.expectApproxEqAbs(@as(f32, 220), view.left_rail.globalRect().w, 0.01);
    _ = ai.set_workspace_rail_host(view, null);
}

test "workspace rails AI header uses inline search and keeps conversation actions connected" {
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(1100, 800);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const Host = struct {
        created: usize = 0,
        fn create(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.created += 1;
        }
    };
    var host: Host = .{};
    const view = try ai.mount(.{
        .cx = cx,
        .scope = scope,
        .parent = cx.root,
        .sessions = &.{ .{ .id = "one", .title = "编译记录" }, .{ .id = "two", .title = "机器巡检" } },
        .callbacks = .{ .context = &host, .new_chat = Host.create },
    });
    settle(cx);
    const header = view.shared_header;
    try std.testing.expectEqual(@as(f32, 24), header.root.globalRect().h);
    try std.testing.expectEqual(@as(f32, 17), header.icon.globalRect().w);
    try std.testing.expectEqual(@as(f32, 13), header.title.getText().?.font_size);
    try std.testing.expectEqual(@as(u16, 700), header.title.getText().?.font_weight);
    try std.testing.expectEqual(@as(usize, 2), view.session_list.children.items.len);
    try std.testing.expectEqual(.none, view.search_input.node.style.display);
    header.setExpanded(true);
    for (0..16) |_| settle(cx);
    cx.setFocus(view.search_input.input_container);
    cx.handleTextInput("巡检");
    settle(cx);
    try std.testing.expectEqualStrings("巡检", view.search_text);
    try std.testing.expectEqual(@as(usize, 1), view.session_list.children.items.len);
    try std.testing.expectEqualStrings("机器巡检", view.sessions.items[1].title);
    header.setExpanded(false);
    for (0..16) |_| settle(cx);
    try std.testing.expectEqualStrings("", view.search_text);
    try std.testing.expectEqual(@as(usize, 2), view.session_list.children.items.len);
    const rect = view.new_chat_button.globalRect();
    cx.handleMouseDown(rect.x + rect.w / 2, rect.y + rect.h / 2, .{});
    cx.handleMouseUp(rect.x + rect.w / 2, rect.y + rect.h / 2);
    try std.testing.expectEqual(@as(usize, 1), host.created);
}
