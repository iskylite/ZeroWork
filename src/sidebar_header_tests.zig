const std = @import("std");
const ui = @import("ui");
const Header = @import("ui/sidebar_header.zig");
const Host = @import("ui/sidebar_view.zig");
const search_glass = @import("ui/search_glass.zig");
const S = Host.styles;
const T = S.theme;
const a = std.testing.allocator;

const Capture = struct {
    creates: usize = 0,
    changes: usize = 0,
    value: [128]u8 = undefined,
    value_len: usize = 0,
    fn create(self: *@This()) void {
        self.creates += 1;
    }
    fn changed(self: *@This(), value: []const u8) void {
        self.changes += 1;
        self.value_len = @min(value.len, self.value.len);
        @memcpy(self.value[0..self.value_len], value[0..self.value_len]);
    }
    fn collapse(_: *anyopaque) void {}
};

const Fixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    root: *ui.Node,
    column: *ui.Node,
    fn init() !Fixture {
        const cx = try ui.Cx.init(a, std.testing.io);
        errdefer cx.deinit();
        cx.setViewport(900, 794);
        cx.bindFrameClock();
        cx.svg_textures.setLoader(.{ .load_fn = struct {
            fn load(_: ?*anyopaque, _: []const u8, _: u32, _: u32) !u32 {
                return 9001;
            }
        }.load });
        cx.setTheme(T.widgetTheme(T.currentName()));
        const scope = try ui.Scope.init(a, null, cx.owner);
        const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row }, .{});
        cx.root = root;
        var full = S.full();
        full.width = .{ .px = 238 };
        const column = try ui.box(cx, full, .{});
        try root.appendChild(a, column);
        return .{ .cx = cx, .scope = scope, .root = root, .column = column };
    }
    fn deinit(self: Fixture) void {
        self.scope.dispose();
        self.cx.deinit();
    }
    fn tick(self: Fixture, ms: f64) void {
        self.cx.frame_count += 1;
        self.cx.frame_time_ms += ms;
        self.cx.bindFrameClock();
        _ = self.cx.render();
    }
    fn settle(self: Fixture) void {
        for (0..16) |_| self.tick(16);
    }
    fn click(self: Fixture, node: *ui.Node) void {
        const r = node.globalRect();
        self.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
        self.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
    }
    fn mount(self: Fixture, capture: *Capture) !*Header.View {
        const view = try Header.View.mount(self.cx, self.scope, .{ .icon = ui.icons.get("server").?, .title = "主机与连接", .id_prefix = "shared", .search_label = "搜索主机", .search_placeholder = "搜索主机、标签、地址…", .on_create = self.cx.on(Capture, capture, Capture.create), .on_search_changed = self.cx.on(Capture, capture, Capture.changed) });
        try self.column.appendChild(a, view.root);
        return view;
    }
};

test "sidebar shared header matches the actual default host font and native geometry" {
    const FontSystem = @typeInfo(@typeInfo(@TypeOf(@as(ui.Cx, undefined).text.font_system)).optional.child).pointer.child;
    var fonts = try FontSystem.init(a, std.testing.io);
    defer fonts.deinit();
    const f = try Fixture.init();
    defer f.deinit();
    f.cx.text.setFontSystem(&fonts);
    var capture: Capture = .{};
    const view = try f.mount(&capture);
    const list = try ui.box(f.cx, S.list(), .{});
    const host = try Host.View.mount(f.cx, f.scope, list, .{ .context = &capture, .collapse = Capture.collapse, .search_changed = f.cx.on(Capture, &capture, Capture.changed), .bridge = .{} });
    host.empty.setDisplay(.none);
    try f.root.appendChild(a, host.root);
    f.settle();
    const title = view.title.getText().?;
    const host_title = host.title.getText().?;
    try std.testing.expectEqual(@as(f32, 13), title.font_size);
    try std.testing.expectEqual(@as(u16, 700), title.font_weight);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0 / 13.0), title.line_height, 0.001);
    try std.testing.expectEqual(host_title.font_size, title.font_size);
    try std.testing.expectEqual(host_title.font_weight, title.font_weight);
    try std.testing.expectEqual(host_title.font_family, title.font_family);
    try std.testing.expectApproxEqAbs(host.title.globalRect().w, view.title.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(host.title.globalRect().h, view.title.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(host.header.globalRect().h, view.root.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 24), view.root.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 17), view.icon.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 17), view.icon.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 6), view.header.style.gap, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 24), view.search_button.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 24), view.create_button.globalRect().w, 0.01);
    try std.testing.expect(view.search_button.globalRect().x < view.create_button.globalRect().x);
    try std.testing.expect(view.search_input.node.style.display == .none);
    try std.testing.expectEqualStrings("shared.search.toggle", view.search_button.meta.ownership.meta.test_id.?);
    f.click(view.create_button);
    f.settle();
    try std.testing.expectEqual(@as(usize, 1), capture.creates);
}

test "sidebar shared header search expands for 200ms and fills resized rails while retaining create" {
    const f = try Fixture.init();
    defer f.deinit();
    var capture: Capture = .{};
    const view = try f.mount(&capture);
    f.settle();
    const input_id = view.search_input.node.id;
    const button_x = view.search_button.globalRect().x;
    f.click(view.search_button);
    try std.testing.expect(view.expanded);
    try std.testing.expect(view.title.style.display == .none);
    try std.testing.expect(view.icon.style.display == .flex);
    try std.testing.expectEqual(view.search_input.input_container, f.cx.focus_manager.getFocused().?);
    const start = view.start_ms;
    f.tick(64);
    const progress: f32 = @floatCast((f.cx.frame_time_ms - start) / 200.0);
    const target = view.header.globalRect().w - 17 - view.create_slot.globalRect().w - 2 * view.header.style.gap;
    const expected = 24 + (target - 24) * (1 - (1 - progress) * (1 - progress));
    try std.testing.expect(view.animating);
    try std.testing.expectApproxEqAbs(expected, view.search_box.globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 30), view.search_box.globalRect().h, 0.01);
    f.tick(136);
    try std.testing.expect(!view.animating);
    try std.testing.expectApproxEqAbs(button_x, view.search_button.globalRect().x, 0.1);
    for ([_]f32{ 220, 320, 480, 238 }) |width| {
        view.setQuery("中");
        f.column.setStyle(a, .width, .{ .px = width });
        f.settle();
        const search = view.search_box.globalRect();
        const header = view.header.globalRect();
        const create = view.create_button.globalRect();
        try std.testing.expectApproxEqAbs(header.x + 17 + 6, search.x, 0.1);
        try std.testing.expectApproxEqAbs(create.x - 6, search.x + search.w, 0.1);
        try std.testing.expectApproxEqAbs(header.x + header.w, create.x + create.w, 0.1);
        try std.testing.expectEqual(input_id, view.search_input.node.id);
        try std.testing.expectEqual(view.search_input.input_container, f.cx.focus_manager.getFocused().?);
    }
    try std.testing.expectEqual(@as(usize, 0), capture.changes);
    f.click(view.create_button);
    f.settle();
    try std.testing.expectEqual(@as(usize, 1), capture.creates);
}

test "sidebar shared header native IME filters committed text and clear close restore focus" {
    const f = try Fixture.init();
    defer f.deinit();
    var capture: Capture = .{};
    const value = try f.scope.createText("", .{});
    const view = try Header.View.mount(f.cx, f.scope, .{ .icon = ui.icons.get("file-text").?, .title = "Note", .value = value, .on_search_changed = f.cx.on(Capture, &capture, Capture.changed) });
    try f.column.appendChild(a, view.root);
    f.settle();
    try std.testing.expectEqual(value, view.query);
    f.click(view.search_button);
    f.settle();
    f.cx.handleImePreedit("zhong", 5);
    f.settle();
    try std.testing.expectEqualStrings("", value.peek());
    try std.testing.expectEqual(@as(usize, 0), capture.changes);
    try std.testing.expect(view.search_input.state.imeIsComposing());
    try std.testing.expectEqualStrings("zhong", view.search_input.state.preeditText());
    try std.testing.expect(view.search_input.input_container.behavior.interaction.text_input_client != null);
    f.cx.handleImeCommit("中");
    f.settle();
    try std.testing.expectEqualStrings("中", value.peek());
    try std.testing.expectEqual(@as(usize, 1), capture.changes);
    try std.testing.expectEqualStrings("中", capture.value[0..capture.value_len]);
    try std.testing.expect(view.search_clear.style.display == .flex);
    f.click(view.search_clear);
    f.settle();
    try std.testing.expectEqualStrings("", value.peek());
    try std.testing.expectEqual(@as(usize, 2), capture.changes);
    try std.testing.expect(view.expanded);
    try std.testing.expect(view.search_clear.style.display == .none);
    try std.testing.expectEqual(view.search_input.input_container, f.cx.focus_manager.getFocused().?);
    f.cx.handleTextInput("文档");
    f.settle();
    try std.testing.expectEqual(@as(usize, 3), capture.changes);
    f.click(view.search_button);
    try std.testing.expect(!view.expanded);
    try std.testing.expectEqualStrings("", value.peek());
    try std.testing.expectEqual(@as(usize, 4), capture.changes);
    try std.testing.expectEqualStrings("", capture.value[0..capture.value_len]);
    try std.testing.expectEqual(view.search_button, f.cx.focus_manager.getFocused().?);
    f.tick(200);
    try std.testing.expect(!view.animating);
    try std.testing.expect(view.title.style.display == .flex);
    try std.testing.expect(view.search_input.node.style.display == .none);
    try std.testing.expectApproxEqAbs(@as(f32, 24), view.search_box.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 24), view.search_box.globalRect().h, 0.01);
    try std.testing.expectEqual(ui.Color.TRANSPARENT, view.search_box.getBackground());
}

test "sidebar shared header programmatic close preserves focus already moved to another pane" {
    const f = try Fixture.init();
    defer f.deinit();
    var capture: Capture = .{};
    const view = try f.mount(&capture);
    const external_value = try f.scope.createText("", .{});
    const external = try ui.widgets.Input(.{ .value = external_value }).mountResult(f.scope, f.cx);
    try f.root.appendChild(a, external.node);
    f.settle();
    view.setExpanded(true);
    f.settle();
    view.setQuery("old pane query");
    f.cx.setFocus(external.input_container);
    view.setExpanded(false);
    try std.testing.expectEqual(external.input_container, f.cx.focus_manager.getFocused().?);
    try std.testing.expectEqualStrings("", view.query.peek());
    try std.testing.expectEqual(@as(usize, 1), capture.changes);
    f.tick(200);
    try std.testing.expectEqual(external.input_container, f.cx.focus_manager.getFocused().?);
    f.cx.handleTextInput("新页面");
    f.settle();
    try std.testing.expectEqualStrings("新页面", external_value.peek());
    try std.testing.expectEqualStrings("", view.query.peek());

    // A programmatic close while the input itself owns focus still returns
    // focus to the remaining search action, just like an explicit click.
    view.setExpanded(true);
    f.settle();
    try std.testing.expectEqual(view.search_input.input_container, f.cx.focus_manager.getFocused().?);
    view.setExpanded(false);
    try std.testing.expectEqual(view.search_button, f.cx.focus_manager.getFocused().?);
}

test "sidebar shared header retained widgets follow host theme hover and focus recipes" {
    const previous = T.currentName();
    defer T.select(previous);
    const f = try Fixture.init();
    defer f.deinit();
    var capture: Capture = .{};
    const view = try f.mount(&capture);
    const list = try ui.box(f.cx, S.list(), .{});
    const host = try Host.View.mount(f.cx, f.scope, list, .{ .context = &capture, .collapse = Capture.collapse, .search_changed = f.cx.on(Capture, &capture, Capture.changed), .bridge = .{} });
    host.empty.setDisplay(.none);
    try f.root.appendChild(a, host.root);
    view.setExpanded(true);
    f.settle();
    for ([_]T.Name{ .dark, .light, .sauber }) |theme| {
        T.select(theme);
        f.cx.setTheme(T.widgetTheme(theme));
        f.settle();
        try std.testing.expectEqual(T.current().fg_1, view.title.getText().?.color);
        // The host's retained ink remapper also handles aliases between a
        // palette's accent and accent_ink. Keep the same resulting role.
        try std.testing.expectEqual(host.header_leading.children.items[0].getIcon().?.tint, view.icon.getIcon().?.tint);
        try std.testing.expectEqual(T.current().fg_2, view.tint.peek().?);
        try std.testing.expectEqual(T.states().hover, view.hover.peek().?.background.?);
        try std.testing.expect(f.cx.isFocused(view.search_input.input_container));
        const well = view.search_box;
        const paint = search_glass.style(15, true);
        try std.testing.expectEqual(paint.background.?, well.getBackground());
        try std.testing.expectEqual(paint.border.?, well.style.border);
        try std.testing.expectEqual(paint.glass.?, well.style.glass_params().?);
        try std.testing.expectEqual(T.current().fg_2, view.search_input.state.placeholder_color.?);
        const ring = view.search_button.meta.per_frame.hooks.slots.focus_ring_anim.?;
        const state: *ui.hooks.FocusRingAnimState = @ptrCast(@alignCast(ring));
        const host_ring = host.search_button.meta.per_frame.hooks.slots.focus_ring_anim.?;
        const host_state: *ui.hooks.FocusRingAnimState = @ptrCast(@alignCast(host_ring));
        try std.testing.expectEqual(host_state.focus_width, state.focus_width);
        try std.testing.expectEqual(host_state.focus_offset, state.focus_offset);
        try std.testing.expectEqual(host_state.focus_color, state.focus_color);
    }
}
