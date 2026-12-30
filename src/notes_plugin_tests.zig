const std = @import("std");
const ui = @import("ui");
const notes = @import("plugins/notes/plugin.zig");
const workspace_mod = @import("ui/workspace.zig");
const app_mod = @import("ui/application_host.zig");
const session = @import("host/session_host.zig");
const config = @import("config/config.zig");
const contract = @import("host/plugin_ui_contract.zig");
const floating = @import("plugins/notes/floating.zig");
const notes_view = @import("plugins/notes/view.zig");

test {
    _ = @import("plugins/notes/web_surface.zig");
}

test "notes floating quick creation reuses the same renderer in the tab and gates failed close" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hosts.toml", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "hosts.toml", a);
    defer a.free(path);
    var plugin: notes.Plugin = .{ .allocator = a, .io = io, .data = tmp.dir };
    defer plugin.deinit();
    try std.testing.expect(!plugin.manifest().workspace_chrome.show_host_sidebar);
    const domain = try app_mod.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    var slots: [4]*ui.Node = undefined;
    for (&slots) |*slot| {
        slot.* = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        try cx.root.?.appendChild(a, slot.*);
    }
    const prefs: config.Config = .{};
    const workspace = try workspace_mod.Workspace.init(a, cx, scope, io, &prefs, path, slots[0], slots[1], slots[2], slots[3]);
    const app = try app_mod.ApplicationHost.initInDomain(domain, workspace, null);
    defer app.deinit();
    app.install();
    const connection = try workspace.createPluginSession(.{ .session_id = @fromBackingInt(9) }, .{ .protocol_id = "test.connection", .name = "连接", .payload_version = 1, .payload = "{}" }, .{ .kind = "test.connection", .mount = mountConnection });
    const panel = try floating.View.mount(workspace, scope, cx.root.?);
    cx.layout();

    try panel.toggle(app);
    _ = try panel.tick(app);
    const owner = app.detached_quick_content.?.handle;
    _ = try app.safeTick();
    try std.testing.expect(try panel.tick(app));
    cx.frame_time_ms += 250;
    _ = try panel.tick(app);
    cx.layout();
    const available = workspace.terminal_area.globalRect();
    const visible = panel.root.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 960), visible.w, 0.01);
    try std.testing.expectApproxEqAbs(available.x + available.w, visible.x + visible.w, 0.01);
    try std.testing.expectApproxEqAbs(available.h, visible.h, 0.01);
    try std.testing.expectEqual(@as(usize, 1), workspace.tabs.items.len);
    try std.testing.expectEqual(connection, workspace.tabs.items[workspace.active_tab.?].id);
    try std.testing.expectEqual(session.Lifecycle.ready, app.sessions.queryState(owner).?.lifecycle);
    const original = panel.detached.?.instance;
    const connection_tab = workspace.tabs.items[workspace.active_tab.?];
    cx.window_active = false;
    try std.testing.expect(notes_view.focus(original));
    panel.setWindowVisible(app, false);
    try std.testing.expect(!notes_view.focus(original));
    try std.testing.expectEqual(contract.ContentPresentation.active, connection_tab.plugin_presentation);
    try std.testing.expect(panel.focusOwner(app, owner));
    panel.setWindowVisible(app, true);
    try std.testing.expect(notes_view.focus(original));
    cx.window_active = true;
    const store = try plugin.openStore();
    const library_id = try store.createLibrary("测试");
    const key = try store.createNote(library_id, null, "新文档");
    const documents = try plugin.documentSessions();
    try std.testing.expect(notes_view.openNote(original, key));
    for (0..6) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(owner, documents.ownerFor(key).?);
    const lease = (try documents.open(key, owner)).lease;
    const other_owner = connection_tab.content_owner.session;
    try std.testing.expect(!owner.eql(other_owner));
    try std.testing.expectEqual(owner, (try documents.open(key, other_owner)).occupied);
    try std.testing.expectEqualStrings("notes.editor.active", cx.focus_manager.getFocused().?.meta.ownership.meta.test_id.?);
    const editor = cx.focus_manager.getFocused().?;
    cx.handleTextInput("保存失败时保留这行");
    try std.testing.expectEqualStrings("保存失败时保留这行", (try documents.snapshot(lease)).body_md);
    try panel.toggle(app);
    try std.testing.expect(try panel.tick(app));
    cx.frame_time_ms += 250;
    _ = try panel.tick(app);
    try std.testing.expectEqual(.none, panel.root.style.display);
    panel.setWindowVisible(app, false);
    panel.setWindowVisible(app, true);
    try std.testing.expect(!notes_view.focus(original));
    try std.testing.expect(!panel.focusOwner(app, try owner.nextGeneration()));
    try std.testing.expect(panel.focusOwner(app, owner));
    try std.testing.expect(try panel.tick(app));
    try std.testing.expectEqual(original.context, panel.detached.?.instance.context);
    try panel.openTab(app);
    try std.testing.expect(try panel.tick(app));

    try app.openSingletonQuickContent(notes.id, notes.payload);
    try std.testing.expectEqual(@as(usize, 2), workspace.tabs.items.len);
    const tab = workspace.tabs.items[1];
    try std.testing.expect(tab.content_owner.session.eql(owner));
    try std.testing.expectEqual(original.context, tab.plugin_renderer.?.context);
    try std.testing.expectEqual(lease, (try documents.open(key, owner)).lease);
    const transferred = try documents.snapshot(lease);
    try std.testing.expect(transferred.dirty);
    try std.testing.expectEqualStrings("保存失败时保留这行", transferred.body_md);
    try std.testing.expectEqual(session.Lifecycle.attached, app.sessions.queryState(owner).?.lifecycle);
    try std.testing.expectEqualStrings("我的笔记", tab.titleSlice());
    try std.testing.expect(tab.terminal == null and tab.runtime == null and tab.host_snapshot == null);
    try std.testing.expectEqualStrings("notes.workspace", notes_view.rootNode(tab.plugin_renderer.?).?.meta.ownership.meta.test_id.?);

    const session_count = app.sessions.sessions.items.len;
    try workspace.newSessionFromTab(1);
    _ = try app.safeTick();
    try std.testing.expectEqual(session_count, app.sessions.sessions.items.len);
    try std.testing.expectEqual(@as(usize, 2), workspace.tabs.items.len);
    var roster = @import("ui/group_model.zig").Roster.init(a);
    defer roster.deinit();
    try std.testing.expectError(error.UnsupportedService, workspace.splitGroup(&roster, false));
    try std.testing.expectEqual(@as(usize, 0), roster.groups.items.len);

    panel.setWindowVisible(app, false);
    try std.testing.expectEqual(contract.ContentPresentation.occluded, tab.plugin_presentation);
    workspace.activateTabId(connection_tab.tab_id);
    try std.testing.expectEqual(contract.ContentPresentation.hidden, tab.plugin_presentation);
    panel.setWindowVisible(app, true);
    try std.testing.expectEqual(contract.ContentPresentation.hidden, tab.plugin_presentation);

    try panel.toggle(app);
    try std.testing.expect(try panel.tick(app));
    try std.testing.expectEqual(notes_view.rootNode(original).?, tab.plugin_floating_root.?);
    try std.testing.expectEqual(@as(usize, 2), workspace.tabs.items.len);
    try std.testing.expectEqual(original.context, panel.focused().?.context);
    try std.testing.expectEqual(editor, cx.focus_manager.getFocused().?);
    try std.testing.expectEqual(lease, (try documents.open(key, owner)).lease);
    try std.testing.expectEqual(owner, (try documents.open(key, other_owner)).occupied);
    try std.testing.expectEqual(contract.ContentPresentation.active, tab.plugin_presentation);
    panel.setWindowVisible(app, false);
    try std.testing.expectEqual(contract.ContentPresentation.occluded, tab.plugin_presentation);
    panel.setWindowVisible(app, true);
    try std.testing.expectEqual(contract.ContentPresentation.active, tab.plugin_presentation);
    panel.hide();
    try std.testing.expectEqual(contract.ContentPresentation.hidden, tab.plugin_presentation);

    panel.setWindowVisible(app, false);
    try std.testing.expect(panel.focusOwner(app, owner));
    panel.setWindowVisible(app, true);
    try std.testing.expectEqual(contract.ContentPresentation.active, tab.plugin_presentation);
    try std.testing.expectEqual(original.context, tab.plugin_renderer.?.context);

    var broken = io.vtable.*;
    broken.dirRename = failReplace;
    store.io.vtable = &broken;
    defer store.io = io;

    var auxiliary_cancelled = false;
    app.window_auxiliary = .{
        .context = &auxiliary_cancelled,
        .cancel = struct {
            fn cancel(raw: *anyopaque) void {
                const value: *bool = @ptrCast(@alignCast(raw));
                value.* = true;
            }
        }.cancel,
        .released = struct {
            fn released(_: *anyopaque) bool {
                return true;
            }
        }.released,
    };
    try std.testing.expectError(error.AccessDenied, app.requestWindowClose());
    try std.testing.expect(!auxiliary_cancelled and !app.windowClosePending());
    app.window_auxiliary = null;

    workspace.forceCloseTab(1);
    try std.testing.expect(workspace.tabs.items[1] == tab and !tab.closing);
    try std.testing.expectEqual(session.Lifecycle.attached, app.sessions.queryState(owner).?.lifecycle);
    const failed = try documents.snapshot(lease);
    try std.testing.expect(failed.dirty);
    try std.testing.expectEqual(@as(?anyerror, error.AccessDenied), failed.save_error);
    try std.testing.expectEqualStrings("保存失败时保留这行", failed.body_md);

    store.io = io;
    workspace.forceCloseTab(1);
    for (0..6) |_| {
        _ = try app.safeTick();
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(usize, 1), workspace.tabs.items.len);
    try std.testing.expectEqual(connection, workspace.tabs.items[0].id);
    const saved = try store.loadNote(a, key, .active);
    defer saved.deinit();
    try std.testing.expectEqualStrings("保存失败时保留这行", saved.value.body_md);
    try std.testing.expect(documents.ownerFor(key) == null);
    try std.testing.expectError(error.StaleLease, documents.snapshot(lease));
    const replacement = (try documents.open(key, other_owner)).lease;
    defer documents.release(replacement) catch {};
    try std.testing.expect(replacement.epoch != lease.epoch);
    try std.testing.expectEqualStrings("保存失败时保留这行", (try documents.snapshot(replacement)).body_md);
}

fn mountConnection(_: ?*anyopaque, request: contract.ContentMount) !contract.RendererInstance {
    const Connection = struct {
        fn update(_: *anyopaque, _: contract.ContentUpdate) !void {}
        fn focus(_: *anyopaque, _: bool) void {}
        fn presentation(_: *anyopaque, _: contract.ContentPresentation) void {}
        fn unmount(_: *anyopaque) void {}
    };
    return .{ .context = request.slot, .vtable = &.{ .update = Connection.update, .focus_changed = Connection.focus, .unmount = Connection.unmount, .presentation_changed = Connection.presentation } };
}

fn failReplace(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenameError!void {
    return error.AccessDenied;
}

const NotesShield = struct {
    fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
        if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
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

    fn expectClear(node: *ui.Node) !void {
        try std.testing.expectEqual(@as(u8, 0), node.getBackground().a);
        try std.testing.expect(node.style.glass_params() == null);
        try std.testing.expectEqual(@as(f32, 0), node.style.effectiveRadius());
        try std.testing.expectEqual(.@"opaque", node.style.hit_behavior());
    }

    fn dismiss(cx: *ui.Cx, root: *ui.Node, node: *ui.Node, top: f32, left: f32) !void {
        const r = root.globalRect();
        const s = node.globalRect();
        try std.testing.expect(node.isDisplayedInTree());
        try std.testing.expectApproxEqAbs(r.y + top, s.y, 0.01);
        try std.testing.expectApproxEqAbs(r.x + left, s.x, 0.01);
        try std.testing.expectApproxEqAbs(r.x + r.w, s.x + s.w, 0.01);
        try std.testing.expectApproxEqAbs(r.y + r.h, s.y + s.h, 0.01);
        // Inside the last pixel of the previously missing right-hand strip; far
        // outside the tree. Exercise real hit testing, not just the callback.
        const x = r.x + r.w - 1;
        const y = r.y + r.h - 1;
        try std.testing.expectEqual(node, cx.hitTest(x, y).?);
        cx.handleMouseMove(x, y);
        settle(cx);
        try expectClear(node);
        cx.handleMouseDown(x, y, .{});
        settle(cx);
        try expectClear(node);
        cx.handleMouseUp(x, y);
        settle(cx);
        try std.testing.expect(!node.isDisplayedInTree());
    }
};

test "notes phase one dismissal shield stays flat and covers docked compact and floating bounds" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var plugin: notes.Plugin = .{ .allocator = a, .io = io, .data = tmp.dir };
    defer plugin.deinit();
    const store = try plugin.openStore();
    const key = try store.createNote(try store.createLibrary("目录"), null, "文档");
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(680, 500);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const instance = try notes_view.mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(3), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, store, try plugin.documentSessions());
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(notes_view.openNote(instance, key));
    NotesShield.settle(cx);
    const root = notes_view.rootNode(instance).?;
    const shield = NotesShield.find(root, "notes.navigation.dismiss").?;
    const tree = NotesShield.find(root, "notes.navigation").?;
    const style = @import("plugins/notes/styles.zig");
    try std.testing.expect(!shield.isDisplayedInTree());
    try std.testing.expectEqual(.button, shield.behavior.interaction.a11y.?.role);
    try std.testing.expectEqualStrings("收起目录", shield.behavior.interaction.a11y.?.label.?);
    const browse = NotesShield.find(root, "notes.breadcrumb.open-tree").?;
    browse.behavior.events.on_click.?.invoke();
    NotesShield.settle(cx);
    try std.testing.expect(tree.isDisplayedInTree());
    const row = NotesShield.find(tree, "notes.directory.row").?;
    const rr = row.globalRect();
    cx.handleMouseMove(rr.x + rr.w / 2, rr.y + rr.h / 2);
    NotesShield.settle(cx);
    const more = NotesShield.find(row, "notes.directory.more").?;
    const mr = more.globalRect();
    const hit = cx.hitTest(mr.x + mr.w / 2, mr.y + mr.h / 2).?;
    try std.testing.expect(hit == more or hit.isDescendantOf(more));
    cx.handleMouseDown(mr.x + mr.w / 2, mr.y + mr.h / 2, .{});
    cx.handleMouseUp(mr.x + mr.w / 2, mr.y + mr.h / 2);
    NotesShield.settle(cx);
    const menu = cx.focus_manager.getFocused() orelse return error.ExpectedDirectoryMenu;
    try std.testing.expectEqual(.menu, menu.behavior.interaction.a11y.?.role);
    try std.testing.expect(tree.isDisplayedInTree());
    cx.handleKeyDown(.escape, .{});
    NotesShield.settle(cx);
    try std.testing.expect(tree.isDisplayedInTree());
    try NotesShield.dismiss(cx, root, shield, style.toolbar_height, 0);
    try std.testing.expect(!tree.isDisplayedInTree());
    // Compact pinned directory covers just the document; dismiss restores
    // the actual previously focused editor, not the transparent pointer surface.
    const editor = NotesShield.find(root, "notes.editor.active").?;
    cx.setFocus(editor);
    try std.testing.expect(notes_view.toggleDirectory(instance));
    NotesShield.settle(cx);
    try NotesShield.dismiss(cx, root, shield, 0, style.directory_width);
    try std.testing.expectEqual(editor, cx.focus_manager.getFocused().?);

    var slots: [5]*ui.Node = undefined;
    for (&slots) |*slot| {
        slot.* = try ui.box(cx, .{ .position = .absolute, .height = .{ .px = 28 } }, .{});
        try cx.root.?.appendChild(a, slot.*);
    }
    notes_view.setFloatingHeader(instance, .{
        .breadcrumb = slots[0],
        .separator = slots[1],
        .editing = slots[2],
        .document = slots[3],
        .directory = slots[4],
    });
    NotesShield.settle(cx);
    try std.testing.expect(notes_view.toggleDirectory(instance));
    NotesShield.settle(cx);
    try NotesShield.dismiss(cx, root, shield, 0, 0);
    notes_view.setFloatingHeader(instance, null);
    NotesShield.settle(cx);
    browse.behavior.events.on_click.?.invoke();
    NotesShield.settle(cx);
    try NotesShield.dismiss(cx, root, shield, style.toolbar_height, 0);
}

test "notes floating dismisses when clicking host sidebar items or blank surface" {
    const Sidebar = @import("ui/sidebar_view.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hosts.toml", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "hosts.toml", a);
    defer a.free(path);
    var plugin: notes.Plugin = .{ .allocator = a, .io = io, .data = tmp.dir };
    defer plugin.deinit();
    const domain = try app_mod.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    const shell = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column, .hit_roles = .{ .pointer = true } }, .{});
    try cx.root.?.appendChild(a, shell);
    const title_bar = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 44 }, .flex_shrink = 0, .hit_roles = .{ .pointer = true } }, .{});
    try shell.appendChild(a, title_bar);
    const main_row = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = 8 }, .{});
    try shell.appendChild(a, main_row);

    const sidebar_list = try ui.box(cx, .{ .width = .fill(), .direction = .column }, .{});
    const tab_bar = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 32 } }, .{});
    try title_bar.appendChild(a, tab_bar);
    const terminal_area = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .hit_roles = .{ .pointer = true } }, .{});
    const empty_state = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    try terminal_area.appendChild(a, empty_state);

    const prefs: config.Config = .{};
    const workspace = try workspace_mod.Workspace.init(a, cx, scope, io, &prefs, path, sidebar_list, tab_bar, terminal_area, empty_state);
    const SidebarHooks = struct {
        collapsed: usize = 0,
        fn collapse(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.collapsed += 1;
        }
        fn searchChanged(_: *@This(), _: []const u8) void {}
    };
    var hooks: SidebarHooks = .{};
    const sidebar_view = try Sidebar.View.mount(cx, scope, sidebar_list, .{
        .context = &hooks,
        .collapse = SidebarHooks.collapse,
        .search_changed = cx.on(SidebarHooks, &hooks, SidebarHooks.searchChanged),
        .bridge = .{},
    });
    sidebar_view.full.setDisplay(.flex);
    sidebar_view.empty.setDisplay(.none);
    workspace.sidebar_chrome = sidebar_view;
    try main_row.appendChild(a, sidebar_view.root);
    try main_row.appendChild(a, terminal_area);

    const app = try app_mod.ApplicationHost.initInDomain(domain, workspace, null);
    defer app.deinit();
    app.install();
    _ = try workspace.createPluginSession(.{ .session_id = @fromBackingInt(11) }, .{ .protocol_id = "test.connection", .name = "连接", .payload_version = 1, .payload = "{}" }, .{ .kind = "test.connection", .mount = mountConnection });
    const panel = try floating.View.mount(workspace, scope, cx.root.?);

    const Capture = struct {
        cx: *ui.Cx,
        panel: *floating.View,
        fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return .ignored));
            switch (event) {
                .mouse_down => |mouse| {
                    if (mouse.button == .left) {
                        if (self.cx.dispatcher.mouseDownNode()) |target| self.panel.dismissOnOutsidePress(target);
                    } else if (mouse.button == .right) {
                        if (self.cx.hitTest(mouse.x, mouse.y)) |target| self.panel.dismissOnOutsidePress(target);
                    }
                },
                else => {},
            }
            return .ignored;
        }
    };
    var capture: Capture = .{ .cx = cx, .panel = panel };
    cx.root.?.behavior.events.capture_context = &capture;
    cx.root.?.behavior.events.on_event_capture = Capture.onEvent;

    const Helper = struct {
        fn settle(c: *ui.Cx, p: *floating.View, h: *app_mod.ApplicationHost) !void {
            for (0..20) |_| {
                _ = try h.safeTick();
                _ = try p.tick(h);
                c.advanceFrameClock();
                c.layout();
                _ = c.render();
            }
        }
        fn open(c: *ui.Cx, p: *floating.View, h: *app_mod.ApplicationHost) !void {
            if (!p.want_visible) try p.toggle(h);
            try settle(c, p, h);
            try std.testing.expect(p.want_visible);
            try std.testing.expect(p.root.isDisplayedInTree());
        }
        fn click(c: *ui.Cx, x: f32, y: f32) void {
            c.handleMouseDown(x, y, .{});
            c.handleMouseUp(x, y);
        }
    };

    try Helper.open(cx, panel, app);
    try std.testing.expect(panel.isVisible());

    // 1. Clicking the title bar keeps the floating notes drawer open.
    const title_rect = title_bar.globalRect();
    Helper.click(cx, title_rect.x + 20, title_rect.y + title_rect.h / 2);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(panel.want_visible);
    try std.testing.expect(panel.isVisible());
    try std.testing.expect(panel.root.isDisplayedInTree());

    // 2. Clicking inside the floating notes drawer keeps it open.
    const panel_rect = panel.root.globalRect();
    Helper.click(cx, panel_rect.x + 24, panel_rect.y + 24);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(panel.want_visible);
    try std.testing.expect(panel.isVisible());
    try std.testing.expect(panel.root.isDisplayedInTree());

    // 3. Clicking a host sidebar row dismisses the drawer and still delivers the click to the row.
    const local_row = NotesShield.find(sidebar_view.root, "sidebar.local").?;
    const row_rect = local_row.globalRect();
    workspace.selected_local = false;
    Helper.click(cx, row_rect.x + row_rect.w / 2, row_rect.y + row_rect.h / 2);
    try std.testing.expect(!panel.want_visible);
    try std.testing.expect(workspace.selected_local);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(!panel.isVisible());
    try std.testing.expect(!panel.root.isDisplayedInTree());

    // 4. Clicking blank chrome inside the host sidebar header hits sidebar.root (not shell) and dismisses.
    try Helper.open(cx, panel, app);
    try std.testing.expect(panel.isVisible());
    const header_rect = sidebar_view.header.globalRect();
    const header_x = header_rect.x + 4;
    const header_y = header_rect.y + 4;
    try std.testing.expect(cx.hitTest(header_x, header_y).?.isDescendantOf(sidebar_view.root));
    Helper.click(cx, header_x, header_y);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(!panel.want_visible);
    try std.testing.expect(!panel.isVisible());
    try std.testing.expect(!panel.root.isDisplayedInTree());

    // 5. Right-clicking a host sidebar row also dismisses the drawer.
    try Helper.open(cx, panel, app);
    try std.testing.expect(panel.isVisible());
    cx.handleMouseDownEx(row_rect.x + row_rect.w / 2, row_rect.y + row_rect.h / 2, .right, .{});
    cx.handleMouseUpEx(row_rect.x + row_rect.w / 2, row_rect.y + row_rect.h / 2, .right, .{});
    try Helper.settle(cx, panel, app);
    try std.testing.expect(!panel.want_visible);
    try std.testing.expect(!panel.isVisible());
    try std.testing.expect(!panel.root.isDisplayedInTree());

    // 6. Clicking blank space in the empty host sidebar view hits sidebar.root and dismisses.
    sidebar_view.full.setDisplay(.none);
    sidebar_view.empty.setDisplay(.flex);
    try Helper.open(cx, panel, app);
    try std.testing.expect(panel.isVisible());
    const empty_rect = sidebar_view.root.globalRect();
    const empty_x = empty_rect.x + 12;
    const empty_y = empty_rect.y + empty_rect.h / 2;
    try std.testing.expect(cx.hitTest(empty_x, empty_y).?.isDescendantOf(sidebar_view.root));
    Helper.click(cx, empty_x, empty_y);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(!panel.want_visible);
    try std.testing.expect(!panel.isVisible());
    try std.testing.expect(!panel.root.isDisplayedInTree());

    // 7. Clicking the immersive rail collapse button inside sidebar.window_controls does not dismiss.
    sidebar_view.full.setDisplay(.flex);
    sidebar_view.empty.setDisplay(.none);
    sidebar_view.setImmersive(true);
    try Helper.open(cx, panel, app);
    try std.testing.expect(panel.isVisible());
    const collapse_btn = NotesShield.find(sidebar_view.window_controls, "sidebar.collapse.card").?;
    const collapse_rect = collapse_btn.globalRect();
    Helper.click(cx, collapse_rect.x + collapse_rect.w / 2, collapse_rect.y + collapse_rect.h / 2);
    try Helper.settle(cx, panel, app);
    try std.testing.expectEqual(@as(usize, 1), hooks.collapsed);
    try std.testing.expect(panel.want_visible);
    try std.testing.expect(panel.isVisible());
    try std.testing.expect(panel.root.isDisplayedInTree());

    // 8. Clicking the exposed connection content area still dismisses the drawer.
    const term_rect = terminal_area.globalRect();
    Helper.click(cx, term_rect.x + 16, term_rect.y + 40);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(!panel.want_visible);
    try std.testing.expect(!panel.isVisible());
    try std.testing.expect(!panel.root.isDisplayedInTree());

    try panel.prepareQuit(app);
}

test "notes floating aligns to content_stack height when history replay bar is visible" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hosts.toml", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "hosts.toml", a);
    defer a.free(path);
    var plugin: notes.Plugin = .{ .allocator = a, .io = io, .data = tmp.dir };
    defer plugin.deinit();
    const domain = try app_mod.Domain.initWithContributions(a, false, &.{plugin.manifest()}, &.{plugin.renderer()});
    defer domain.deinit();
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    const shell = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column, .hit_roles = .{ .pointer = true } }, .{});
    try cx.root.?.appendChild(a, shell);
    const title_bar = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 40 }, .flex_shrink = 0 }, .{});
    try shell.appendChild(a, title_bar);
    const main_row = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = 8 }, .{});
    try shell.appendChild(a, main_row);

    const sidebar = try ui.box(cx, .{ .width = .{ .px = 240 }, .height = .fill(), .flex_shrink = 0 }, .{});
    try main_row.appendChild(a, sidebar);
    const content_stack = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0, .direction = .column }, .{});
    try main_row.appendChild(a, content_stack);
    const history_card_host = try ui.box(cx, .{ .width = .fill(), .direction = .column, .flex_shrink = 0 }, .{});
    const history_card = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 44 }, .margin = .{ .bottom = 8 }, .flex_shrink = 0, .hit_roles = .{ .pointer = true } }, .{});
    try history_card_host.appendChild(a, history_card);
    try content_stack.appendChild(a, history_card_host);
    const content_row = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0, .direction = .row }, .{});
    try content_stack.appendChild(a, content_row);
    const terminal_area = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0, .hit_roles = .{ .pointer = true } }, .{});
    try content_row.appendChild(a, terminal_area);

    const sidebar_list = try ui.box(cx, .{ .width = .fill(), .direction = .column }, .{});
    try sidebar.appendChild(a, sidebar_list);
    const tab_bar = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 32 } }, .{});
    try title_bar.appendChild(a, tab_bar);
    const empty_state = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    try terminal_area.appendChild(a, empty_state);

    const prefs: config.Config = .{};
    const workspace = try workspace_mod.Workspace.init(a, cx, scope, io, &prefs, path, sidebar_list, tab_bar, terminal_area, empty_state);
    workspace.history_card_host = history_card_host;
    workspace.content_stack = content_stack;

    const app = try app_mod.ApplicationHost.initInDomain(domain, workspace, null);
    defer app.deinit();
    app.install();
    _ = try workspace.createPluginSession(.{ .session_id = @fromBackingInt(12) }, .{ .protocol_id = "test.connection", .name = "连接", .payload_version = 1, .payload = "{}" }, .{ .kind = "test.connection", .mount = mountConnection });
    const panel = try floating.View.mount(workspace, scope, cx.root.?);
    errdefer panel.prepareQuit(app) catch {};

    const Capture = struct {
        cx: *ui.Cx,
        panel: *floating.View,
        fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return .ignored));
            switch (event) {
                .mouse_down => |mouse| {
                    if (mouse.button == .left) {
                        if (self.cx.dispatcher.mouseDownNode()) |target| self.panel.dismissOnOutsidePress(target);
                    } else if (mouse.button == .right) {
                        if (self.cx.hitTest(mouse.x, mouse.y)) |target| self.panel.dismissOnOutsidePress(target);
                    }
                },
                else => {},
            }
            return .ignored;
        }
    };
    var capture: Capture = .{ .cx = cx, .panel = panel };
    cx.root.?.behavior.events.capture_context = &capture;
    cx.root.?.behavior.events.on_event_capture = Capture.onEvent;

    const Helper = struct {
        fn settle(c: *ui.Cx, p: *floating.View, h: *app_mod.ApplicationHost) !void {
            for (0..20) |_| {
                _ = try h.safeTick();
                _ = try p.tick(h);
                c.advanceFrameClock();
                c.layout();
                _ = c.render();
            }
        }
        fn click(c: *ui.Cx, x: f32, y: f32) void {
            c.handleMouseDown(x, y, .{});
            c.handleMouseUp(x, y);
        }
    };

    try panel.toggle(app);
    try Helper.settle(cx, panel, app);

    const stack_rect = content_stack.globalRect();
    const sidebar_rect = sidebar.globalRect();
    const term_rect = terminal_area.globalRect();
    const doc_rect = panel.root.globalRect();

    // 1. Confirm history card actually shrank terminal_area by 52pt.
    try std.testing.expectApproxEqAbs(stack_rect.y + 52, term_rect.y, 0.01);
    try std.testing.expectApproxEqAbs(stack_rect.h - 52, term_rect.h, 0.01);

    // 2. Floating notes document card aligns with full content_stack and host sidebar.
    try std.testing.expectApproxEqAbs(stack_rect.y, doc_rect.y, 0.01);
    try std.testing.expectApproxEqAbs(stack_rect.h, doc_rect.h, 0.01);
    try std.testing.expectApproxEqAbs(sidebar_rect.y, doc_rect.y, 0.01);
    try std.testing.expectApproxEqAbs(sidebar_rect.h, doc_rect.h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 960), doc_rect.w, 0.01);
    try std.testing.expectApproxEqAbs(stack_rect.x + stack_rect.w, doc_rect.x + doc_rect.w, 0.01);

    // 3. Independent floating notes sidebar frame/style also aligns with full content_stack height.
    try std.testing.expectApproxEqAbs(stack_rect.y, panel.sidebar_frame.y, 0.01);
    try std.testing.expectApproxEqAbs(stack_rect.h, panel.sidebar_frame.h, 0.01);
    try std.testing.expectApproxEqAbs(stack_rect.y, panel.sidebar_root.style.inset().top.px, 0.01);
    try std.testing.expectApproxEqAbs(stack_rect.h, panel.sidebar_root.style.height.px, 0.01);

    // 4. Clicking inside the top 52pt band of panel.root keeps the drawer open.
    Helper.click(cx, doc_rect.x + 24, doc_rect.y + 20);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(panel.want_visible);
    try std.testing.expect(panel.isVisible());

    // 5. Clicking the exposed left portion of history_card dismisses the drawer.
    const history_rect = history_card.globalRect();
    try std.testing.expect(history_rect.x < doc_rect.x);
    Helper.click(cx, history_rect.x + 16, history_rect.y + 20);
    try Helper.settle(cx, panel, app);
    try std.testing.expect(!panel.want_visible);
    try std.testing.expect(!panel.isVisible());

    // 6. Re-opening and hiding history_card_host keeps panel.root at the exact same y and h.
    try panel.toggle(app);
    try Helper.settle(cx, panel, app);
    history_card_host.setDisplay(.none);
    try Helper.settle(cx, panel, app);
    const doc_rect_after = panel.root.globalRect();
    try std.testing.expectApproxEqAbs(doc_rect.y, doc_rect_after.y, 0.01);
    try std.testing.expectApproxEqAbs(doc_rect.h, doc_rect_after.h, 0.01);

    try panel.prepareQuit(app);
}
