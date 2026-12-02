const std = @import("std");
const ui = @import("ui");
const a = std.testing.allocator;

const Fixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    input: ui.widgets.input.TextareaResult,

    fn init(projected: bool) !Fixture {
        const cx = try ui.Cx.init(a, std.testing.io);
        errdefer cx.deinit();
        const scope = try ui.Scope.init(a, null, cx.owner);
        errdefer scope.dispose();
        cx.setViewport(430, 280);
        try cx.setTestFrameStep(16);
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(a);
        for (0..60) |_| {
            for (0..8) |_| try source.appendSlice(a, "comput058,1,72,2026-12-02T15:38:22,BENCHMARK_RESIDUAL_ERROR,中文🙂e\u{301}👩‍💻,");
            try source.append(a, '\n');
        }
        const input = try ui.widgets.Textarea(.{
            .value = try scope.createText(source.items, .{}),
            .width = 400,
            .rows = 8,
            .borderless = true,
            .live_markdown = @as(?ui.widgets.markdown.MarkdownOptions, if (projected) .{} else null),
            .projection = @as(?ui.widgets.input.TextareaState.Projection, if (projected) .{ .context = cx, .project = project } else null),
        }).mountResult(scope, cx);
        try cx.root.?.appendChild(a, input.wrapper);
        input.state.content_gutter_right = 14;
        const list = input.state.vl_state.?;
        var padding = list.container_node.style.padding;
        padding.right += 14;
        list.container_node.setStyle(a, .padding, padding);
        // Exercise a real overwide native run as well as ordinary wrapping.
        input.state.wrap_map.setEnabled(false, input.state.doc);
        input.state.dirty = true;
        return .{ .cx = cx, .scope = scope, .input = input };
    }

    fn project(_: *anyopaque, alloc: std.mem.Allocator, line: ui.widgets.input.TextareaState.Projection.Line) !?ui.widgets.markdown.LiveLine {
        return .{ .text = line.raw, .spans = if (line.raw.len == 0) &.{} else try alloc.dupe(ui.types.TextSpan, &.{.{ .start = 0, .end = @intCast(line.raw.len), .use_monospace_font = true }}), .edits = &.{}, .font_size = line.options.base_font_size };
    }

    fn settle(self: Fixture) void {
        self.input.input.markRenderDirty();
        for (0..4) |_| {
            self.cx.advanceFrameClock();
            self.cx.layout();
            _ = self.cx.render();
        }
    }

    fn deinit(self: Fixture) void {
        self.scope.dispose();
        self.cx.deinit();
    }

    fn expectTextClip(self: Fixture) !void {
        const list = self.input.state.vl_state.?;
        const content = list.content_node.globalRect();
        const field = self.input.input.globalRect();
        const limit = field.x + field.w - self.input.state.padding_h - 14;
        try std.testing.expectApproxEqAbs(limit, content.x + content.w, 0.1);
        var text_count: usize = 0;
        for (self.cx.display_list.items.items) |item| switch (item) {
            .text_run => |text| {
                if (!std.mem.startsWith(u8, text.content, "comput058")) continue;
                text_count += 1;
                var clip_id = text.header.clip_id;
                var found = false;
                while (clip_id < self.cx.property_tree.clips.items.len) {
                    const clip = self.cx.property_tree.clips.items[clip_id];
                    if (clip.node_id == list.content_node.id) {
                        found = true;
                        try std.testing.expect(clip.world_aabb.x + clip.world_aabb.w <= limit + 0.1);
                        break;
                    }
                    clip_id = clip.parent;
                }
                try std.testing.expect(found);
            },
            else => {},
        };
        try std.testing.expect(text_count > 0);
    }
};

test "notes scrollbar gutter clips actual raw and projected text paint before the thumb channel" {
    for ([_]bool{ false, true }) |projected| {
        const f = try Fixture.init(projected);
        defer f.deinit();
        const FontSystem = @typeInfo(@typeInfo(@TypeOf(f.cx.text.font_system)).optional.child).pointer.child;
        var fonts = try FontSystem.init(a, std.testing.io);
        defer fonts.deinit();
        f.cx.text.setFontSystem(&fonts);
        defer f.cx.text.clearFontSystem();
        f.settle();
        try f.expectTextClip();
        f.cx.setFocus(f.input.input);
        f.input.state.cursor.anchor = 0;
        f.input.state.cursor.offset = f.input.state.doc.getLineEnd(0);
        f.input.state.dirty = true;
        f.settle();
        const selection = f.input.state.selection_node.?.globalRect();
        try std.testing.expect(selection.w > 0);
        try std.testing.expect(selection.x + selection.w <= f.input.state.vl_state.?.content_node.globalRect().x + f.input.state.input_inner_w + 0.1);
        try std.testing.expectEqual(@as(f32, 0), f.input.state.cursor_node.?.globalRect().w);
        f.input.state.wrap_map.setEnabled(true, f.input.state.doc);
        f.input.state.cursor.anchor = null;
        f.input.state.cursor.offset = 0;
        f.input.state.dirty = true;
        f.settle();
        try f.expectTextClip();
        const list = f.input.state.vl_state.?;
        if (projected) {
            var checked: usize = 0;
            for (list.pool_bindings) |binding| {
                const row = binding orelse continue;
                const info = f.input.state.wrap_map.displayLineInfo(@intCast(row), f.input.state.doc);
                const start = f.input.state.doc.getLineStart(info.buffer_line) + info.byte_start;
                const end = f.input.state.doc.getLineStart(info.buffer_line) + info.byte_end;
                try std.testing.expect(@import("note_inline_geometry").text_coordinates.isGraphemeBoundary(f.input.state.getText(), start));
                try std.testing.expect(@import("note_inline_geometry").text_coordinates.isGraphemeBoundary(f.input.state.getText(), end));
                const shaped = try f.cx.text.visualLine(.{ .text = f.input.state.getText()[start..end], .font_family = "system", .font_size = f.input.state.markdown.?.options.base_font_size, .use_monospace = true });
                try std.testing.expect(shaped.width <= f.input.state.input_inner_w + 0.1);
                checked += 1;
            }
            try std.testing.expect(checked > 0);
        }
        try std.testing.expect(list.scroll_state.maxScrollY() > 0);
        // A visible thumb is an unclipped sibling of the text content.
        list.scroll_state.scrollbar_fade.onActivity();
        f.settle();
        const bars = list.container_node.children.items;
        const thumb = bars[1];
        try std.testing.expect(thumb.globalRect().w > 0);
        try std.testing.expect(thumb.globalRect().x > list.content_node.globalRect().x + list.content_node.globalRect().w);
        // Resize and row recycling must not drop the clip.
        f.input.wrapper.setStyleInline(a, .{ .width = .{ .px = 260 } });
        f.input.input.setStyleInline(a, .{ .width = .{ .px = 260 } });
        f.settle();
        try f.expectTextClip();
    }
}

test "notes scrollbar gutter leaves ordinary textarea content overflow unchanged" {
    const f = try Fixture.init(false);
    defer f.deinit();
    f.settle();
    try std.testing.expect(f.input.state.vl_state.?.content_node.style.overflow_hidden);
    f.input.state.content_gutter_right = 0;
    f.settle();
    try std.testing.expect(!f.input.state.vl_state.?.content_node.style.overflow_hidden);
}
