//! Production Popover material checks; no native window is started.
const std = @import("std");
const ui = @import("ui");
const controls = @import("ui/ai_composer_controls_view.zig");
const layers = @import("ui/background_layers.zig");
const theme = @import("ui/app_theme.zig");
const assets = @import("config/background_asset.zig");
const shell = @import("ui/shell_styles.zig");

fn frame(cx: *ui.Cx) []const ui.DisplayItem {
    for (0..20) |_| {
        cx.advanceFrameClock();
        _ = cx.render();
    }
    return cx.render();
}
fn action(_: *anyopaque, _: controls.Envelope) !void {}
fn find(node: *ui.Node, id: u64) ?*ui.Node {
    if (node.id == id) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}
fn contains(rect: ui.ComputedRect, x: f32, y: f32) bool {
    return x > rect.x and y > rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

test "AI sessions retained native rows follow every builtin theme publication" {
    const Sessions = @import("ui/ai_sessions_view.zig");
    const parameters = theme.materialParameters();
    defer _ = theme.setMaterialParameters(parameters.transparency, parameters.blur);
    _ = theme.setMaterialParameters(50, 24);
    const previous = theme.currentName();
    defer theme.select(previous);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1000, 700);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    try @import("ui/layer_materials.zig").Policy.mount(cx, scope);
    const assistant = try ui.boxStyled(cx, @import("ui/ai_assistant_styles.zig").panel, .{});
    try cx.root.?.appendChild(a, assistant);
    const anchor = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } }, .{});
    try assistant.appendChild(a, anchor);
    var context: u8 = 0;
    const callbacks = struct {
        fn ignore(_: *anyopaque, _: u64) void {}
    };
    const list = try Sessions.View.mount(cx, scope, anchor, .{ .context = &context, .select = callbacks.ignore, .request_close = callbacks.ignore, .remove = callbacks.ignore });
    try assistant.appendChild(a, list.root);
    try std.testing.expect(list.badge.style.display == .none);
    try list.updateBoundCount(12);
    try std.testing.expectEqualStrings("12", list.badge.getText().?.content);
    try std.testing.expect(list.badge.style.display == .flex);
    try list.show(&.{ .{ .id = 1, .title = "等待审批", .owner = "当前终端", .active = true, .phase = .approval }, .{ .id = 2, .title = "正在运行", .owner = "当前终端", .phase = .running } });
    const row = findTestId(list.content, "ai.session.row.1").?;
    const publication = try cx.bindState(shell.ThemePublication, .{});
    for (@import("config/theme_presets.zig").ids) |id| {
        theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(id));
        publication.publish(cx, theme.widgetTheme(theme.currentName()));
        _ = frame(cx);
        try std.testing.expect(list.open.peek());
        try std.testing.expectEqual(row, findTestId(list.content, "ai.session.row.1").?);
        try std.testing.expectEqual(theme.layerBackground(2), list.chrome.getBackground());
        try std.testing.expectEqual(ui.Color.TRANSPARENT, list.badge.getBackground());
        try std.testing.expectEqual(theme.current().accent_ink, list.badge.getText().?.color);
        try std.testing.expectEqual(@as(f32, 24), list.chrome.style.backdrop_blur());
        try std.testing.expectEqual(ui.Color.TRANSPARENT, list.surface.getBackground());
        try std.testing.expectEqual(theme.current().warn_ink, findTestId(list.content, "ai.session.status.approval").?.getIcon().?.tint);
        try std.testing.expectEqual(theme.current().accent_ink, findTestId(list.content, "ai.session.status.running").?.getIcon().?.tint);
    }
    try list.updateBoundCount(0);
    try std.testing.expect(list.badge.style.display == .none);
}

test "production AI permission popover reveals the single global material in the final paint stream" {
    const saved_parameters = theme.materialParameters();
    defer _ = theme.setMaterialParameters(saved_parameters.transparency, saved_parameters.blur);
    _ = theme.setMaterialParameters(75, 24);
    const old_name = theme.currentName();
    const old_material = theme.materialVisible();
    defer {
        theme.select(old_name);
        _ = theme.setMaterialVisible(old_material);
    }
    theme.select(.dark);
    _ = theme.setMaterialVisible(false);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const source = try layers.View.mount(cx, scope);
    try cx.root.?.appendChild(a, source.root);
    const publication = try cx.bindState(shell.ThemePublication, .{});
    publication.publish(cx, theme.widgetTheme(.dark));
    const parent = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 100 }, .top = .{ .px = 100 } }, .width = .{ .px = 600 }, .height = .{ .px = 420 }, .background = theme.current().overlay }, .{});
    try cx.root.?.appendChild(a, parent);
    try source.isolate(scope, parent);
    var context: u8 = 0;
    const view = try controls.View.mount(cx, scope, .{ .context = &context, .action = action });
    view.root.setStyleInline(a, .{ .position = .absolute, .inset = .{ .left = .{ .px = 14 }, .top = .{ .px = 384 } }, .width = .{ .px = 572 } });
    try parent.appendChild(a, view.root);
    try view.update(.{ .owner = .{ .session = 1 }, .revision = 1 });
    for (view.popups) |popup| try source.isolate(popup.widget.scope, popup.widget.chrome);
    _ = frame(cx);
    _ = theme.setMaterialVisible(true);
    publication.publish(cx, theme.widgetTheme(.dark));
    parent.setBackground(theme.current().overlay);
    const material: assets.Materials = .{ .background = .{ .enabled = true, .path = "/fixture", .fit = .fill, .transparency = 35 } };
    try source.update(.{ .id = 777, .width = 2, .height = 2 }, material, 1440, 900);
    _ = frame(cx);
    cx.setFocus(view.buttons[1]);
    cx.handleKeyDown(.@"return", .{});
    const items = frame(cx);
    const popup = view.popups[1];
    try std.testing.expect(popup.widget.open.?.peek());
    for (popup.widget.chrome.children.items) |child| try std.testing.expect(!layers.isSurface(child));
    try std.testing.expectEqual(theme.current().overlay, popup.widget.chrome.getBackground());
    const rect = popup.widget.chrome.globalRect();
    var projected: usize = 0;
    var image_order: ?usize = null;
    var after_image_fills: usize = 0;
    var opaque_after_image: usize = 0;
    for (items, 0..) |item, index| switch (item) {
        .image_quad => |q| if (q.texture_id == 777) {
            projected += 1;
            image_order = index;
        },
        .fill_rect => |fill| if (image_order != null) {
            const node = find(cx.root.?, fill.header.node_id) orelse continue;
            if (!node.isDescendantOf(popup.widget.chrome)) continue;
            if (contains(node.globalRect(), rect.x + rect.w / 2, rect.y + rect.h / 2)) {
                after_image_fills += 1;
                if (fill.color.a == 255) opaque_after_image += 1;
            }
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), projected);
    try std.testing.expect(image_order != null);
    try std.testing.expectEqual(@as(usize, 0), opaque_after_image);
    try std.testing.expect(after_image_fills > 0);
}

test "production bottom More retains global material through row rebuild and reopen" {
    const old_name = theme.currentName();
    const old_material = theme.materialVisible();
    defer {
        theme.select(old_name);
        _ = theme.setMaterialVisible(old_material);
    }
    theme.select(.dark);
    _ = theme.setMaterialVisible(true);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const source = try layers.View.mount(cx, scope);
    try cx.root.?.appendChild(a, source.root);
    const trigger = try ui.widgets.Button(.{ .a11y_label = "更多终端状态" }).mount(scope, cx);
    trigger.setStyleInline(a, .{ .position = .absolute, .width = .{ .px = 26 }, .height = .{ .px = 26 }, .inset = .{ .right = .{ .px = 20 }, .bottom = .{ .px = 20 } } });
    try cx.root.?.appendChild(a, trigger);
    var context: u8 = 0;
    const view = try @import("ui/status_detail_view.zig").View.mount(cx, scope, .{ .context = &context });
    try cx.root.?.appendChild(a, view.root);
    try source.isolate(view.scope, view.chrome);
    try source.update(.{ .id = 777, .width = 2, .height = 2 }, .{ .background = .{ .enabled = true, .path = "/fixture", .fit = .fill, .transparency = 35 } }, 1440, 900);
    try view.update(.{ .owner = .{ .session = .{ .session_id = @fromBackingInt(1) } }, .owner_kind = .local, .source_revision = 1, .identity_label = "本地 · zsh", .encoding = .utf8, .grid = .{ .cols = 80, .rows = 24, .revision = 1 } });
    _ = frame(cx);
    for (view.chrome.children.items) |child| try std.testing.expect(!layers.isSurface(child));
    for (0..3) |_| {
        try view.show(.more, trigger, 860, false);
        const items = frame(cx);
        try std.testing.expect(view.open.peek());
        try std.testing.expectEqual(theme.current().overlay, view.chrome.getBackground());
        var images: usize = 0;
        var title = false;
        for (items) |item| switch (item) {
            .image_quad => |quad| if (quad.texture_id == 777) {
                images += 1;
            },
            .text_run => |run| if (std.mem.eql(u8, run.content, "更多状态")) {
                title = true;
            },
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), images);
        try std.testing.expect(title);
        view.hide();
        _ = frame(cx);
        try std.testing.expect(!view.open.peek());
    }
}

fn authSubmit(_: *anyopaque, _: @import("proto/ssh/auth_challenge.zig").RequestIdentity, _: @import("proto/ssh/auth_challenge.zig").Reply) !void {}
fn authCancel(_: *anyopaque, _: @import("proto/ssh/auth_challenge.zig").RequestIdentity) void {}

test "production auth content inherits modal and inline material across retheme without replacing secrets" {
    const previous_parameters = theme.materialParameters();
    defer _ = theme.setMaterialParameters(previous_parameters.transparency, previous_parameters.blur);
    _ = theme.setMaterialParameters(75, 16);
    const auth_view = @import("ui/auth_challenge_view.zig");
    const auth = auth_view.auth;
    const old_name = theme.currentName();
    const old_material = theme.materialVisible();
    defer {
        theme.select(old_name);
        _ = theme.setMaterialVisible(old_material);
    }
    for ([_]auth.Presentation{ .protected_form, .otp_modal }) |presentation| {
        theme.select(.dark);
        _ = theme.setMaterialVisible(false);
        const a = std.testing.allocator;
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setViewport(1440, 900);
        try cx.setTestFrameStep(16);
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        const source = try layers.View.mount(cx, scope);
        try cx.root.?.appendChild(a, source.root);
        // The connection dialog and inline form reveal the same global layer.
        const parent = try ui.box(cx, .{ .width = .{ .px = 620 }, .height = .{ .px = 620 }, .background = theme.current().overlay }, .{});
        try cx.root.?.appendChild(a, parent);
        try source.isolate(scope, parent);
        var context: u8 = 0;
        const view = try auth_view.View.mount(cx, scope, .{ .context = &context, .submit = authSubmit, .cancel = authCancel });
        try parent.appendChild(a, view.root);
        try view.setMaterial(source);
        var bridge: auth.InteractiveBridge = .{};
        _ = try bridge.offerChallenge(.{
            .key = .{ .owner = .{ .session = .{ .session_id = @fromBackingInt(9), .generation = 3 } }, .operation_id = 7, .attempt_id = 2 },
            .hop_index = 1,
            .kind = .keyboard_interactive,
            .endpoint_identity = .{ .host = "target.example", .user = "operator", .port = 2222 },
            .prompts = &.{.{ .text = "Verification code:", .echo = false }},
            .presentation = presentation,
            .presentation_config_revision = 4,
        });
        try view.show(bridge.snapshot().?);
        _ = frame(cx);
        cx.setFocus(view.fields[0].input.input_container);
        cx.handleTextInput("654321");
        const input = view.fields[0].input.state;
        const form = view.form.?;
        const chrome = if (view.modal) |modal| modal.dialog else parent;
        for (chrome.children.items) |child| try std.testing.expect(!layers.isSurface(child));
        for ([_]bool{ false, true, false }) |enabled| {
            for ([_]theme.Name{ .dark, .light }) |name| {
                theme.select(name);
                _ = theme.setMaterialVisible(enabled);
                cx.setTheme(theme.widgetTheme(name));
                parent.setBackground(theme.current().overlay);
                try view.retheme();
                try source.update(if (enabled) .{ .id = 777, .width = 2, .height = 2 } else null, .{ .background = .{ .enabled = enabled, .path = "/fixture", .fit = .fill, .transparency = 35 } }, 1440, 900);
                const items = frame(cx);
                try std.testing.expectEqual(ui.Color.TRANSPARENT, form.getBackground());
                try std.testing.expectEqual(theme.current().overlay, chrome.getBackground());
                try std.testing.expectEqual(input, view.fields[0].input.state);
                try std.testing.expectEqualStrings("654321", input.getText());
                try std.testing.expectEqual(ui.widgets.input.InputType.password, input.input_type);
                try std.testing.expect(!view.submit_disabled.peek());
                try std.testing.expect(input.focused);
                try std.testing.expectEqual(theme.states().focus, view.fields[0].input.input_container.getBackground());
                try std.testing.expectEqual(ui.Color.TRANSPARENT, view.fields[0].input.input_container.style.border.color);
                if (view.fields[0].input.input_container.style.outline()) |outline| try std.testing.expectEqual(@as(f32, 0), outline.width);
                var projected: usize = 0;
                var opaque_chrome = false;
                for (items) |item| switch (item) {
                    .image_quad => |q| {
                        if (q.texture_id == 777) projected += 1;
                    },
                    .fill_rect => |fill| {
                        // Transparent paint bookkeeping does not cover the inherited image.
                        if (fill.header.node_id == form.id) try std.testing.expectEqual(@as(u8, 0), fill.color.a);
                        if (fill.header.node_id == chrome.id and fill.color.a == 255) opaque_chrome = true;
                    },
                    else => {},
                };
                try std.testing.expectEqual(if (enabled) @as(usize, 1) else 0, projected);
                try std.testing.expect(!opaque_chrome);
            }
        }
    }
}

test "global material component roles preserve readable bubble paints and material alpha" {
    const saved_colors = theme.baseColors();
    const saved_parameters = theme.materialParameters();
    defer {
        var tokens: @import("config/theme_registry.zig").UiTokens = undefined;
        inline for (@typeInfo(@TypeOf(saved_colors)).@"struct".field_names) |field| {
            const color = @field(saved_colors, field);
            @field(tokens, field) = (@as(u32, color.r) << 24) | (@as(u32, color.g) << 16) | (@as(u32, color.b) << 8) | color.a;
        }
        theme.selectTokens(tokens);
        _ = theme.setMaterialParameters(saved_parameters.transparency, saved_parameters.blur);
    }
    const bubble = @import("ui/ai_assistant_styles.zig");
    const strip = @import("ui/ai_strip_styles.zig");
    const recent = @import("ui/ai_empty_styles.zig");
    const close = @import("ui/local_close_styles.zig");
    const sessions = @import("ui/ai_sessions_styles.zig");
    for (@import("config/theme_presets.zig").ids) |id| {
        theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(id));
        for ([_]f32{ 0, 50, 100 }) |transparency| {
            _ = theme.setMaterialParameters(transparency, transparency * 0.48);
            const c = theme.current();
            const user = bubble.userBubble(572);
            const paint = theme.userBubblePaint();
            try std.testing.expectEqual(paint.from, user.background);
            try std.testing.expectEqual(paint.from, user.gradient.?.from);
            try std.testing.expectEqual(paint.to, user.gradient.?.to);
            try std.testing.expectEqual(paint.foreground, bubble.userBubbleForeground());
            try std.testing.expectEqual(theme.layerAlpha(2), paint.from.a);
            try std.testing.expectEqual(theme.layerAlpha(2), paint.to.a);
            try std.testing.expectEqual(ui.Color.TRANSPARENT, recent.recent().background);
            const lip = strip.lip(theme.widgetTheme(theme.currentName()));
            const resting = strip.activeLip(false);
            const active = strip.activeLip(true);
            try std.testing.expectEqual(resting.background, lip.background);
            try std.testing.expectEqual(theme.chromeIslandGlass(), resting.glass.?);
            try std.testing.expect(!active.glass.?.capture_current_target);
            try std.testing.expect(active.glass.?.specular_opacity > resting.glass.?.specular_opacity);
            // Destructive actions retain a separate theme warning hue, at full fill.
            try std.testing.expectEqual(c.action_danger, close.button(112, true).background);
            try std.testing.expectEqual(c.action_danger, sessions.control(true).background);
            try std.testing.expectEqual(theme.actionForeground(c.action_danger), sessions.control(true).text_color);
        }
    }
}

fn findTestId(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
    for (node.children.items) |child| if (findTestId(child, id)) |result| return result;
    return null;
}

test "material retained tab and recorder overlays update alpha and blur independently" {
    const saved = theme.materialParameters();
    const old_name = theme.currentName();
    defer {
        _ = theme.setMaterialParameters(saved.transparency, saved.blur);
        theme.select(old_name);
    }
    theme.select(.dark);
    _ = theme.setMaterialParameters(0, 0);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1440, 900);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const publication = try cx.bindState(shell.ThemePublication, .{});
    publication.publish(cx, theme.widgetTheme(.dark));
    const Hooks = struct {
        fn color(_: *anyopaque, _: u64, _: u32) bool {
            return true;
        }
        fn rename(_: *anyopaque, _: u64, _: []const u8) bool {
            return true;
        }
        fn cancel(_: *anyopaque, _: u64) void {}
        fn changed(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    const color = try @import("ui/tab_color_picker.zig").View.mount(cx, scope, .{ .context = &context, .commit = Hooks.color });
    try cx.root.?.appendChild(a, color.root);
    const rename = try @import("ui/tab_rename.zig").Editor.mount(cx, scope, 1, "Session", .{ .context = &context, .commit = Hooks.rename, .cancel = Hooks.cancel });
    var map: @import("config/keybindings.zig").Map = .{};
    const recorder = try @import("config/keybinding_picker.zig").mount(cx, scope, cx.root.?, cx.root.?, &map, "new_tab", .{ .context = &context, .changed = Hooks.changed, .dismiss = Hooks.changed });
    if (!recorder.portaled) try cx.root.?.appendChild(a, recorder.root);
    const dialog = findTestId(cx.root.?, "settings.keybinding.dialog").?;
    const well = findTestId(cx.root.?, "settings.keybinding.capture").?;
    const label = findTestId(cx.root.?, "settings.keybinding.recorded").?;
    const ink = label.getText().?.color;
    const ids = .{ color.chrome.id, rename.dialog.id, dialog.id };
    // Include blur-only publication and all alpha endpoints, retaining the nodes.
    for ([_]f32{ 0, 0, 0, 25, 75, 100, 0 }, [_]f32{ 0, 8, 24, 24, 24, 96, 0 }) |t, b| {
        _ = theme.setMaterialParameters(t, b);
        publication.publish(cx, theme.widgetTheme(theme.currentName()));
        _ = frame(cx);
        for ([_]*ui.Node{ color.chrome, rename.dialog, dialog }) |node| {
            try std.testing.expectEqual(theme.current().overlay, node.getBackground());
            try std.testing.expectEqual(@max(18, b), node.style.backdrop_blur());
        }
        try std.testing.expectEqual(theme.current().well, well.getBackground());
        try std.testing.expectEqual(ink, label.getText().?.color);
        try std.testing.expectEqual(ids, .{ color.chrome.id, rename.dialog.id, dialog.id });
        try std.testing.expectEqual(theme.popupAction(), @import("ui/notification_history_styles.zig").footer().background);
    }
}

test "native foreground aliases preserve readable ink roles through every builtin publication" {
    const previous = theme.currentName();
    defer theme.select(previous);
    theme.select(.dark);
    const old = theme.current();
    for (@import("config/theme_presets.zig").ids) |id| {
        theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(id));
        inline for (.{ "fg_1", "fg_2", "fg_3", "accent_ink", "warn_ink", "ok_ink", "danger_ink" }) |role| {
            try std.testing.expectEqual(@field(theme.current(), role), theme.remapUiInk(@field(old, role), old));
        }
    }
}

test "native primary paint follows all builtins and removes emphasis while disabled" {
    const previous = theme.currentName();
    defer theme.select(previous);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 600);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const disabled = try scope.createSignal(bool, false);
    const button = try ui.widgets.Button(.{ .label = "确认", .variant = .primary, .disabled = disabled }).mount(scope, cx);
    try theme.stylePrimary(cx, scope, button, disabled);
    try cx.root.?.appendChild(a, button);
    const publication = try cx.bindState(shell.ThemePublication, .{});
    for (@import("config/theme_presets.zig").ids) |id| {
        theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(id));
        publication.publish(cx, theme.widgetTheme(theme.currentName()));
        disabled.set(false);
        _ = frame(cx);
        const glass = button.style.glass_params().?;
        try std.testing.expectEqual(theme.current().action_accent.withAlpha(255), glass.glass_tint.?);
        try std.testing.expect(glass.tint_mode == .absorption and !glass.capture_current_target);
        try std.testing.expect(button.style.gradient() == null);
        disabled.set(true);
        _ = frame(cx);
        try std.testing.expect(button.style.gradient() == null);
        try std.testing.expect(button.style.glass_params() == null);
        try std.testing.expect(button.behavior.interaction.a11y.?.disabled);
    }
}

test "retained AI composer keeps inline corners and restores floating material" {
    const S = @import("ui/ai_assistant_styles.zig");
    const a = std.testing.allocator;
    const initial = theme.currentName();
    defer theme.select(initial);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(880, 650);
    try cx.setTestFrameStep(16);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .height = .fill(), .width = .fill() }, .{});
    cx.root = root;
    try @import("ui/layer_materials.zig").Policy.mount(cx, scope);
    const card = try ui.box(cx, S.panel(cx.tokens), .{});
    try root.appendChild(a, card);
    const input = try ui.boxStyled(cx, S.composer, .{});
    S.finishComposer(cx, input);
    try card.appendChild(a, input);
    const publication = try cx.bindState(shell.ThemePublication, .{});
    for ([_][]const u8{ "light", "dark" }) |preset| {
        theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(preset));
        publication.publish(cx, theme.widgetTheme(theme.currentName()));
        for ([_]bool{ false, true, false, true }) |embedded| {
            S.panelMaterial(cx, card, embedded);
            _ = frame(cx); // Include the global material pass, not just the style setter.
            try std.testing.expectEqual(!embedded, card.style.glass_params() != null);
            const shadow = for (card.style.shadowSlice()) |item| {
                if (item.color.a != 0) break true;
            } else false;
            try std.testing.expectEqual(!embedded, shadow);
            try std.testing.expectEqual(@as(f32, 10), input.style.effectiveRadius());
            try std.testing.expect(input.style.overflow == .visible and !input.style.overflow_hidden);
        }
    }
}
