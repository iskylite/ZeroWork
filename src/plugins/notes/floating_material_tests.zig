const std = @import("std");
const ui = @import("ui");
const notes = @import("view.zig");
const theme = @import("styles.zig").theme;
const Store = @import("store.zig").Store;
const Sessions = @import("document_sessions.zig").Sessions;

fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |name| if (std.mem.eql(u8, name, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |found| return found;
    return null;
}

fn settle(cx: *ui.Cx) void {
    for (0..6) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
}

fn expectPopover(node: *ui.Node) !void {
    try std.testing.expect(node.isDisplayedInTree());
    const glass = node.style.glass_params() orelse return error.NoPopoverMaterial;
    try std.testing.expectEqualDeep(theme.popoverGlass(), glass);
    try std.testing.expect(glass.blur_level > 0 and glass.backdrop_blur >= 18);
    try std.testing.expectEqual(theme.glassRimWidth(), node.style.border.width);
    try std.testing.expectEqual(theme.glassRim(), node.style.border.color);
    try std.testing.expectEqual(@as(f32, 12), node.style.effectiveRadius());
    try std.testing.expectEqualSlices(ui.Shadow, &.{theme.floatingShadow()}, node.style.shadowSlice());
}

test "notes phase one mounted tree and outline use popover optics without changing the fixed rail or Find" {
    const previous = .{ theme.surfaceStyle(), theme.density(), theme.windowActive(), theme.materialParameters(), theme.materialVisible(), ui.a11y.preferences.current() };
    defer {
        ui.a11y.preferences.set(previous[5]);
        theme.setSurfacePreferences(previous[0], previous[1], previous[2]);
        _ = theme.setMaterialParameters(previous[3].transparency, previous[3].blur);
        _ = theme.setMaterialVisible(previous[4]);
    }
    ui.a11y.preferences.set(.{});
    theme.setSurfacePreferences(.modern, .comfortable, true);
    _ = theme.setMaterialVisible(true);
    _ = theme.setMaterialParameters(75, 0);

    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var documents = Sessions.init(a, &store);
    defer documents.deinit();
    const key = try store.createNote(try store.createLibrary("目录"), null, "标题");
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1000, 680);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try notes.mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(notes.openNote(instance, key));
    settle(cx);

    const root = notes.rootNode(instance).?;
    const tree = find(root, "notes.navigation").?;
    try std.testing.expect(tree.isDisplayedInTree());
    try std.testing.expectEqualDeep(theme.sidebarGlass(), tree.style.glass_params().?);
    try std.testing.expect(notes.toggleDirectory(instance));
    settle(cx);
    try std.testing.expect(!tree.isDisplayedInTree());
    find(root, "notes.breadcrumb.open-tree").?.behavior.events.on_click.?.invoke();
    settle(cx);
    try expectPopover(tree);

    find(root, "notes.outline.toggle").?.behavior.events.on_click.?.invoke();
    settle(cx);
    try expectPopover(find(root, "notes.outline").?);
    try std.testing.expect(!tree.isDisplayedInTree());
    _ = notes.handleKey(instance, .f, .{ .super = true });
    settle(cx);
    const finder = find(root, "notes.find").?;
    try std.testing.expect(finder.isDisplayedInTree());
    try std.testing.expectEqualDeep(theme.toastGlass(), finder.style.glass_params().?);

    // The same retained tree must downgrade on re-entry to its fixed role.
    try std.testing.expect(notes.toggleDirectory(instance));
    settle(cx);
    try std.testing.expect(tree.isDisplayedInTree());
    try std.testing.expectEqualDeep(theme.sidebarGlass(), tree.style.glass_params().?);
}
