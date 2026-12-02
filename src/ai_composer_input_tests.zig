const std = @import("std");
const ui = @import("ui");
const S = @import("ui/ai_assistant_styles.zig");
const theme = @import("ui/app_theme.zig");
const a = std.testing.allocator;

const Fixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    input: ui.widgets.input.TextareaResult,
    value: *ui.Signal([]const u8),
    disabled: *ui.Signal(bool),
    error_message: *ui.Signal([]const u8),
    outside: *ui.Node,
    submissions: usize = 0,
    alternates: usize = 0,

    fn init(self: *Fixture, borderless: bool) !void {
        const cx = try ui.Cx.init(a, std.testing.io);
        const scope = try ui.Scope.init(a, null, cx.owner);
        cx.setViewport(800, 400);
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
        const composer = try ui.box(cx, S.composer(cx.tokens), .{});
        composer.setStyleInline(a, .{ .width = .{ .px = 600 } });
        try cx.root.?.appendChild(a, composer);
        const value = try scope.createText("", .{});
        const disabled = try scope.createSignal(bool, false);
        const error_message = try scope.createText("", .{});
        const input = try ui.widgets.Textarea(.{ .rows = 2, .value = value, .disabled = disabled, .error_msg = error_message, .placeholder = "继续提问", .borderless = borderless }).mountResult(scope, cx);
        if (borderless) {
            input.wrapper.setStyleInline(a, S.input());
            input.input.setStyleInline(a, S.input());
        }
        try composer.appendChild(a, input.wrapper);
        const outside = try ui.widgets.Button(.{ .label = "外部控件" }).mount(scope, cx);
        try cx.root.?.appendChild(a, outside);
        self.* = .{ .cx = cx, .scope = scope, .input = input, .value = value, .disabled = disabled, .error_message = error_message, .outside = outside };
        input.input.behavior.events.capture_context = self;
        input.input.behavior.events.on_event_capture = composerKey;
        self.settle();
    }
    fn composerKey(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Fixture = @ptrCast(@alignCast(raw orelse return .ignored));
        if (event != .key_down) return .ignored;
        const key = event.key_down;
        const keys = @import("ui/ai_composer_keys.zig");
        if (keys.handleNavigation(key, self.input.state)) return .stop;
        if (key.key == .@"return") {
            switch (keys.handleReturn(key, self.input.state)) {
                .composing => return .ignored,
                .newline => {},
                .submit => self.submissions += 1,
                .alternate => self.alternates += 1,
            }
            return .stop;
        }
        return .ignored;
    }
    fn deinit(self: *Fixture) void {
        self.cx.clearFocus();
        self.scope.dispose();
        self.cx.deinit();
    }
    fn settle(self: *Fixture) void {
        self.cx.setTestFrameStep(16) catch unreachable;
        for (0..4) |_| {
            self.cx.advanceFrameClock();
            self.cx.layout();
            _ = self.cx.render();
        }
    }
    fn expectBorderless(self: *Fixture) !void {
        try std.testing.expectEqual(@as(f32, 0), self.input.input.style.border.width);
        try std.testing.expect(ui.Color.eql(ui.Color.TRANSPARENT, self.input.input.getBackground()));
        try std.testing.expect(self.input.input.style.outline() == null);
        try std.testing.expect(self.input.input.parent.?.style.outline() == null);
        try std.testing.expect(self.input.state.focus_ring_host == null);
    }
};

test "AI composer borderless Textarea preserves exact transparent Figma field through hover focus and blur" {
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    try std.testing.expectEqual(@as(f32, 572), f.input.input.globalRect().w);
    try std.testing.expectEqual(@as(f32, 46), f.input.input.globalRect().h);
    try f.expectBorderless();
    f.input.state.hover_signal.?.set(true);
    f.settle();
    try f.expectBorderless();
    f.cx.setFocus(f.input.input);
    f.settle();
    try std.testing.expect(f.input.state.focused);
    try std.testing.expect(f.cx.focus_manager.current_focus == f.input.input);
    try f.expectBorderless();
    f.cx.setFocus(f.outside);
    f.settle();
    try std.testing.expect(!f.input.state.focused);
    try f.expectBorderless();
    f.input.state.hover_signal.?.set(false);
    f.settle();
    try f.expectBorderless();
}

test "AI composer borderless Textarea retains native text IME caret and keyboard behavior" {
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.cx.setFocus(f.input.input);
    f.cx.handleTextInput("hello ");
    f.cx.handleImePreedit("nihao", 5);
    f.settle();
    try std.testing.expectEqualStrings("hello ", f.value.peek());
    try std.testing.expect(f.input.state.imeIsComposing());
    try std.testing.expectEqualStrings("nihao", f.input.state.preeditText());
    try std.testing.expect(f.input.input.behavior.interaction.text_input_client != null);
    try std.testing.expect(f.input.state.cursor_node != null);
    try f.expectBorderless();
    f.cx.handleImeCommit("你好");
    f.settle();
    try std.testing.expectEqualStrings("hello 你好", f.value.peek());
    f.cx.handleKeyDown(.left, .{});
    f.cx.handleTextInput("中");
    f.settle();
    try std.testing.expectEqualStrings("hello 你中好", f.value.peek());
    try std.testing.expect(f.input.input.behavior.interaction.a11y.?.editable_text != null);
    try f.expectBorderless();
}

test "AI composer borderless Textarea stays unframed across dynamic disabled error and global theme" {
    const previous = theme.currentName();
    defer theme.select(previous);
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.cx.setFocus(f.input.input);
    f.cx.handleImePreedit("ni", 2);
    f.disabled.set(true);
    f.settle();
    try std.testing.expect(!f.input.state.focused);
    try std.testing.expect(!f.input.state.imeIsComposing());
    try std.testing.expect(!f.input.input.behavior.interaction.focusable);
    try f.expectBorderless();
    f.error_message.set("请求失败");
    f.settle();
    try std.testing.expect(f.input.input.behavior.interaction.a11y.?.invalid);
    try f.expectBorderless();
    f.disabled.set(false);
    f.cx.setFocus(f.input.input);
    theme.select(.light);
    f.cx.setTheme(theme.widgetTheme(.light));
    f.settle();
    try f.expectBorderless();
    f.error_message.set("");
    f.cx.setFocus(f.outside);
    f.settle();
    try f.expectBorderless();
}

test "AI composer borderless prop defaults to existing normal and focused Textarea borders" {
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const input = try ui.widgets.Textarea(.{ .rows = 2 }).mountResult(scope, cx);
    try cx.root.?.appendChild(a, input.wrapper);
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqual(@as(f32, 1), input.input.style.border.width);
    try std.testing.expect(input.state.focus_ring_host != null);
    cx.setFocus(input.input);
    try std.testing.expect(input.state.focused);
    try std.testing.expectEqual(@as(f32, 1.5), input.input.style.border.width);
    cx.clearFocus();
    try std.testing.expectEqual(@as(f32, 1), input.input.style.border.width);
}

test "AI composer grows by wrapped display rows, caps five lines and preserves IME and compact approval" {
    const sizing = @import("ui/ai_composer_sizing.zig");
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    sizing.configure(f.input);
    f.value.set("一\n二\n三\n四\n五\n六\n七\n八");
    f.settle();
    const composer = f.input.wrapper.parent.?;
    try std.testing.expect(sizing.update(f.cx, f.input, composer, false, 0));
    f.settle();
    try std.testing.expectApproxEqAbs(@as(f32, 106), f.input.input.globalRect().h, 0.01);
    try std.testing.expectEqualStrings("一\n二\n三\n四\n五\n六\n七\n八", f.value.peek());
    f.cx.setFocus(f.input.input);
    f.cx.handleImePreedit("nihao", 5);
    f.settle();
    try std.testing.expect(f.input.state.imeIsComposing());
    try std.testing.expect(sizing.update(f.cx, f.input, composer, true, 0));
    f.settle();
    try std.testing.expectApproxEqAbs(@as(f32, 46), f.input.input.globalRect().h, 0.01);
    try std.testing.expect(f.input.state.imeIsComposing());
    f.cx.handleImeCommit("你好");
    f.settle();
    try std.testing.expect(std.mem.endsWith(u8, f.value.peek(), "你好"));
    f.value.set("短问题");
    f.settle();
    _ = sizing.update(f.cx, f.input, composer, false, 0);
    f.settle();
    try std.testing.expectApproxEqAbs(@as(f32, 46), f.input.input.globalRect().h, 0.01);
    try std.testing.expectEqual(@as(f32, 12), f.input.state.font_size);
}

test "AI composer empty states mount real shortcuts and configuration actions without dispatch" {
    const Empty = @import("ui/ai_empty_view.zig");
    const Actions = struct {
        clicks: usize = 0,
        fn click(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.clicks += 1;
        }
    };
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    var actions: Actions = .{};
    const hooks: Empty.Actions = .{ .context = &actions, .summarize = Actions.click, .logs = Actions.click, .settings = Actions.click, .ollama = Actions.click };
    const configured = try Empty.mount(f.cx, f.scope, .ready, hooks);
    configured.setStyleInline(a, .{ .width = .{ .px = 560 } });
    try f.cx.root.?.appendChild(a, configured);
    const unconfigured = try Empty.mount(f.cx, f.scope, .setup, hooks);
    unconfigured.setStyleInline(a, .{ .width = .{ .px = 560 } });
    try f.cx.root.?.appendChild(a, unconfigured);
    const loading = try Empty.mount(f.cx, f.scope, .loading, hooks);
    try std.testing.expectEqualStrings("ai.empty.loading", loading.meta.ownership.meta.test_id.?);
    try std.testing.expectEqual(@as(usize, 2), loading.children.items.len);
    try f.cx.root.?.appendChild(a, loading);
    f.settle();
    try std.testing.expectEqual(@as(usize, 0), actions.clicks);
    const settings = unconfigured.children.items[3];
    try std.testing.expect(settings.globalRect().w > 80);
    try std.testing.expectApproxEqAbs(@as(f32, 34.5), settings.globalRect().h, 0.01);
    f.cx.setFocus(settings);
    f.cx.handleKeyDown(.@"return", .{});
    f.settle();
    try std.testing.expectEqual(@as(usize, 1), actions.clicks);
}

test "multiline input uses the same typography for painted rows caret wrapping and scrolling" {
    for ([_]bool{ false, true }) |borderless| {
        var f: Fixture = undefined;
        try f.init(borderless);
        defer f.deinit();
        // Reproduce a form supplying a different inherited font from the editor.
        f.input.input.setStyleInline(a, .{ .font_size = 28, .font_weight = 700 });
        f.input.state.font_size = 17;
        f.input.state.font_weight = 600;
        f.input.state.line_height = 25;
        f.input.state.char_width = 10;
        f.value.set("Wi中😀 abcdefghijklmnopqrstuvwxyz\nsecond line\nthird line");
        f.cx.setFocus(f.input.input);
        f.settle();
        const state = f.input.state;
        try std.testing.expectEqual(@as(f32, 17), state.wrap_map.font_size);
        try std.testing.expectEqual(@as(u16, 600), state.wrap_map.font_weight);
        try std.testing.expectEqual(@as(f32, 25), state.vl_state.?.props.item_height);
        var count: usize = 0;
        for (state.vl_state.?.pool_nodes) |row| {
            const text = row.getText() orelse continue;
            try std.testing.expectEqual(@as(f32, 17), row.resolveTextFontSize().?);
            try std.testing.expectEqual(@as(u16, 600), row.resolveTextFontWeight().?);
            try std.testing.expectApproxEqAbs(@as(f32, 25.0 / 17.0), text.line_height, 0.001);
            count += 1;
        }
        try std.testing.expect(count > 0);
        try std.testing.expectApproxEqAbs(@as(f32, 23), state.cursor_node.?.globalRect().h, 0.01);
        // A parent style change must not silently change the row's font.
        f.input.input.setStyleInline(a, .{ .font_size = 32, .font_weight = 300 });
        f.settle();
        for (state.vl_state.?.pool_nodes) |row| {
            if (row.getText() == null) continue;
            try std.testing.expectEqual(@as(f32, 17), row.resolveTextFontSize().?);
            try std.testing.expectEqual(@as(u16, 600), row.resolveTextFontWeight().?);
        }
    }
}

test "AI composer Shift Return inserts a newline while Return submits and queue shortcuts remain separate" {
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.cx.setFocus(f.input.input);
    f.cx.handleTextInput("first");
    f.cx.handleKeyDown(.@"return", .{ .shift = true });
    f.cx.handleTextInput("第二行");
    f.settle();
    try std.testing.expectEqualStrings("first\n第二行", f.value.peek());
    try std.testing.expectEqual(@as(usize, 0), f.submissions);
    f.cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqual(@as(usize, 1), f.submissions);
    try std.testing.expectEqualStrings("first\n第二行", f.value.peek());
    f.cx.handleKeyDown(.@"return", .{ .super = true, .shift = true });
    f.cx.handleKeyDown(.@"return", .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 2), f.alternates);
    f.cx.handleKeyDown(.@"return", .{ .super = true });
    try std.testing.expectEqualStrings("first\n第二行\n", f.value.peek());
    f.cx.handleImePreedit("zhong", 5);
    f.cx.handleKeyDown(.@"return", .{ .shift = true });
    try std.testing.expectEqual(@as(usize, 1), f.submissions);
    f.cx.handleImeCommit("中");
    f.settle();
    try std.testing.expect(std.mem.endsWith(u8, f.value.peek(), "中"));
}

test "AI composer Control navigation preserves draft, selection semantics and IME composition" {
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    const segment = "中间有一段自动换行的文字，光标可以跳到这段文字的开头和结尾。";
    const text = "前文\n" ++ segment ++ segment ++ segment ++ "结束\n尾行";
    const line_start = "前文\n".len;
    const line_end = text.len - "\n尾行".len;
    const state = f.input.state;
    f.cx.setFocus(f.input.input);
    f.cx.handleTextInput(text);
    f.settle();
    try std.testing.expect(state.wrap_map.displayLineCount() > 3);
    _ = state.setAccessibilitySelection(line_end - "结束".len, line_end - "结束".len);

    f.cx.handleKeyDown(.a, .{ .ctrl = true });
    try std.testing.expectEqual(line_start, state.cursor.offset);
    try std.testing.expect(!state.cursor.hasSelection());
    f.cx.handleKeyDown(.e, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(line_end, state.cursor.offset);
    try std.testing.expectEqual(@as(?usize, line_start), state.cursor.anchor);
    f.cx.handleKeyDown(.e, .{ .ctrl = true });
    try std.testing.expect(!state.cursor.hasSelection());
    f.cx.handleKeyDown(.b, .{ .ctrl = true });
    try std.testing.expectEqual(line_end - "束".len, state.cursor.offset);
    f.cx.handleKeyDown(.f, .{ .ctrl = true });
    try std.testing.expectEqual(line_end, state.cursor.offset);
    f.cx.handleKeyDown(.n, .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 2), state.doc.offsetToLineCol(state.cursor.offset).line);
    f.cx.handleKeyDown(.p, .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 1), state.doc.offsetToLineCol(state.cursor.offset).line);
    try std.testing.expectEqualStrings(text, f.value.peek());

    f.cx.handleKeyDown(.a, .{ .super = true });
    try std.testing.expectEqualStrings(text, state.getSelectedText().?);
    f.cx.handleImePreedit("nihao", 5);
    f.cx.handleKeyDown(.a, .{ .ctrl = true });
    f.cx.handleKeyDown(.e, .{ .ctrl = true });
    try std.testing.expect(state.imeIsComposing());
    try std.testing.expectEqualStrings("nihao", state.preeditText());
    try std.testing.expectEqualStrings(text, f.value.peek());
}

test "AI composer skill picker ignores stale rows after a draft edit or caret move" {
    const Picker = @import("ui/ai_skill_picker.zig");
    const Skills = @import("config/ai_extensions.zig").Skill;
    const Probe = struct {
        changes: usize = 0,
        fn changed(self: *@This(), _: []const u8) void {
            self.changes += 1;
        }
    };
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    var probe: Probe = .{};
    const picker = try Picker.View.mount(f.cx, f.scope, f.cx.root.?, f.input, f.cx.on(Probe, &probe, Probe.changed));
    try f.cx.root.?.appendChild(a, picker.popup.wrapper);
    const skills = [_]Skills{.{ .id = "sample", .revision = "1", .name = "sample", .description = "" }};
    f.cx.setFocus(f.input.input);
    f.cx.handleTextInput("/skill");
    try picker.refresh(1, 1, &skills, null);
    try std.testing.expect(picker.popup.open.?.peek());
    const enter: ui.events.KeyEvent = .{ .key = .@"return" };
    f.cx.handleTextInput(" unrelated");
    try std.testing.expect(!picker.handleKey(enter));
    try std.testing.expectEqualStrings("/skill unrelated", f.value.peek());
    try std.testing.expectEqual(@as(usize, 0), probe.changes);

    f.value.set("/skill\nexisting task");
    _ = f.input.state.setAccessibilitySelection(6, 6);
    try picker.refresh(1, 1, &skills, null);
    try std.testing.expect(picker.popup.open.?.peek());
    const end: u32 = @intCast(f.input.state.getText().len);
    _ = f.input.state.setAccessibilitySelection(end, end);
    try std.testing.expect(!picker.handleKey(enter));
    try std.testing.expectEqualStrings("/skill\nexisting task", f.value.peek());
    _ = f.input.state.setAccessibilitySelection(6, 6);
    try std.testing.expect(picker.handleKey(enter));
    try std.testing.expectEqualStrings("/skill sample\nexisting task", f.value.peek());
    try std.testing.expectEqual(@as(usize, 1), probe.changes);
}

test "AI composer slash shortcuts select a local control without sending or clearing the rest of the draft" {
    const Picker = @import("ui/ai_skill_picker.zig");
    const Probe = struct {
        gesture: ?Picker.Shortcut = null,
        valid: bool = true,
        fn changed(_: *@This(), _: []const u8) void {}
        fn available(raw: *anyopaque, owner: u64, cmd: Picker.Shortcut) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.valid and owner == 1 and cmd == .model;
        }
        fn open(raw: *anyopaque, owner: u64, cmd: Picker.Shortcut) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (available(raw, owner, cmd)) self.gesture = cmd;
        }
    };
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    var probe: Probe = .{};
    const picker = try Picker.View.mount(f.cx, f.scope, f.cx.root.?, f.input, f.cx.on(Probe, &probe, Probe.changed));
    picker.actions = .{ .context = &probe, .available = Probe.available, .open = Probe.open };
    try f.cx.root.?.appendChild(a, picker.popup.wrapper);
    f.cx.setFocus(f.input.input);
    f.value.set("/mod\n保留草稿");
    _ = f.input.state.setAccessibilitySelection(4, 4);
    try picker.refresh(1, 1, &.{}, null);
    try std.testing.expect(picker.popup.open.?.peek());
    const enter: ui.events.KeyEvent = .{ .key = .@"return" };
    // A permission/lease change between opening and choosing can't dispatch.
    probe.valid = false;
    try std.testing.expect(picker.handleKey(enter));
    try std.testing.expectEqual(null, probe.gesture);
    try std.testing.expectEqualStrings("/mod\n保留草稿", f.value.peek());
    probe.valid = true;
    try std.testing.expect(picker.handleKey(enter));
    try std.testing.expectEqual(Picker.Shortcut.model, probe.gesture.?);
    try std.testing.expectEqualStrings("保留草稿", f.value.peek());
    try std.testing.expect(!picker.popup.open.?.peek());
    try std.testing.expect(!Picker.isIncomplete("/usr/bin/env"));
    try std.testing.expect(Picker.isIncomplete("/model"));
    try std.testing.expect(!Picker.isIncomplete("/skill my-skill\n我的问题"));
}

test "AI composer target completion checks exact conversation, caret and editor revision before adding" {
    const TargetPicker = @import("ui/ai_target_bar.zig");
    const Probe = struct {
        added: ?u64 = null,
        inserted: bool = false,
        fn add(raw: *anyopaque, _: TargetPicker.Kind, target: u64, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.added = target;
        }
        fn remove(_: *anyopaque, _: TargetPicker.Kind, _: u64) void {}
        fn insert(raw: *anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.inserted = std.mem.eql(u8, text, "@fixture ");
        }
        fn create(_: *anyopaque) void {}
    };
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    var probe: Probe = .{};
    const composer = f.input.wrapper.parent.?;
    composer.setStyleInline(a, .{ .position = .absolute, .inset = .{ .left = .{ .px = 26 }, .top = .{ .px = 250 } } });
    const picker = try TargetPicker.View.mount(f.cx, f.scope, composer, f.input, .{ .context = &probe, .add = Probe.add, .remove = Probe.remove, .insert = Probe.insert, .create_local = Probe.create });
    try picker.setCandidates(&.{.{ .id = 7, .kind = .session, .label = "fixture", .generation = 2 }});
    const owner: @import("host/identity.zig").SessionHandle = .{ .session_id = @fromBackingInt(@intCast(8)) };
    const enter: ui.events.KeyEvent = .{ .key = .@"return" };
    f.cx.setFocus(f.input.input);
    f.cx.handleTextInput("@fix");
    picker.setOwner(owner, 1);
    picker.openCompletion("fix");
    f.settle();
    try std.testing.expect(picker.popup.open.?.peek());
    picker.setOwner(owner, 2);
    try std.testing.expect(!picker.handleKey(enter));
    picker.openCompletion("fix");
    f.settle();
    f.cx.handleKeyDown(.left, .{});
    try std.testing.expect(!picker.handleKey(enter));
    f.cx.handleKeyDown(.right, .{});
    f.cx.handleTextInput("t");
    try std.testing.expect(!picker.handleKey(enter));
    try std.testing.expectEqual(null, probe.added);
    picker.openCompletion("fixt");
    f.settle();
    try std.testing.expect(picker.handleKey(enter));
    try std.testing.expectEqual(@as(?u64, 7), probe.added);
    try std.testing.expect(probe.inserted);
}

test "AI composer note reference command selects the correct same-title note and preserves the draft" {
    const Picker = @import("ui/ai_skill_picker.zig");
    const reference = @import("plugins/notes/reference.zig");
    const Probe = struct {
        loads: usize = 0,
        fn changed(_: *@This(), _: []const u8) void {}
        fn available(_: *anyopaque, _: u64, _: Picker.Shortcut) bool {
            return false;
        }
        fn open(_: *anyopaque, _: u64, _: Picker.Shortcut) void {
            unreachable;
        }
        fn notes(raw: *anyopaque, _: std.mem.Allocator) ![]const Picker.NoteChoice {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.loads += 1;
            return &.{
                .{ .key = .{ .library_id = .{ .bytes = @splat(1) }, .note_id = .{ .bytes = @splat(2) } }, .title = "配置", .path = "库 / 设备" },
                .{ .key = .{ .library_id = .{ .bytes = @splat(3) }, .note_id = .{ .bytes = @splat(4) } }, .title = "配置", .path = "库 / 集群" },
            };
        }
    };
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    var probe: Probe = .{};
    const picker = try Picker.View.mount(f.cx, f.scope, f.cx.root.?, f.input, f.cx.on(Probe, &probe, Probe.changed));
    picker.actions = .{ .context = &probe, .available = Probe.available, .open = Probe.open, .notes = Probe.notes };
    try f.cx.root.?.appendChild(a, picker.popup.wrapper);
    f.cx.setFocus(f.input.input);
    f.value.set("请阅读：\n/引用笔记\n总结这份配置");
    _ = f.input.state.setAccessibilitySelection("请阅读：\n/引用笔记".len, "请阅读：\n/引用笔记".len);
    try picker.refresh(1, 1, &.{}, null);
    try std.testing.expectEqual(@as(usize, 2), picker.rows.items.len);
    f.value.set("请阅读：\n/引用笔记 集群\n总结这份配置");
    _ = f.input.state.setAccessibilitySelection("请阅读：\n/引用笔记 集群".len, "请阅读：\n/引用笔记 集群".len);
    try picker.refresh(1, 1, &.{}, null);
    try std.testing.expectEqual(@as(usize, 1), probe.loads);
    try std.testing.expectEqual(@as(usize, 1), picker.rows.items.len);
    try std.testing.expect(picker.handleKey(.{ .key = .@"return" }));
    const chosen = try reference.markdown(a, "配置", .{ .library_id = .{ .bytes = @splat(3) }, .note_id = .{ .bytes = @splat(4) } });
    defer a.free(chosen);
    const draft = try std.fmt.allocPrint(a, "请阅读：\n{s}\n总结这份配置", .{chosen});
    defer a.free(draft);
    try std.testing.expectEqualStrings(draft, f.value.peek());
    try std.testing.expect(!Picker.isIncomplete(draft));
}
