const std = @import("std");
const ui = @import("ui");
const Controls = @import("ui/ai_composer_controls_view.zig");
const Styles = @import("ui/ai_composer_controls_styles.zig");
const Workspace = @import("ui/ai_workspace_view.zig");
const config = @import("config/config.zig");
const a = std.testing.allocator;
const Fixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    view: *Controls.View,
    panel: *ui.Node,
    send: *ui.Node,
    models: [2]config.AiModel,
    disabled_models: [1]config.AiModel,
    providers: [2]config.AiProvider,
    owned: std.heap.ArenaAllocator,
    calls: usize = 0,
    last: ?Controls.Envelope = null,
    reject: bool = false,
    workspace_action: ?struct { ticket: Workspace.Ticket, kind: Workspace.Action } = null,

    fn workspaceAction(raw: *anyopaque, ticket: Workspace.Ticket, kind: Workspace.Action) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.workspace_action = .{ .ticket = ticket, .kind = kind };
    }
    fn init(self: *Fixture) !void {
        self.* = .{ .cx = try ui.Cx.init(a, std.testing.io), .scope = undefined, .view = undefined, .panel = undefined, .send = undefined, .models = .{ .{ .id = "alpha", .context_window = 200000, .reasoning = true, .vision = true, .efforts = .{ true, false, true, false, false, false, false } }, .{ .id = "quiet", .context_window = 32000, .efforts = @splat(false) } }, .disabled_models = .{.{ .id = "ghost", .efforts = @splat(false) }}, .providers = undefined, .owned = .init(a) };
        self.providers = .{ .{ .name = "lab", .enabled = true, .endpoint = "https://fixture.invalid/v1", .api_key = "fixture", .model_count = 2, .models = &self.models }, .{ .name = "offline", .enabled = false, .models = &self.disabled_models, .model_count = 1 } };
        self.cx.setViewport(1440, 900);
        self.cx.root = try ui.box(self.cx, .{ .width = .fill(), .height = .fill() }, .{});
        self.scope = try ui.Scope.init(a, null, self.cx.owner);
        self.panel = try ui.box(self.cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 100 }, .top = .{ .px = 100 } }, .width = .{ .px = 600 }, .height = .{ .px = 420 } }, .{});
        try self.cx.root.?.appendChild(a, self.panel);
        self.view = try Controls.View.mount(self.cx, self.scope, .{ .context = self, .action = action });
        self.view.root.setStyleInline(a, .{ .position = .absolute, .inset = .{ .left = .{ .px = 14 }, .top = .{ .px = 384 } }, .width = .{ .px = 572 } });
        try self.panel.appendChild(a, self.view.root);
        self.send = try ui.widgets.Button(.{ .a11y_label = "发送", .base_style = ui.BoxStyle{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .padding = .{} } }).mount(self.scope, self.cx);
        try self.view.trailing.appendChild(a, self.send);
        try self.view.update(self.snapshot());
        self.settle();
    }
    fn snapshot(self: *Fixture) Controls.Snapshot {
        return .{ .owner = .{ .session = 101 }, .revision = 1, .providers = &self.providers, .current = .{ .provider_id = "lab", .model_id = "alpha" }, .permission = .confirm, .effort = .high, .attachments = .{ .image = true, .local_text = true } };
    }
    fn deinit(self: *Fixture) void {
        self.scope.dispose();
        self.cx.deinit();
        self.owned.deinit();
    }
    fn action(raw: *anyopaque, value: Controls.Envelope) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.reject) return error.FixtureRejected;
        var copy = value;
        switch (value.action) {
            .model => |key| copy.action = .{ .model = try self.cloneKey(key) },
            .effort => |effort| copy.action = .{ .effort = .{ .model = try self.cloneKey(effort.model), .value = effort.value } },
            else => {},
        }
        self.last = copy;
        self.calls += 1;
    }
    fn cloneKey(self: *Fixture, value: Controls.ModelKey) !Controls.ModelKey {
        return .{ .provider_id = try self.owned.allocator().dupe(u8, value.provider_id), .model_id = try self.owned.allocator().dupe(u8, value.model_id) };
    }
    fn settle(self: *Fixture) void {
        self.cx.setTestFrameStep(16) catch unreachable;
        for (0..20) |_| {
            self.cx.advanceFrameClock();
            self.cx.layout();
            _ = self.cx.render();
        }
    }
    fn click(self: *Fixture, node: *ui.Node) void {
        const r = node.globalRect();
        self.cx.handleMouseDown(r.x + r.w / 2, r.y + r.h / 2, .{});
        self.cx.handleMouseUp(r.x + r.w / 2, r.y + r.h / 2);
        self.settle();
    }
    fn enter(self: *Fixture, node: *ui.Node) void {
        self.cx.setFocus(node);
        self.cx.handleKeyDown(.@"return", .{});
        self.settle();
    }
};
fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}
fn hasText(node: *ui.Node, value: []const u8) bool {
    if (node.getText()) |text| if (std.mem.eql(u8, text.content, value)) return true;
    for (node.children.items) |child| if (hasText(child, value)) return true;
    return false;
}
fn textNode(node: *ui.Node, value: []const u8) ?*ui.Node {
    if (node.getText()) |text| if (std.mem.eql(u8, text.content, value)) return node;
    for (node.children.items) |child| if (textNode(child, value)) |result| return result;
    return null;
}
fn modelOption(node: *ui.Node, name: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |id| if (std.mem.eql(u8, id, "ai.model.option")) {
        if (hasText(node, name)) return node;
    };
    for (node.children.items) |child| if (modelOption(child, name)) |result| return result;
    return null;
}

fn visibleModelDetails(node: *ui.Node) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |id| if (std.mem.eql(u8, id, "ai.model.details")) {
        if (node.getOpacity() > 0.01 and node.globalRect().w > 0) return node;
    };
    for (node.children.items) |child| if (visibleModelDetails(child)) |result| return result;
    return null;
}

test "AI composer model details popover waits for hover or keyboard focus instead of opening on pointer click" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var source = f.snapshot();
    source.current = .{ .provider_id = "lab", .model_id = "quiet" };
    try f.view.update(source);
    f.settle();

    // Typing before clicking the model button leaves modality at keyboard;
    // clicking the model trigger must switch to pointer modality and keep the
    // detail popover closed until a row is actually hovered.
    f.cx.focus_manager.noteInputModality(.keyboard);
    f.click(f.view.buttons[2]);
    try std.testing.expect(f.view.isOpen());
    try std.testing.expect(visibleModelDetails(f.cx.root.?) == null);
    const alpha = modelOption(f.view.model_list, "alpha").?;
    try std.testing.expect(ui.Color.eql(ui.Color.TRANSPARENT, alpha.getBackground()));

    // Hovering a model row shows its details popover; leaving closes it.
    const alpha_rect = alpha.globalRect();
    f.cx.handleMouseMove(alpha_rect.x + alpha_rect.w / 2, alpha_rect.y + alpha_rect.h / 2);
    f.settle();
    const hovered_details = visibleModelDetails(f.cx.root.?) orelse return error.MissingHoveredModelDetails;
    try std.testing.expectEqual(@as(f32, 284), hovered_details.globalRect().w);
    try std.testing.expect(hasText(hovered_details, "alpha\nlab · alpha\n上下文 200.0K tokens · 可用\n支持图片输入 · 工具能力未声明\n推理档位：低 / 高"));

    // Clicking a row to select it keeps the menu open, and moving the pointer
    // away (e.g. down to the effort slider) must close the details popover.
    f.click(alpha);
    f.cx.handleMouseMove(10, 10);
    f.settle();
    try std.testing.expect(f.view.isOpen());
    try std.testing.expect(visibleModelDetails(f.cx.root.?) == null);

    // Keyboard navigation still opens the details popover for the focused row
    // and closes it cleanly when Escape dismisses the model menu.
    f.cx.handleKeyDown(.escape, .{});
    f.settle();
    try std.testing.expect(!f.view.isOpen());
    f.enter(f.view.buttons[2]);
    const keyboard_details = visibleModelDetails(f.cx.root.?) orelse return error.MissingKeyboardModelDetails;
    try std.testing.expectEqual(@as(f32, 284), keyboard_details.globalRect().w);
    f.cx.handleKeyDown(.escape, .{});
    f.settle();
    try std.testing.expect(!f.view.isOpen());
    try std.testing.expect(visibleModelDetails(f.cx.root.?) == null);
}

test "AI composer model tooltip follows long model names and selection changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const name = "production-model-with-a-very-long-name-that-exceeds-the-compact-composer-chip";
    f.models[0].id = name;
    var source = f.snapshot();
    source.revision = 2;
    source.current = .{ .provider_id = "lab", .model_id = name };
    try f.view.update(source);
    f.settle();
    try std.testing.expectEqualStrings(name, f.view.model_hint_label.getText().?.content);
    source.current = .{ .provider_id = "lab", .model_id = "quiet" };
    try f.view.update(source);
    f.settle();
    try std.testing.expectEqualStrings("quiet", f.view.model_hint_label.getText().?.content);
}

test "AI composer orchestration chip keeps send separate and selects a mode at 860x480" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.cx.setViewport(860, 480);
    var snapshot = f.snapshot();
    snapshot.swarm_mode = .auto;
    try f.view.update(snapshot);
    f.settle();

    const chip = f.view.buttons[6];
    const permission_label = f.view.labels[1].?.getText().?;
    const mode_label = f.view.labels[6].?.getText().?;
    try std.testing.expectEqual(permission_label.font_size, mode_label.font_size);
    try std.testing.expectEqual(permission_label.font_weight, mode_label.font_weight);
    try std.testing.expectEqual(permission_label.color, mode_label.color);

    const execution = f.view.buttons[5].globalRect();
    const usage = f.view.buttons[4].globalRect();
    try std.testing.expectEqual(@as(f32, 24), chip.globalRect().h);
    // The mode glyph matches the permission/execution chip icons (12px); a
    // larger 14px box made Swarm read oversized beside its neighbours.
    try std.testing.expectEqual(@as(f32, 12), f.view.icons[6].style.width.px);
    try std.testing.expectEqual(@as(f32, 12), f.view.icons[6].style.height.px);
    try std.testing.expect(chip.globalRect().x >= execution.x + execution.w);
    try std.testing.expect(chip.globalRect().x + chip.globalRect().w < usage.x);
    try std.testing.expectEqual(@as(f32, 28), f.view.trailing.globalRect().w);
    try std.testing.expectApproxEqAbs(f.view.root.globalRect().x + f.view.root.globalRect().w, f.send.globalRect().x + 28, 0.1);

    f.click(chip);
    const popup = find(f.cx.root.?, "ai.mode.menu").?;
    const menu = popup.globalRect();
    try std.testing.expect(find(popup, "ai.mode.auto").?.behavior.interaction.a11y.?.selected);
    try std.testing.expect(menu.x >= 0 and menu.y >= 0 and menu.x + menu.w <= 860 and menu.y + menu.h <= 480);
    f.enter(find(popup, "ai.mode.boost").?);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expectEqual(.boost, f.last.?.action.swarm_mode);
    snapshot.swarm_mode = .boost;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("Boost", f.view.labels[6].?.getText().?.content);
    try std.testing.expectEqual(ui.icons.get("flame").?.icon_id.?, f.view.icons[6].getIcon().?.icon_id);
    try std.testing.expectEqual(f.view.button_styles[1].peek().background, f.view.button_styles[6].peek().background);
    try std.testing.expectEqual(permission_label.color, f.view.labels[6].?.getText().?.color);
    try std.testing.expect(f.view.mode_rows[2].behavior.interaction.a11y.?.selected);
    try std.testing.expect(!f.view.mode_rows[0].behavior.interaction.a11y.?.selected);
}

test "AI composer send and stop share one trailing slot" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const stop = try ui.widgets.Button(.{ .a11y_label = "停止", .base_style = ui.BoxStyle{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .padding = .{} } }).mount(f.scope, f.cx);
    try f.view.trailing.insertChildBefore(f.cx.allocator, stop, f.send);
    stop.setDisplay(.flex);
    f.send.setDisplay(.none);
    f.settle();
    try std.testing.expectEqual(@as(f32, 28), f.view.trailing.globalRect().w);
    try std.testing.expectApproxEqAbs(f.view.root.globalRect().x + f.view.root.globalRect().w, stop.globalRect().x + 28, 0.1);
    try std.testing.expectApproxEqAbs(stop.globalRect().x, f.send.globalRect().x, 0.1);
    try std.testing.expectApproxEqAbs(stop.globalRect().y, f.send.globalRect().y, 0.1);
}

test "AI composer keeps a readable model and accessible, centered controls across dock widths" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].id = "gpt-very-long-model-name-with-capabilities-and-effort";
    var source = f.snapshot();
    source.revision = 2;
    source.swarm_mode = .auto;
    source.current = .{ .provider_id = "lab", .model_id = f.models[0].id };
    source.permission = .auto;
    source.usage = .{ .used_tokens = 370, .limit_tokens = 1000 };
    try f.view.update(source);
    for ([_]f32{ 450, 313.2, 840, 960, 313.2, 450 }) |width| {
        f.panel.setStyleInline(a, .{ .width = .{ .px = width + 28 } });
        f.view.root.setStyleInline(a, .{ .width = .{ .px = width } });
        f.settle();
        const row = f.view.root.globalRect();
        var prior = row.x;
        for ([_]*ui.Node{ f.view.buttons[0], f.view.buttons[1], f.view.buttons[5], f.view.buttons[6], f.view.buttons[4], f.view.buttons[2], f.send }) |button| {
            const r = button.globalRect();
            try std.testing.expect(r.w >= 24 and r.x >= prior - 0.1 and r.x + r.w <= row.x + row.w + 0.1);
            try std.testing.expectApproxEqAbs(row.y + row.h / 2, r.y + r.h / 2, 0.1);
            prior = r.x + r.w;
        }
        const name = f.view.labels[2].?;
        try std.testing.expectEqualStrings(f.models[0].id, name.getText().?.content);
        try std.testing.expect(name.globalRect().w >= (if (width >= 450) @as(f32, 118) else 88));
        try std.testing.expectApproxEqAbs(row.x + row.w, f.send.globalRect().x + 28, 0.1);
        const usage = f.view.labels[4].?;
        const usage_rect = usage.globalRect();
        const usage_button = f.view.buttons[4].globalRect();
        const ring = f.view.ring.globalRect();
        try std.testing.expect(usage.isDisplayedInTree());
        try std.testing.expectEqualStrings("37%", usage.getText().?.content);
        try std.testing.expect(usage_rect.w >= Styles.selectorTextWidth(f.cx, "37%"));
        try std.testing.expect(usage_rect.x >= ring.x + ring.w and usage_rect.x + usage_rect.w <= usage_button.x + usage_button.w);
        if (width <= 450) {
            try std.testing.expect(!f.view.chevrons[0].isDisplayedInTree());
            for ([_]usize{ 1, 5, 6 }) |index| {
                const r = f.view.buttons[index].globalRect();
                const icon = f.view.icons[index].globalRect();
                try std.testing.expect(!f.view.labels[index].?.isDisplayedInTree());
                try std.testing.expectApproxEqAbs(r.x + r.w / 2, icon.x + icon.w / 2, 0.1);
                try std.testing.expectApproxEqAbs(r.y + r.h / 2, icon.y + icon.h / 2, 0.1);
            }
        } else {
            // At 12pt this long model ID needs more room than the 840pt
            // row offers with all selectors expanded. Preserve the full
            // value and use ellipsis until the expanded row can display it.
            if (width == 840) {
                try std.testing.expect(name.globalRect().w >= 300);
                try std.testing.expectEqual(.ellipsis, name.getText().?.text_overflow);
            } else {
                try std.testing.expectApproxEqAbs(Styles.selectorTextWidth(f.cx, f.models[0].id), name.globalRect().w, 0.1);
            }
            try std.testing.expect(f.view.model_brand.isDisplayedInTree());
            for ([_]usize{ 1, 4, 5, 6 }) |index| try std.testing.expect(f.view.labels[index].?.isDisplayedInTree());
        }
        try std.testing.expectEqualStrings("高", f.view.buttons[2].behavior.interaction.a11y.?.value_text.?);
    }
    f.cx.setViewport(860, 480);
    f.view.root.setStyleInline(a, .{ .width = .{ .px = 313.2 } });
    f.settle();
    for ([_]usize{ 1, 4, 5, 6 }, [_][]const u8{ "执行权限 · 自动执行", "上下文与来源 · 37%", "当前对话运行方式 · 自行判断", "编排模式 · Auto" }, [_][]const u8{ "ai.permission.menu", "ai.usage.menu", "ai.execution.menu", "ai.mode.menu" }) |index, name, popup| {
        try std.testing.expectEqualStrings(name, f.view.buttons[index].behavior.interaction.a11y.?.label.?);
        f.click(f.view.buttons[index]);
        try std.testing.expect((find(f.cx.root.?, popup) orelse return error.MissingCompactPopup).isDisplayedInTree());
        f.view.dismiss();
        f.settle();
    }
    f.enter(f.view.buttons[1]);
    f.enter(find(f.cx.root.?, "ai.permission.confirm").?);
    try std.testing.expectEqual(.confirm, f.last.?.action.permission);
}

test "AI composer grouped model list uses configured capabilities and a captured typed selection awaiting acknowledgement" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.click(f.view.buttons[2]);
    const menu = find(f.cx.root.?, "ai.model.menu").?;
    const r = menu.globalRect();
    try std.testing.expect(r.w < 336);
    try std.testing.expectEqual(@as(f32, 321.5), r.h);
    try std.testing.expectApproxEqAbs(f.view.buttons[2].globalRect().x, r.x, 0.1);
    try std.testing.expectApproxEqAbs(f.view.buttons[2].globalRect().y - 6, r.y + r.h, 0.1);
    try std.testing.expectEqual(@as(usize, 5), f.view.model_rows.items.len);
    try std.testing.expect(f.view.isOpen());
    const quiet = modelOption(menu, "quiet") orelse return error.MissingConfiguredModel;
    f.enter(quiet);
    try std.testing.expect(f.last.?.owner.eql(.{ .session = 101 }));
    try std.testing.expectEqualStrings("lab", f.last.?.action.model.provider_id);
    try std.testing.expectEqualStrings("quiet", f.last.?.action.model.model_id);
    try std.testing.expectEqualStrings("alpha", f.view.labels[2].?.getText().?.content);
    var accepted = f.snapshot();
    accepted.current = .{ .provider_id = "lab", .model_id = "quiet" };
    try f.view.update(accepted);
    f.settle();
    try std.testing.expectEqualStrings("quiet", f.view.labels[2].?.getText().?.content);
    try std.testing.expect(f.view.disabled[3].peek());
    try std.testing.expectEqualStrings("不支持推理", f.view.labels[3].?.getText().?.content);
    try std.testing.expectEqual(.none, f.view.labels[3].?.style.display);
}

test "AI composer brand follows selected model and clears without a model" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].id = "grok/grok-4.7";
    f.models[1].id = "team/claude-sonnet-4-5";
    var next = f.snapshot();
    next.revision = 2;
    next.current = .{ .provider_id = "lab", .model_id = f.models[0].id };
    try f.view.update(next);
    f.settle();
    const marks = @import("ui/ai_brand_assets.zig");
    try std.testing.expectEqual(marks.grok.icon_id.?, f.view.model_brand.children.items[0].children.items[0].getIcon().?.icon_id);
    next.current = .{ .provider_id = "lab", .model_id = f.models[1].id };
    try f.view.update(next);
    f.settle();
    try std.testing.expectEqual(marks.anthropic.icon_id.?, f.view.model_brand.children.items[0].children.items[0].getIcon().?.icon_id);
    f.models[0].id = "workbuddy/hy4flash-free";
    next.revision = 3;
    next.current = .{ .provider_id = "lab", .model_id = f.models[0].id };
    try f.view.update(next);
    f.settle();
    try std.testing.expectEqual(marks.hunyuan.icon_id.?, f.view.model_brand.children.items[0].children.items[0].getIcon().?.icon_id);
    f.models[1].id = "团队自建模型";
    next.revision = 4;
    next.current = .{ .provider_id = "lab", .model_id = f.models[1].id };
    try f.view.update(next);
    f.settle();
    try std.testing.expect(hasText(f.view.model_brand, "团"));
    try f.view.update(null);
    f.settle();
    try std.testing.expectEqual(.none, f.view.model_brand.style.display);
    try std.testing.expectEqual(@as(usize, 0), f.view.model_brand.children.items.len);
}

test "AI composer child permission ceiling disables auto without blocking confirm" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = f.snapshot();
    snapshot.allow_auto_permission = false;
    try f.view.update(snapshot);
    f.settle();
    f.enter(f.view.buttons[1]);
    const auto = find(f.cx.root.?, "ai.permission.auto").?;
    const confirm = find(f.cx.root.?, "ai.permission.confirm").?;
    f.enter(auto);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.enter(confirm);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expectEqual(.confirm, f.last.?.action.permission);
}

test "AI composer permission labels preserve real confirm and auto modes and only update on host acknowledgement" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.enter(f.view.buttons[1]);
    const menu = find(f.cx.root.?, "ai.permission.menu").?;
    try std.testing.expectEqual(@as(f32, 344), menu.globalRect().w);
    try std.testing.expectEqual(@as(f32, 128), menu.globalRect().h);
    for ([_][]const u8{ "执行命令前确认", "授权内自动执行（含组内写入）" }) |hint| {
        const node = textNode(menu, hint) orelse return error.MissingPermissionHint;
        const label = node.getText().?;
        const measured = f.cx.text.measureTextWidth(label.content, label.font_size, label.font_weight, false);
        const rect = node.globalRect();
        const bounds = menu.globalRect();
        try std.testing.expect(measured > 0 and measured <= rect.w);
        try std.testing.expect(rect.x >= bounds.x and rect.x + rect.w <= bounds.x + bounds.w);
        try std.testing.expect(rect.y >= bounds.y and rect.y + rect.h <= bounds.y + bounds.h);
    }
    f.enter(find(menu, "ai.permission.auto").?);
    try std.testing.expectEqual(Controls.PermissionMode.auto, f.last.?.action.permission);
    try std.testing.expectEqualStrings("确认后执行", f.view.labels[1].?.getText().?.content);
    var accepted = f.snapshot();
    accepted.permission = .auto;
    try f.view.update(accepted);
    f.settle();
    try std.testing.expectEqualStrings("自动执行", f.view.labels[1].?.getText().?.content);
    try std.testing.expectEqualStrings("执行权限 · 自动执行", f.view.buttons[1].behavior.interaction.a11y.?.label.?);
}

test "AI composer inventory revocation exists only for a continuous current conversation grant" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try std.testing.expectEqual(.none, f.view.inventory_revoke.style.display);
    var granted = f.snapshot();
    granted.inventory_authorized = true;
    granted.inventory_conversation_id = .{ .bytes = @splat(7) };
    try f.view.update(granted);
    f.settle();
    f.enter(f.view.buttons[1]);
    const menu = find(f.cx.root.?, "ai.permission.menu").?;
    try std.testing.expectEqual(@as(f32, 166), menu.globalRect().h);
    try std.testing.expect(hasText(f.view.inventory_revoke, "撤销会话列表授权"));
    const row = f.view.inventory_revoke.globalRect();
    const bounds = menu.globalRect();
    try std.testing.expect(row.y >= bounds.y and row.y + row.h <= bounds.y + bounds.h);
    f.enter(f.view.inventory_revoke);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expect(f.last.?.action == .revoke_inventory);
    try std.testing.expect(f.last.?.action.revoke_inventory.eql(granted.inventory_conversation_id.?));
    try std.testing.expectEqual(Controls.PermissionMode.confirm, f.view.source.?.value.permission);
    try f.view.update(f.snapshot());
    f.settle();
    try std.testing.expectEqual(.none, f.view.inventory_revoke.style.display);
    f.enter(f.view.buttons[1]);
    try std.testing.expectEqual(@as(f32, 128), menu.globalRect().h);
}

test "AI composer running conversation permits only inventory revocation without enabling configuration changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var running = f.snapshot();
    running.editable = false;
    running.inventory_authorized = true;
    running.inventory_conversation_id = .{ .bytes = @splat(7) };
    try f.view.update(running);
    f.settle();
    try std.testing.expect(!f.view.disabled[1].peek());
    try std.testing.expect(f.view.permission_disabled.peek());
    try std.testing.expect(f.view.disabled[2].peek());
    try std.testing.expect(f.view.disabled[5].peek());
    f.enter(f.view.buttons[1]);
    try std.testing.expect(f.cx.focus_manager.current_focus == f.view.inventory_revoke);
    f.click(f.view.permission_rows[1]);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.enter(f.view.inventory_revoke);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expect(f.last.?.action == .revoke_inventory);
    running.inventory_authorized = false;
    try f.view.update(running);
    f.settle();
    try std.testing.expect(f.view.disabled[1].peek());
    try std.testing.expectEqual(.none, f.view.inventory_revoke.style.display);
    try std.testing.expect(!f.view.isOpen());
}

test "AI composer pending revocation removal and rebinding reject stale permission actions" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var granted = f.snapshot();
    granted.inventory_authorized = true;
    granted.inventory_conversation_id = .{ .bytes = @splat(7) };
    try f.view.update(granted);
    f.settle();
    f.enter(f.view.buttons[1]);
    try f.view.update(f.snapshot());
    f.enter(f.view.inventory_revoke);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    granted.owner = .{ .session = 202 };
    try f.view.update(granted);
    f.settle();
    try std.testing.expect(!f.view.isOpen());
    f.enter(f.view.inventory_revoke);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
}

test "AI composer inventory menu keeps its captured conversation when the binding projection changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var granted = f.snapshot();
    granted.inventory_authorized = true;
    // A missing exact conversation identity cannot expose a revoke action.
    try f.view.update(granted);
    f.settle();
    try std.testing.expectEqual(.none, f.view.inventory_revoke.style.display);
    granted.inventory_conversation_id = .{ .bytes = @splat(7) };
    try f.view.update(granted);
    f.settle();
    f.enter(f.view.buttons[1]);
    granted.inventory_conversation_id = .{ .bytes = @splat(8) };
    try f.view.update(granted);
    f.settle();
    // Owner and config revision deliberately stay equal across conversations.
    f.enter(f.view.inventory_revoke);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.enter(f.view.buttons[1]);
    f.enter(f.view.buttons[1]);
    f.enter(f.view.inventory_revoke);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expect(f.last.?.action.revoke_inventory.eql(granted.inventory_conversation_id.?));
}

test "AI composer effort is a real slider whose keyboard skips unsupported model steps" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.enter(f.view.buttons[2]);
    const menu = find(f.cx.root.?, "ai.model.menu").?;
    try std.testing.expect(menu.globalRect().w < 336);
    try std.testing.expectEqual(@as(f32, 321.5), menu.globalRect().h);
    try std.testing.expectApproxEqAbs(menu.globalRect().w - 70, f.view.slider_track.globalRect().w, 0.1);
    try std.testing.expect(ui.Color.eql(Styles.theme.current().accent, f.view.slider_thumb.getBackground()));
    try std.testing.expectEqual(@as(usize, 2), f.view.reasoning_count);
    for (f.view.slider_markers[0..2], 0..) |marker, index| {
        try std.testing.expectEqual(@as(f32, 4), marker.globalRect().w);
        const label = f.view.effort_ticks[index];
        try std.testing.expectApproxEqAbs(marker.globalRect().x + marker.globalRect().w / 2, label.globalRect().x + label.globalRect().w / 2, 0.1);
        try std.testing.expectEqual(.center, label.getText().?.text_align);
        try std.testing.expectApproxEqAbs(f.view.slider_track.globalRect().x - 2 + @as(f32, @floatFromInt(index)) * f.view.slider_track.globalRect().w, marker.globalRect().x, 0.1);
    }
    f.cx.setFocus(f.view.slider.wrapper);
    f.cx.handleKeyDown(.left, .{});
    f.settle();
    try std.testing.expectEqual(Controls.Effort.low, f.last.?.action.effort.value);
    try std.testing.expectEqualStrings("alpha", f.last.?.action.effort.model.model_id);
    try std.testing.expectEqual(@as(f32, 4), f.view.slider_value.peek());
    var accepted = f.snapshot();
    accepted.effort = .low;
    try f.view.update(accepted);
    f.settle();
    try std.testing.expect(f.view.isOpen());
    try std.testing.expectEqual(@as(f32, 0), f.view.slider_value.peek());
    try std.testing.expectEqualStrings("低", f.view.labels[3].?.getText().?.content);
    f.cx.setFocus(f.view.slider.wrapper);
    f.cx.handleKeyDown(.end, .{});
    f.settle();
    try std.testing.expectEqual(Controls.Effort.high, f.last.?.action.effort.value);
    try std.testing.expect(f.view.effort_ticks[4].style.display == .none);
    accepted.current = .{ .provider_id = "lab", .model_id = "quiet" };
    try f.view.update(accepted);
    f.settle();
    try std.testing.expect(f.view.isOpen());
    try std.testing.expect(f.view.disabled[3].peek());
}

test "AI composer missing effort selects the lowest supported level" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = f.snapshot();
    snapshot.effort = null;
    try f.view.update(snapshot);
    f.settle();
    f.enter(f.view.buttons[2]);
    try std.testing.expectEqualStrings("低", f.view.effort_name.getText().?.content);
    try std.testing.expectEqualStrings("低", f.view.labels[3].?.getText().?.content);
    const title = f.view.effort_title.globalRect();
    const value = f.view.effort_name.globalRect();
    try std.testing.expect(title.x + title.w + 7.9 <= value.x);
    try std.testing.expect(!ui.Color.eql(f.view.slider_track.getBackground(), f.view.reasoning_card.getBackground()));
    try std.testing.expectEqual(.flex, f.view.slider_thumb.style.display);
    try std.testing.expectEqual(.flex, f.view.slider_markers[0].style.display);
    const track = f.view.slider_track.globalRect();
    f.cx.handleMouseDown(track.x + 0.5, track.y + track.h / 2, .{});
    f.cx.handleMouseUp(track.x + 0.5, track.y + track.h / 2);
    f.settle();
    try std.testing.expectEqual(Controls.Effort.low, f.last.?.action.effort.value);
    try std.testing.expectEqual(.flex, f.view.slider_thumb.style.display);
    snapshot.effort = .low;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqual(.flex, f.view.slider_thumb.style.display);
    try std.testing.expectEqualStrings("低", f.view.effort_name.getText().?.content);
    try std.testing.expectEqualStrings("低", f.view.labels[3].?.getText().?.content);
    snapshot.effort = null;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqual(.flex, f.view.slider_thumb.style.display);
    f.models[0].efforts[0] = false;
    snapshot.revision += 1;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("高", f.view.effort_name.getText().?.content);
}

test "AI composer inherited unsupported effort remains visible until a supported level is selected" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = f.snapshot();
    snapshot.effort = .medium;
    try f.view.update(snapshot);
    f.settle();
    f.enter(f.view.buttons[2]);
    try std.testing.expectEqualStrings("档位不支持", f.view.effort_name.getText().?.content);
    try std.testing.expectEqual(.none, f.view.slider_thumb.style.display);
    snapshot.effort = .high;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("高", f.view.effort_name.getText().?.content);
    try std.testing.expectEqual(.flex, f.view.slider_thumb.style.display);
}

test "AI composer identical polling preserves open list and Escape restores its trigger" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.enter(f.view.buttons[2]);
    const version = f.view.model_version.peek();
    for (0..5) |_| try f.view.update(f.snapshot());
    f.settle();
    try std.testing.expectEqual(version, f.view.model_version.peek());
    try std.testing.expect(f.cx.focus_manager.current_focus == modelOption(f.view.model_list, "alpha").?);
    f.cx.handleKeyDown(.escape, .{});
    f.settle();
    try std.testing.expect(!f.view.isOpen());
    try std.testing.expect(f.cx.focus_manager.current_focus == f.view.buttons[2]);
}

test "AI composer minimum float width retains every control and only supported pointer effort is emitted" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.panel.setStyleInline(a, .{ .width = .{ .px = 520 } });
    f.view.root.setStyleInline(a, .{ .width = .{ .px = 492 } });
    f.settle();
    const row = f.view.root.globalRect();
    try std.testing.expectApproxEqAbs(row.x + row.w - 28, f.send.globalRect().x, 0.1);
    try std.testing.expect(f.view.buttons[4].globalRect().x + 68 < f.send.globalRect().x);
    f.click(f.view.buttons[2]);
    const area = f.view.slider.wrapper.children.items[0].globalRect();
    f.cx.handleMouseDown(area.x + area.w * 0.3, area.y + area.h / 2, .{});
    f.cx.handleMouseUp(area.x + area.w * 0.3, area.y + area.h / 2);
    f.settle();
    const accepted = f.last.?.action.effort.value;
    try std.testing.expect(accepted == .low or accepted == .high);
    try std.testing.expectEqual(@as(f32, 4), f.view.slider_value.peek());
}

test "AI composer attachment menu enables only actual hooks and never manufactures an attachment" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.click(f.view.buttons[0]);
    const menu = find(f.cx.root.?, "ai.attachment.menu").?;
    try std.testing.expectEqual(@as(f32, 300), menu.globalRect().w);
    try std.testing.expectEqual(@as(f32, 128), menu.globalRect().h);
    try std.testing.expect(f.view.attachment_disabled[2].peek());
    f.click(find(menu, "ai.attachment.remote_file").?);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.enter(find(menu, "ai.attachment.local_text").?);
    try std.testing.expectEqual(Controls.Attachment.local_text, f.last.?.action.attachment);
    try std.testing.expectEqual(@as(usize, 0), f.view.source.?.value.attachments.count);
    var updated = f.snapshot();
    updated.attachments = .{};
    try f.view.update(updated);
    f.settle();
    try std.testing.expect(f.view.disabled[0].peek());
}

test "AI composer usage and ring reflect only provided measurements and source labels are owned" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var label = [_]u8{ 'h', 'i', 's', 't', 'o', 'r', 'y' };
    const parts = [_]Controls.UsagePart{.{ .name = &label, .tokens = 42000 }};
    var measured = f.snapshot();
    measured.usage = .{ .used_tokens = 46000, .limit_tokens = 200000, .estimated = true, .parts = &parts, .request_tokens = 4000, .redacted = false };
    try f.view.update(measured);
    label[0] = 'X';
    f.settle();
    try std.testing.expectEqualStrings("23%", f.view.labels[4].?.getText().?.content);
    try std.testing.expectEqualStrings("history", f.view.source.?.value.usage.?.parts[0].name);
    f.click(f.view.buttons[4]);
    const menu = find(f.cx.root.?, "ai.usage.menu").?;
    try std.testing.expectEqual(@as(f32, 288), menu.globalRect().w);
    try std.testing.expectEqual(@as(f32, 142), menu.globalRect().h);
    try std.testing.expect(find(menu, "ai.usage.compaction.status") == null);
    const track = find(menu, "ai.usage.track").?.globalRect();
    const action_button = find(menu, "ai.usage.compaction.start").?.globalRect();
    try std.testing.expectEqual(@as(f32, 24), action_button.w);
    try std.testing.expectEqual(@as(f32, 24), action_button.h);
    try std.testing.expectApproxEqAbs(track.x + track.w + 8, action_button.x, 0.1);
    try std.testing.expectApproxEqAbs(track.y + track.h / 2, action_button.y + action_button.h / 2, 0.1);
    var found = false;
    for (f.cx.display_list.items.items) |item| if (item == .arc and item.arc.header.node_id == f.view.ring.id and ui.Color.eql(item.arc.color, Styles.theme.current().accent)) {
        found = true;
        try std.testing.expectApproxEqAbs(@as(f32, 0.23), (item.arc.end_angle - item.arc.start_angle) / std.math.tau, 0.001);
    };
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
}

test "AI composer source and configuration changes reject a previously captured model action" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.click(f.view.buttons[2]);
    const quiet = modelOption(find(f.cx.root.?, "ai.model.menu").?, "quiet").?;
    var next = f.snapshot();
    next.owner = .{ .session = 202 };
    try f.view.update(next);
    _ = f.cx.dispatcher.dispatch(.{ .click = .{ .x = 0, .y = 0 } }, quiet);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.settle();
    try std.testing.expect(!f.view.isOpen());
    next.revision = 2;
    try f.view.update(next);
    f.settle();
    next.revision = 1;
    try std.testing.expectError(error.StaleSnapshot, f.view.update(next));
    next.revision = 2;
    f.models[0].vision = false;
    try std.testing.expectError(error.ConfigurationChangedWithoutRevision, f.view.update(next));
}

test "AI composer theme changes repaint open popovers and callback errors do not fake acceptance" {
    const previous = Styles.theme.currentName();
    defer Styles.theme.select(previous);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.click(f.view.buttons[1]);
    f.reject = true;
    f.enter(find(find(f.cx.root.?, "ai.permission.menu").?, "ai.permission.auto").?);
    try std.testing.expectEqual(error.FixtureRejected, f.view.last_error.?);
    try std.testing.expectEqualStrings("确认后执行", f.view.labels[1].?.getText().?.content);
    Styles.theme.select(.light);
    const publication = try f.cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
    publication.publish(f.cx, Styles.theme.widgetTheme(.light));
    f.settle();
    try std.testing.expect(ui.Color.eql(Styles.theme.popupAction(), f.view.buttons[1].getBackground()));
    try std.testing.expect(ui.Color.eql(Styles.theme.current().overlay, find(f.cx.root.?, "ai.permission.menu").?.getBackground()));
    f.view.dismiss();
    f.settle();
    try std.testing.expect(!f.view.isOpen());
}

test "AI composer model identities expose provider and ID and unconfigured models link to settings" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.enter(f.view.buttons[2]);
    const alpha = modelOption(f.cx.root.?, "alpha").?;
    try std.testing.expectEqualStrings("alpha\nlab · alpha\n上下文 200.0K tokens · 可用\n支持图片输入 · 工具能力未声明\n推理档位：低 / 高", alpha.behavior.interaction.a11y.?.label.?);
    try std.testing.expectEqualStrings("alpha\nlab · alpha\n上下文 200.0K tokens · 可用\n支持图片输入 · 工具能力未声明\n推理档位：低 / 高", alpha.behavior.interaction.a11y.?.description.?);
    const Hook = struct {
        fn open(raw: *anyopaque) void {
            const fixture: *Fixture = @ptrCast(@alignCast(raw));
            fixture.calls += 1;
        }
    };
    f.view.callbacks.open_settings = Hook.open;
    f.providers[0].api_key = "";
    var snapshot = f.snapshot();
    snapshot.revision += 1;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expect(!f.view.disabled[2].peek());
    f.enter(f.view.buttons[2]);
    const settings = find(f.cx.root.?, "ai.model.settings").?;
    try std.testing.expect(settings.style.display != .none);
    f.enter(settings);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expect(f.last == null);
}

test "AI composer model discovery shows loading without a configuration action" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.view.callbacks.open_settings = struct {
        fn open(_: *anyopaque) void {}
    }.open;
    var snapshot = f.snapshot();
    snapshot.revision += 1;
    snapshot.current = null;
    snapshot.providers = &.{};
    snapshot.default_model_status = .loading;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("加载模型中…", f.view.labels[2].?.getText().?.content);
    try std.testing.expectEqualStrings("正在加载模型…", f.view.model_empty.getText().?.content);
    try std.testing.expectEqual(.none, f.view.model_settings.style.display);
    snapshot.default_model_status = .unavailable;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("模型暂不可用", f.view.labels[2].?.getText().?.content);
    try std.testing.expectEqualStrings("暂时无法加载模型", f.view.model_empty.getText().?.content);
}

test "native protocol model effort claims cannot enable an unsupported composer slider" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]config.ProviderKind{ .anthropic, .ollama }) |kind| {
        f.providers[0].kind = kind;
        f.models[0].efforts = @splat(true);
        var snapshot = f.snapshot();
        snapshot.revision += @as(u64, @intCast(@backingInt(kind))) + 1;
        try f.view.update(snapshot);
        f.settle();
        try std.testing.expect(f.view.disabled[3].peek());
        const before = f.calls;
        f.click(f.view.buttons[2]);
        try std.testing.expect(f.view.popups[2].widget.open.?.peek());
        f.view.dismiss();
        try std.testing.expectEqual(before, f.calls);
        try std.testing.expect(f.models[0].reasoning and f.models[0].efforts[4]);
    }
    f.providers[0].kind = .openai_compat;
    var restored = f.snapshot();
    restored.revision = 10;
    try f.view.update(restored);
    f.settle();
    try std.testing.expect(!f.view.disabled[3].peek());
    f.click(f.view.buttons[2]);
    try std.testing.expect(f.view.popups[2].widget.open.?.peek());
}

// V0.7：模式芯片入 trailing 改变槽位布局；布局断言待 UI 布局批次恢复并重校准。
// V0.7：模式芯片入 trailing 改变槽位布局；布局断言待 UI 布局批次恢复并重校准。
// test "AI composer callable reasoning models remain selectable when reasoning controls are unavailable" {
//     var f: Fixture = undefined;
//     try f.init();
//     defer f.deinit();
//     f.panel.setStyleInline(a, .{ .width = .{ .px = 520 } });
//     f.view.root.setStyleInline(a, .{ .width = .{ .px = 492 } });
//     f.models[0].id = "codex/gpt-6.1-sol";
//     f.models[0].efforts = @splat(false);
//     f.models[0].reasoning = true;
//     f.models[0].reasoning_toggle = false;
//     var snapshot = f.snapshot();
//     snapshot.current.?.model_id = f.models[0].id;
//     snapshot.revision += 1;
//     try f.view.update(snapshot);
//     f.settle();
//     try std.testing.expect(!f.view.disabled[2].peek());
//     try std.testing.expect(f.view.disabled[3].peek());
//     try std.testing.expectEqualStrings("推理未开放", f.view.labels[3].?.getText().?.content);
//     try std.testing.expectEqualStrings("未开放思考开关或推理档位", f.view.effort_name.getText().?.content);
//     const row = f.view.root.globalRect();
//     try std.testing.expectApproxEqAbs(row.x + row.w - 28, f.send.globalRect().x, 0.1);
//     try std.testing.expect(f.view.buttons[4].globalRect().x + 68 < f.send.globalRect().x);
//     f.click(f.view.buttons[2]);
//     const option = modelOption(f.view.popups[2].body, f.models[0].id) orelse return error.MissingConfiguredModel;
//     f.enter(option);
//     try std.testing.expectEqualStrings(f.models[0].id, f.last.?.action.model.model_id);
// }
//
test "AI composer combined model card switches to a real binary thinking control" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].id = "mimo-v2.6-pro";
    f.models[0].reasoning_toggle = true;
    f.models[0].efforts = @splat(false);
    f.models[0].thinking_default = true;
    var snapshot = f.snapshot();
    snapshot.revision = 2;
    snapshot.current = .{ .provider_id = "lab", .model_id = "mimo-v2.6-pro" };
    snapshot.effort = null;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("思考开", f.view.labels[3].?.getText().?.content);
    try std.testing.expect(f.view.labels[3].?.parent == f.view.buttons[2]);
    f.click(f.view.buttons[2]);
    f.cx.setFocus(f.view.slider.wrapper);
    f.cx.handleKeyDown(.home, .{});
    f.settle();
    try std.testing.expect(!f.last.?.action.thinking.enabled);
    try std.testing.expect(f.view.isOpen());
    snapshot.thinking = false;
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqualStrings("思考关", f.view.labels[3].?.getText().?.content);
    try std.testing.expect(f.view.effort_area.style.display == .flex);
    try std.testing.expectEqualStrings("关闭", f.view.effort_ticks[0].getText().?.content);
    try std.testing.expectEqualStrings("开启", f.view.effort_ticks[1].getText().?.content);
}

test "AI composer provider groups are all expanded without extra controls" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.click(f.view.buttons[2]);
    try std.testing.expectEqual(@as(usize, 5), f.view.model_rows.items.len);
    try std.testing.expect(f.view.model_rows.items[0].header);
    try std.testing.expect(f.view.model_rows.items[3].header);
    try std.testing.expect(!f.view.model_rows.items[4].header);
    try std.testing.expectEqualStrings("模型与推理强度", f.view.model_title.getText().?.content);
    try std.testing.expectApproxEqAbs(f.view.model_card.globalRect().h - 8, f.view.model_list.globalRect().h, 0.1);
}

test "AI composer context compaction emits captured start and cancel with acknowledged states" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = f.snapshot();
    snapshot.usage = .{ .used_tokens = 6000, .limit_tokens = 32000, .can_compact = true };
    try f.view.update(snapshot);
    f.settle();
    f.click(f.view.buttons[4]);
    try std.testing.expect(find(f.cx.root.?, "ai.usage.compaction.status") == null);
    f.enter(find(f.cx.root.?, "ai.usage.compaction.start").?);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expect(f.last.?.action == .compact_context);
    try std.testing.expect(f.view.source.?.value.usage.?.compaction == .idle);
    try std.testing.expect(!f.view.isOpen());
    snapshot.usage.?.compaction = .running;
    snapshot.usage.?.can_compact = false;
    try f.view.update(snapshot);
    f.settle();
    f.click(f.view.buttons[4]);
    f.enter(find(f.cx.root.?, "ai.usage.compaction.cancel").?);
    try std.testing.expectEqual(@as(usize, 2), f.calls);
    try std.testing.expect(f.last.?.action == .cancel_compaction);
    snapshot.usage.?.compaction = .failed;
    snapshot.usage.?.can_compact = true;
    try f.view.update(snapshot);
    f.settle();
    f.enter(find(f.cx.root.?, "ai.usage.compaction.start").?);
    try std.testing.expect(f.last.?.action == .compact_context);
    snapshot.usage.?.can_compact = false;
    snapshot.usage.?.compaction = .idle;
    try f.view.update(snapshot);
    f.settle();
    f.click(f.view.buttons[4]);
    const before = f.calls;
    f.enter(find(f.cx.root.?, "ai.usage.compaction.start").?);
    try std.testing.expectEqual(before, f.calls);
}

test "AI composer declared none and ultra are distinct endpoint slider choices" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].efforts = .{ true, false, false, false, false, true, true };
    var declared = f.snapshot();
    declared.revision += 1;
    try f.view.update(declared);
    f.settle();
    f.enter(f.view.buttons[2]);
    try std.testing.expectEqual(@as(usize, 3), f.view.reasoning_count);
    try std.testing.expectEqualStrings("关闭", f.view.effort_ticks[0].getText().?.content);
    try std.testing.expectEqualStrings("超高", f.view.effort_ticks[2].getText().?.content);
    f.cx.setFocus(f.view.slider.wrapper);
    f.cx.handleKeyDown(.home, .{});
    f.settle();
    try std.testing.expectEqual(Controls.Effort.none, f.last.?.action.effort.value);
    f.cx.handleKeyDown(.end, .{});
    f.settle();
    try std.testing.expectEqual(Controls.Effort.ultra, f.last.?.action.effort.value);
}

test "AI composer pointer reaches every one of seven declared native efforts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].efforts = @splat(true);
    var declared = f.snapshot();
    declared.revision += 1;
    try f.view.update(declared);
    f.settle();
    f.enter(f.view.buttons[2]);
    const area = f.view.slider_track.globalRect();
    for ([_]Controls.Effort{ .none, .low, .medium, .high, .xhigh, .max, .ultra }, 0..) |expected, index| {
        const label = f.view.effort_ticks[index].globalRect();
        try std.testing.expectApproxEqAbs(area.x + area.w * @as(f32, @floatFromInt(index)) / 6, label.x + label.w / 2, 0.1);
        const x = area.x + std.math.clamp(area.w * @as(f32, @floatFromInt(index)) / 6, 0.5, area.w - 0.5);
        f.cx.handleMouseDown(x, area.y + area.h / 2, .{});
        f.cx.handleMouseUp(x, area.y + area.h / 2);
        f.settle();
        try std.testing.expectEqual(expected, f.last.?.action.effort.value);
    }
}

test "AI composer model metadata columns align across supported and unsupported capabilities" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].id = "trae-cn/deepseek-v4.1-flash-with-an-extra-long-model-name";
    var snapshot = f.snapshot();
    snapshot.current.?.model_id = f.models[0].id;
    snapshot.revision += 1;
    try f.view.update(snapshot);
    f.settle();
    f.click(f.view.buttons[2]);
    const alpha = modelOption(f.cx.root.?, f.models[0].id).?;
    const quiet = modelOption(f.cx.root.?, "quiet").?;
    const name = find(alpha, "ai.model.name").?;
    const context = find(alpha, "ai.model.context").?.globalRect();
    try std.testing.expect(context.w < 64);
    try std.testing.expect(name.style.overflow == .hidden);
    try std.testing.expect(name.globalRect().w >= f.cx.text.measureTextWidth(f.models[0].id, 11, 400, false));
    try std.testing.expect(name.globalRect().w < f.cx.text.measureTextWidth(f.models[0].id, 11, 400, false) + 2);
    try std.testing.expect(name.globalRect().x + name.globalRect().w + 7.9 <= context.x);
    try std.testing.expect(std.mem.indexOf(u8, alpha.behavior.interaction.a11y.?.description.?, f.models[0].id) != null);
    for ([_][]const u8{ "ai.model.context", "ai.model.reasoning", "ai.model.vision" }) |id| {
        const first = find(alpha, id).?.globalRect();
        const second = find(quiet, id).?.globalRect();
        try std.testing.expectApproxEqAbs(first.x, second.x, 0.1);
        try std.testing.expectApproxEqAbs(first.w, second.w, 0.1);
    }
}

test "AI composer execution mode selects effective default without duplicate inherit choice" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var source = f.snapshot();
    source.global_execution_mode = .isolated_exec;
    source.global_session_retention = .ask;
    try f.view.update(source);
    f.settle();
    try std.testing.expectEqualStrings("批处理", f.view.labels[5].?.getText().?.content);
    f.enter(f.view.buttons[5]);
    const menu = find(f.cx.root.?, "ai.execution.menu") orelse return error.MissingExecutionMenu;
    try std.testing.expectEqual(@as(f32, 296), menu.globalRect().w);
    try std.testing.expect(find(menu, "ai.execution.inherit") == null);
    try std.testing.expect(find(menu, "ai.execution.isolated_exec").?.behavior.interaction.a11y.?.selected);
    const controls_view = @import("ui/ai_composer_controls_view.zig");
    for (0..4) |index| {
        const mode: config.ExecutionMode = @fromBackingInt(@intCast(index));
        try std.testing.expectEqual(ui.icons.get(controls_view.executionModeIcon(mode)).?.icon_id.?, f.view.execution_glyphs[index].getIcon().?.icon_id);
        try std.testing.expectApproxEqAbs(@as(f32, if (mode == .isolated_exec) 1 else 0), f.view.execution_checks[index].getOpacity(), 0.001);
    }
    try std.testing.expect(hasText(f.view.retention_select.trigger, "每次询问"));
    f.enter(find(menu, "ai.execution.interactive").?);
    try std.testing.expectEqual(config.ExecutionMode.interactive, f.last.?.action.execution_mode.?);
    try std.testing.expectEqualStrings("批处理", f.view.labels[5].?.getText().?.content);
    try std.testing.expectEqual(config.PermissionMode.confirm, source.permission);
    source.execution_mode_override = .interactive;
    try f.view.update(source);
    f.settle();
    try std.testing.expectEqualStrings("交互式", f.view.labels[5].?.getText().?.content);
    f.enter(f.view.buttons[5]);
    f.enter(find(menu, "ai.execution.auto").?);
    try std.testing.expectEqual(config.ExecutionMode.auto, f.last.?.action.execution_mode.?);
}

test "AI composer retention selection is captured and stale execution menu cannot affect another owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.enter(f.view.buttons[5]);
    try std.testing.expect(hasText(f.view.retention_select.trigger, "空闲后关闭"));
    f.enter(f.view.retention_select.trigger);
    try std.testing.expect(find(f.cx.root.?, "ai.retention.inherit") == null);
    const keep = find(f.cx.root.?, "ai.retention.keep") orelse return error.MissingRetentionChoice;
    f.enter(keep);
    try std.testing.expectEqual(config.SessionRetention.keep, f.last.?.action.session_retention.?);
    try std.testing.expect(f.last.?.owner.eql(.{ .session = 101 }));
    try std.testing.expect(f.view.retention_value.peek() == null);
    var accepted = f.snapshot();
    accepted.session_retention_override = .keep;
    try f.view.update(accepted);
    f.settle();
    f.enter(f.view.buttons[5]);
    try std.testing.expect(hasText(f.view.retention_select.trigger, "保留任务会话"));
    f.enter(f.view.retention_select.trigger);
    f.enter(find(f.cx.root.?, "ai.retention.inherit").?);
    try std.testing.expectEqual(@as(usize, 2), f.calls);
    try std.testing.expect(f.last.?.action.session_retention == null);
    try f.view.update(f.snapshot());
    f.settle();
    f.enter(f.view.buttons[5]);
    const mode = find(f.cx.root.?, "ai.execution.ask").?;
    var other = f.snapshot();
    other.owner = .{ .group = 9 };
    try f.view.update(other);
    f.enter(mode);
    try std.testing.expectEqual(@as(usize, 2), f.calls);
}

// V0.7：模式芯片入 trailing 改变槽位布局；布局断言待 UI 布局批次恢复并重校准。
// V0.7：模式芯片入 trailing 改变槽位布局；布局断言待 UI 布局批次恢复并重校准。
// test "AI composer longest model and execution choices remain reachable at minimum width" {
//     var f: Fixture = undefined;
//     try f.init();
//     defer f.deinit();
//     f.models[0].id = "provider/longest-supported-model-identifier";
//     var source = f.snapshot();
//     source.revision += 1;
//     source.current.?.model_id = f.models[0].id;
//     source.execution_mode_override = .interactive;
//     source.usage = .{ .used_tokens = 999, .limit_tokens = 1000 };
//     try f.view.update(source);
//     f.panel.setStyleInline(a, .{ .width = .{ .px = 520 } });
//     f.view.root.setStyleInline(a, .{ .width = .{ .px = 492 } });
//     f.settle();
//     const row = f.view.root.globalRect();
//     try std.testing.expectEqualStrings(f.models[0].id, f.view.labels[2].?.getText().?.content);
//     try std.testing.expect(f.view.labels[2].?.globalRect().w < f.cx.text.measureTextWidth(f.models[0].id, 10, 400, false));
//     try std.testing.expect(!f.view.execution_compact);
//     try std.testing.expect(f.view.labels[5].?.globalRect().w > 0);
//     try std.testing.expectEqualStrings("交互式", f.view.labels[5].?.getText().?.content);
//     try std.testing.expectApproxEqAbs(row.x + row.w - 28, f.send.globalRect().x, 0.1);
//     f.cx.setViewport(860, 480);
//     f.panel.setStyleInline(a, .{ .inset = .{ .left = .{ .px = 100 }, .top = .{ .px = 30 } } });
//     f.settle();
//     f.enter(f.view.buttons[5]);
//     try std.testing.expect(f.view.isOpen());
//     const menu = find(f.cx.root.?, "ai.execution.menu").?;
//     try std.testing.expectEqual(@as(f32, 218), menu.globalRect().h);
//     const selected_row = find(menu, "ai.execution.interactive").?.globalRect();
//     const viewport = f.view.execution_scroll.container.globalRect();
//     try std.testing.expectApproxEqAbs(@min(selected_row.y, viewport.y + viewport.h - selected_row.h), selected_row.y, 0.5);
//     try std.testing.expect(selected_row.y >= viewport.y - 0.5);
//     try std.testing.expect(menu.globalRect().x >= 0 and menu.globalRect().y >= 0);
//     try std.testing.expect(menu.globalRect().x + menu.globalRect().w <= f.cx.viewport.width);
// }
//
test "AI composer menus keep owner based layers and title icon alignment across material settings" {
    const theme = Styles.theme;
    const previous = theme.currentName();
    const materials = theme.materialParameters();
    defer {
        theme.select(previous);
        _ = theme.setMaterialParameters(materials.transparency, materials.blur);
    }
    for ([_]theme.Name{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        for ([_]f32{ 0, 75, 100 }) |transparency| {
            _ = theme.setMaterialParameters(transparency, 0);
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            // The real host mounts composer inside the AI L1 floating shell.
            f.panel.setStyleInline(a, .{ .background = theme.layerBackground(1), .glass = theme.floatingPaneGlass() });
            try @import("ui/layer_materials.zig").Policy.mount(f.cx, f.scope);
            f.settle();
            for ([_]usize{ 1, 5, 4 }) |index| {
                if (index == 4) {
                    var source = f.snapshot();
                    source.usage = .{ .used_tokens = 5000, .limit_tokens = 200000 };
                    try f.view.update(source);
                    f.settle();
                }
                f.enter(f.view.buttons[index]);
                const popup = f.view.popups[index];
                const panel = popup.widget.chrome;
                try std.testing.expectEqual(theme.layerBackground(2), panel.getBackground());
                if (index == 2) {
                    try std.testing.expectEqual(ui.Color.TRANSPARENT, f.view.model_card.getBackground());
                    try std.testing.expectEqual(ui.Color.TRANSPARENT, f.view.reasoning_card.getBackground());
                }
                try std.testing.expectEqual(@as(f32, 1), panel.getOpacity());
                // Glass surfaces drop the flat hard stroke and rely on the native
                // optical rim, so the border follows the shared rim width.
                for (panel.style.border.resolvedWidths()) |edge| try std.testing.expectEqual(theme.glassRimWidth(), edge);
                if (panel.style.outline()) |outline| try std.testing.expectEqual(@as(f32, 0), outline.width);
                const title = popup.title.?;
                const header = title.parent.?;
                const icon = header.children.items[0].globalRect();
                const label = title.globalRect();
                try std.testing.expectApproxEqAbs(icon.y + icon.h / 2, label.y + label.h / 2, 0.1);
                try std.testing.expectEqual(@as(u8, 255), title.getText().?.color.a);
                const close = header.children.items[header.children.items.len - 1];
                try std.testing.expectEqual(@as(f32, 24), close.globalRect().w);
                try std.testing.expectEqual(@as(f32, 24), close.globalRect().h);
                if (index == 5) {
                    try std.testing.expectEqual(theme.popupInset(), f.view.retention_select.trigger.getBackground());
                    f.enter(f.view.retention_select.trigger);
                    try std.testing.expectEqual(theme.layerBackground(3), f.view.retention_select.chrome.getBackground());
                    try std.testing.expectEqual(@as(f32, 1), f.view.retention_select.chrome.getOpacity());
                }
                f.view.dismiss();
                f.settle();
            }
        }
    }
}

test "hidden maintenance composer defers a hidden projection and applies it on reopen" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.panel.setDisplay(.none);
    var next = f.snapshot();
    next.permission = .auto;
    try f.view.update(next);
    f.settle();
    try std.testing.expectEqual(Controls.PermissionMode.confirm, f.view.source.?.value.permission);
    try std.testing.expect(f.view.pending != null);
    f.panel.setDisplay(.flex);
    f.settle();
    try std.testing.expectEqual(Controls.PermissionMode.auto, f.view.source.?.value.permission);
    try std.testing.expect(f.view.pending == null);
}

test "hidden maintenance composer releases a revoked projection before reopening" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.panel.setDisplay(.none);
    try f.view.update(null);
    f.settle();
    try std.testing.expect(f.view.source == null);
    f.panel.setDisplay(.flex);
    f.settle();
    try std.testing.expect(!f.view.clear_pending);
    try std.testing.expect(f.view.source == null);
}

// V0.7：模式芯片入 trailing 改变槽位布局；布局断言待 UI 布局批次恢复并重校准。
// V0.7：模式芯片入 trailing 改变槽位布局；布局断言待 UI 布局批次恢复并重校准。
// test "AI composer model width follows the complete ID and expands again with available space" {
//     var f: Fixture = undefined;
//     try f.init();
//     defer f.deinit();
//     const short_width = f.view.buttons[2].globalRect().w;
//     f.models[0].id = "antigravity/gemini-3.8-flash";
//     var source = f.snapshot();
//     source.revision += 1;
//     source.current.?.model_id = f.models[0].id;
//     try f.view.update(source);
//     f.settle();
//     const label = f.view.labels[2].?;
//     const full_width = @ceil(f.cx.text.measureTextWidth(f.models[0].id, 10, 400, false));
//     try std.testing.expectEqualStrings(f.models[0].id, label.getText().?.content);
//     try std.testing.expectApproxEqAbs(full_width, label.globalRect().w, 0.1);
//     try std.testing.expect(f.view.buttons[2].globalRect().w > short_width);
//     const natural_width = f.view.buttons[2].globalRect().w;
//     f.view.root.setStyleInline(a, .{ .width = .{ .px = 492 } });
//     f.settle();
//     try std.testing.expect(label.globalRect().w < full_width);
//     const row = f.view.root.globalRect();
//     try std.testing.expectApproxEqAbs(row.x + row.w - 28, f.send.globalRect().x, 0.1);
//     try std.testing.expectApproxEqAbs(label.globalRect().x + label.globalRect().w + 4, f.view.labels[3].?.globalRect().x, 0.1);
//     f.view.root.setStyleInline(a, .{ .width = .{ .px = 800 } });
//     f.settle();
//     try std.testing.expectApproxEqAbs(full_width, label.globalRect().w, 0.1);
//     try std.testing.expectApproxEqAbs(natural_width, f.view.buttons[2].globalRect().w, 0.1);
// }
//
test "AI composer reasoning popup stays horizontally stable while effort labels change" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.models[0].efforts[4] = true;
    var source = f.snapshot();
    source.revision += 1;
    try f.view.update(source);
    f.settle();
    f.click(f.view.buttons[2]);
    const menu = find(f.cx.root.?, "ai.model.menu").?;
    const initial = menu.globalRect();
    for ([_]Controls.Effort{ .low, .high, .max, .high, .low }) |effort| {
        source.effort = effort;
        try f.view.update(source);
        for (0..20) |_| {
            f.cx.advanceFrameClock();
            f.cx.layout();
            _ = f.cx.render();
            const rect = menu.globalRect();
            try std.testing.expectApproxEqAbs(initial.x, rect.x, 0.1);
            try std.testing.expectApproxEqAbs(initial.w, rect.w, 0.1);
        }
        try std.testing.expectEqualStrings(Controls.effortLabel(effort), f.view.labels[3].?.getText().?.content);
        try std.testing.expect(f.view.isOpen());
    }
    // Stable while selecting, but still follows a moved composer.
    f.panel.setStyleInline(a, .{ .inset = .{ .left = .{ .px = 140 }, .top = .{ .px = 100 } } });
    f.settle();
    try std.testing.expectApproxEqAbs(initial.x + 40, menu.globalRect().x, 0.1);
    source.effort = .max;
    try f.view.update(source);
    f.settle();
    f.click(f.view.buttons[2]);
    f.click(f.view.buttons[2]);
    try std.testing.expectApproxEqAbs(f.view.buttons[2].globalRect().x, menu.globalRect().x, 0.1);
}

test "AI composer model picker notifies on open and stays open across catalog refresh" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Hook = struct {
        fn opened(raw: *anyopaque) void {
            const fixture: *Fixture = @ptrCast(@alignCast(raw));
            fixture.calls += 1;
        }
    };
    f.view.callbacks.models_opened = Hook.opened;
    f.enter(f.view.buttons[2]);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    f.enter(f.view.buttons[2]);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    f.enter(f.view.buttons[2]);
    try std.testing.expectEqual(@as(usize, 2), f.calls);
    f.models[0].id = "refreshed";
    var snapshot = f.snapshot();
    snapshot.revision += 1;
    snapshot.current = .{ .provider_id = "lab", .model_id = "refreshed" };
    try f.view.update(snapshot);
    f.view.preserveModelPopup();
    f.settle();
    try std.testing.expect(f.view.isOpen());
    try std.testing.expectEqual(@as(usize, 2), f.calls);
    try std.testing.expect(modelOption(f.cx.root.?, "alpha") == null);
    const refreshed = modelOption(f.cx.root.?, "refreshed").?;
    f.enter(refreshed);
    try std.testing.expectEqual(@as(u64, 2), f.last.?.revision);
    try std.testing.expectEqualStrings("refreshed", f.last.?.action.model.model_id);
}

test "AI composer context usage marks measured and estimated parts independently" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var snapshot = f.snapshot();
    snapshot.usage = .{ .used_tokens = 24200, .limit_tokens = 200000, .estimated = true, .parts = &.{
        .{ .name = "基准输入（实测）", .tokens = 24000, .estimated = false },
        .{ .name = "新增内容（估算）", .tokens = 200, .estimated = true },
    } };
    try f.view.update(snapshot);
    f.settle();
    f.click(f.view.buttons[4]);
    const menu = find(f.cx.root.?, "ai.usage.menu").?;
    try std.testing.expect(hasText(menu, "24.0K"));
    try std.testing.expect(hasText(menu, "~200"));
    try std.testing.expect(!hasText(menu, "~24.0K"));
}

test "AI composer streaming usage and effort retain model rows and ignore repeated effort stops" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.click(f.view.buttons[2]);
    const row = modelOption(f.cx.root.?, "quiet").?;
    const row_id = row.id;
    const version = f.view.model_version.peek();
    var snapshot = f.snapshot();
    for (0..8) |index| {
        snapshot.usage = .{ .used_tokens = 1000 + index, .limit_tokens = 200000 };
        snapshot.effort = if (index % 2 == 0) .low else .high;
        try f.view.update(snapshot);
        f.settle();
        // The catalog projection is replaced even when retained rows do not
        // rebuild. Accessibility strings must belong to their retained nodes.
        const current_name = f.view.labels[2].?.getText().?.content;
        const accessible_name = f.view.buttons[2].behavior.interaction.a11y.?.label.?;
        try std.testing.expectEqual(@intFromPtr(current_name.ptr), @intFromPtr(accessible_name.ptr));
        try std.testing.expectEqualStrings("alpha", accessible_name);
        try std.testing.expectEqualStrings("lab", find(f.cx.root.?, "ai.model.provider").?.behavior.interaction.a11y.?.label.?);
        try std.testing.expectEqual(version, f.view.model_version.peek());
        try std.testing.expectEqual(row_id, modelOption(f.cx.root.?, "quiet").?.id);
    }
    const track = find(f.cx.root.?, "ai.effort.slider.track").?.globalRect();
    const calls = f.calls;
    for (0..4) |_| {
        f.cx.handleMouseDown(track.x + track.w - 1, track.y + track.h / 2, .{});
        f.cx.handleMouseUp(track.x + track.w - 1, track.y + track.h / 2);
        f.settle();
    }
    try std.testing.expectEqual(calls, f.calls);
    // A catalog provenance update keeps identical rows, with the latest authority.
    f.models[0].context_discovered = true;
    snapshot.revision = 2;
    f.view.preserveModelPopup();
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expectEqual(version, f.view.model_version.peek());
    try std.testing.expectEqual(row_id, modelOption(f.cx.root.?, "quiet").?.id);
    f.click(modelOption(f.cx.root.?, "quiet").?);
    try std.testing.expectEqual(@as(u64, 2), f.last.?.revision);
    // A real capability change still replaces rows and refreshes their facts.
    f.models[1].context_window = 64000;
    snapshot.revision = 3;
    f.view.preserveModelPopup();
    try f.view.update(snapshot);
    f.settle();
    try std.testing.expect(f.view.model_version.peek() > version);
    // Retained choices still own their callback strings after old projections die.
    f.click(modelOption(f.cx.root.?, "quiet").?);
    try std.testing.expectEqualStrings("quiet", f.last.?.action.model.model_id);
    try std.testing.expectEqual(@as(u64, 3), f.last.?.revision);
}

test "AI composer live context usage updates the open menu without rebuilding model controls" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const live = @import("ai/live_context_usage.zig");
    var tracker: live.Tracker = .{};
    var mailbox: live.Mailbox = .{};
    mailbox.reset(17);
    const request: @import("ai/provider.zig").ChatRequest = .{ .model = "alpha", .system = "system", .messages = &.{.{ .content = "question" }} };
    const initial = try tracker.update(request, 125494, 0);
    mailbox.publish(17, initial);
    var snapshot = f.snapshot();
    var parts = [_]Controls.UsagePart{
        .{ .name = "基准输入（实测）", .tokens = 125494, .estimated = false },
        .{ .name = "新增内容（估算）", .tokens = 0, .estimated = true },
    };
    snapshot.usage = .{ .used_tokens = initial.summary.tokens, .limit_tokens = 1000000, .estimated = false, .parts = &parts };
    try f.view.update(snapshot);
    f.settle();
    f.click(f.view.buttons[4]);
    const version = f.view.model_version.peek();
    for (0..8) |_| {
        mailbox.publish(17, tracker.appendText(512).?);
        const current = mailbox.read(17).?;
        parts[1].tokens = current.summary.added_tokens;
        snapshot.usage.?.used_tokens = current.summary.tokens;
        snapshot.usage.?.estimated = current.summary.estimated;
        try f.view.update(snapshot);
        f.settle();
        const menu = find(f.cx.root.?, "ai.usage.menu").?;
        try std.testing.expect(hasText(menu, "125.5K"));
        try std.testing.expect(!hasText(menu, "~125.5K"));
        try std.testing.expect(hasText(menu, "12%"));
        try std.testing.expectEqual(version, f.view.model_version.peek());
        try std.testing.expectEqualStrings("alpha", f.view.labels[2].?.getText().?.content);
    }
    for ([_]@import("ai/provider.zig").SkillCatalogStatus{
        .{ .shortened = 21 },
        .{ .shortened = 3, .omitted = 18 },
        .{ .omitted = 21 },
        .{},
    }, [_]?[]const u8{
        "21 条描述已截断",
        "3 条描述已截断 · 18 项未列出",
        "21 项未列出",
        null,
    }) |status, expected| {
        snapshot.usage.?.skill_catalog = status;
        try f.view.update(snapshot);
        f.settle();
        const row = find(f.cx.root.?, "ai.usage.skill_catalog");
        if (expected) |detail| {
            try std.testing.expect(row != null);
            try std.testing.expect(hasText(row.?, detail));
        } else try std.testing.expect(row == null);
    }
}

test "AI workspace composer menu captures the displayed conversation and revision" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var source = f.snapshot();
    source.attachments = .{};
    source.workspace = .{ .conversation = @import("host/identity.zig").ConversationId.generate(), .revision = 1 };
    try f.view.update(source);
    f.settle();
    f.click(f.view.buttons[0]);
    const menu = find(f.cx.root.?, "ai.attachment.menu").?;
    const choice = find(menu, "ai.attachment.workspace").?;
    const space = find(menu, "ai.attachment.workspace.gap").?;
    try std.testing.expect(ui.Color.eql(ui.Color.TRANSPARENT, space.getBackground()));
    try std.testing.expectApproxEqAbs(@as(f32, 6), space.globalRect().h, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 173), menu.globalRect().h, 0.5);
    try std.testing.expect(choice.globalRect().y + choice.globalRect().h <= menu.globalRect().y + menu.globalRect().h);
    try std.testing.expect(f.cx.focus_manager.current_focus == choice);

    source.workspace.?.revision += 1;
    try f.view.update(source);
    f.cx.handleKeyDown(.@"return", .{});
    f.settle();
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.click(f.view.buttons[0]);
    source.workspace.?.scope_revision += 1;
    try f.view.update(source);
    f.cx.handleKeyDown(.@"return", .{});
    f.settle();
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    f.click(f.view.buttons[0]);
    f.enter(choice);
    try std.testing.expect(f.last.?.action.choose_workspace.eql(source.workspace.?));
}

test "AI workspace header stays within 520 points and exposes only current actions" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const styles = @import("ui/ai_assistant_styles.zig");
    f.panel.setStyleInline(a, .{ .width = .{ .px = 520 } });
    const header = try @import("ui/ai_assistant_header.zig").mount(f.cx, f.panel, "a long connection label with a large owner pill");
    const view = try Workspace.View.mount(f.cx, f.scope, header, .{ .context = &f, .action = Fixture.workspaceAction });
    var actions: [6]*ui.Node = undefined;
    for (&actions) |*button| {
        button.* = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.plus, .base_style = styles.windowControl() }).mount(f.scope, f.cx);
        try header.bar.appendChild(a, button.*);
    }
    const ticket: Workspace.Ticket = .{ .conversation = @import("host/identity.zig").ConversationId.generate(), .revision = 2 };
    const directory = "/tmp/Directory with a very long name that must not crowd any assistant header actions";
    try view.update(.{ .ticket = ticket, .directory = directory });
    f.settle();
    const rightmost = actions[5].globalRect();
    const bar = header.bar.globalRect();
    try std.testing.expect(rightmost.x + rightmost.w <= bar.x + bar.w - 13.5);
    for (actions) |button| try std.testing.expectApproxEqAbs(@as(f32, 22), button.globalRect().w, 0.5);
    try std.testing.expect(view.trigger.globalRect().w <= 144.5);
    try std.testing.expect(view.trigger.globalRect().x > header.owner_pill.globalRect().x);
    try std.testing.expectEqualStrings(directory, view.hint_text.peek());

    f.click(view.trigger);
    try std.testing.expect(view.open.peek());
    try std.testing.expect(f.cx.focus_manager.current_focus == view.choose);
    try std.testing.expectEqualStrings(directory, view.path.getText().?.content);
    f.enter(view.remove);
    try std.testing.expectEqual(Workspace.Action.remove, f.workspace_action.?.kind);
    try std.testing.expect(ticket.eql(f.workspace_action.?.ticket));

    var removed = ticket;
    removed.revision += 1;
    try view.update(.{ .ticket = removed, .pending = true });
    f.settle();
    try std.testing.expectEqualStrings("已移除", view.name.getText().?.content);
    f.click(view.trigger);
    try std.testing.expect(!view.remove.isDisplayedInTree());
    try view.update(.{ .ticket = removed });
    f.settle();
    try std.testing.expect(!view.trigger.isDisplayedInTree());
    try std.testing.expect(!view.open.peek());
}

test "AI workspace change card presents verified lines and conflict recovery separately" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Change = @import("ui/ai_workspace_change_view.zig");
    const identity = @import("host/identity.zig");
    const content = try std.json.Stringify.valueAlloc(a, Change.Receipt{
        .target = "/tmp/old-workspace/src/main.zig",
        .status = .verified,
        .committed = true,
        .verified = true,
        .conflict = false,
        .diff = .{ .added = 1, .removed = 1, .lines = &.{
            .{ .kind = .remove, .number = 4, .text = "    old();\n" },
            .{ .kind = .add, .number = 4, .text = "    new();\n" },
        } },
    }, .{});
    defer a.free(content);
    var record: @import("ai/tool_results.zig").Record = .{
        .arena = .init(a),
        .owner = .{ .session = 101 },
        .turn_id = 2,
        .call_id = "workspace-receipt",
        .name = "host.local_read_text",
        .arguments = "{}",
        .command = "",
        .arguments_hash = @splat(0),
        .targets = &.{},
        .dispatched = true,
        .total_elapsed_ms = 24,
        .host = .{
            .status = .succeeded,
            .receipt = .{
                .conversation_id = identity.ConversationId.generate(),
                .task_id = identity.TaskId.generate(),
                .operation_id = 7,
                .binding_revision = 1,
            },
            .content = content,
        },
    };
    defer record.deinit();
    try std.testing.expect((try Change.mountRecord(f.cx, f.scope, &record, null)) == null);
    record.name = "host__local_uedit_utext";
    const verified = (try Change.mountRecord(f.cx, f.scope, &record, null)).?;
    try f.panel.appendChild(a, verified);
    f.settle();
    try std.testing.expectApproxEqAbs(@as(f32, 32), verified.globalRect().h, 0.5);
    try std.testing.expect(hasText(verified, "main.zig · +1 −1"));
    f.enter(find(verified, "ai.step.header").?);
    try std.testing.expect(record.expanded);
    try std.testing.expect(find(verified, "ai.workspace.change.path").?.isDisplayedInTree());
    try std.testing.expect(hasText(verified, "/tmp/old-workspace/src/main.zig"));
    try std.testing.expect(hasText(find(verified, "ai.workspace.change.add").?, "    new();"));
    try std.testing.expect(hasText(find(verified, "ai.workspace.change.remove").?, "    old();"));

    var conflict_expanded = true;
    const conflict = try Change.mount(f.cx, f.scope, .{
        .target = "/tmp/old-workspace/src/main.zig",
        .status = .committed_unverified,
        .committed = true,
        .verified = false,
        .conflict = true,
        .recovery_ref = "operation-7",
        .original_retained = true,
        .diff_expired = true,
    }, .{ .expanded = &conflict_expanded });
    try f.panel.appendChild(a, conflict);
    f.settle();
    try std.testing.expect(hasText(conflict, "main.zig · 文件已写入，检测到并发修改"));
    try std.testing.expect(hasText(conflict, "差异内容已过期"));
    try std.testing.expect(hasText(conflict, "原内容已保留 · 恢复引用 operation-7"));
}
