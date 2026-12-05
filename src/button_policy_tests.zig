//! Retained actions keep their semantic paint and interaction contrast.
const std = @import("std");
const ui = @import("ui");
const theme = @import("ui/app_theme.zig");
const Notice = @import("ui/remote_session_notice.zig");
const Copy = @import("ui/copy_button.zig").Button;
const Style = @FieldType(ui.widgets.ControlShellConfig, "style");

fn frames(cx: *ui.Cx) void {
    for (0..16) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
}
fn label(node: *ui.Node) ?*ui.Node {
    if (node.getText()) |text| if (text.content.len != 0) return node;
    for (node.children.items) |child| if (label(child)) |found| return found;
    return null;
}
fn noOutline(node: *ui.Node) !void {
    try std.testing.expect(node.style.border.width == 0 or node.style.border.color.a == 0);
    if (node.style.outline()) |outline| try std.testing.expect(outline.width == 0 or outline.color.a == 0);
}
const Sink = struct {
    calls: usize = 0,
    fn click(self: *@This()) void {
        self.calls += 1;
    }
    fn notice(raw: *anyopaque, _: u64) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }
};

test "button policy retained text actions follow every builtin palette and interaction state" {
    const previous = theme.currentName();
    const parameters = theme.materialParameters();
    defer {
        theme.select(previous);
        _ = theme.setMaterialParameters(parameters.transparency, parameters.blur);
    }
    theme.select(.dark);
    _ = theme.setMaterialParameters(0, 0);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
    defer scope.dispose();
    const publication = try cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
    publication.publish(cx, theme.widgetTheme(theme.currentName()));
    try cx.setTestFrameStep(16);
    cx.setViewport(900, 600);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column, .gap = 8 }, .{});
    var sink: Sink = .{};
    const notice = try Notice.View.mount(cx, scope, cx.root.?, .{ .context = &sink, .session_id = 1, .reconnect = Sink.notice, .close = Sink.notice });
    notice.update(.{ .state = .exited, .exit_code = 0 });
    const close_id = notice.close.id;
    const execution = try ui.widgets.Button(.{ .label = "接管输入", .variant = .secondary, .base_style = try theme.paintSignal(Style, cx, scope, @import("ui/ai_execution_result_styles.zig").action, .{}) }).mount(scope, cx);
    try cx.root.?.appendChild(cx.allocator, execution);
    const transfer = try ui.widgets.Button(.{ .label = "取消传输", .variant = .secondary, .base_style = @import("ui/transfer_styles.zig").v3TextAction() }).mount(scope, cx);
    try cx.root.?.appendChild(cx.allocator, transfer);
    const notification = try ui.widgets.Button(.{ .label = "查看结果", .variant = .secondary, .base_style = @import("ui/notification_history_styles.zig").action() }).mount(scope, cx);
    try cx.root.?.appendChild(cx.allocator, notification);
    const disabled = try scope.createSignal(bool, true);
    const blocked = try ui.widgets.Button(.{ .label = "暂不可操作", .variant = .secondary, .disabled = disabled, .on_click = cx.on(Sink, &sink, Sink.click) }).mount(scope, cx);
    try cx.root.?.appendChild(cx.allocator, blocked);
    const tool = try ui.widgets.Button(.{ .icon_only = true, .icon_asset = ui.icons.copy, .variant = .ghost }).mount(scope, cx);
    try cx.root.?.appendChild(cx.allocator, tool);
    var registry = try @import("config/theme_registry.zig").Registry.init(cx.allocator);
    defer registry.deinit();
    for (registry.records.items) |record| {
        errdefer std.debug.print("\nbutton policy palette: {s}\n", .{record.theme.name});
        theme.selectTokens(record.ui_tokens);
        publication.publish(cx, theme.widgetTheme(theme.currentName()));
        notice.update(.{ .state = .exited, .exit_code = 0 });
        cx.clearFocus();
        cx.handleMouseMove(899, 599);
        frames(cx);
        const colors = cx.tokens.tokens.color;
        try std.testing.expectEqual(close_id, notice.close.id);
        for ([_]*ui.Node{ notice.close, transfer, notification }) |node| {
            try std.testing.expectEqual(colors.button_secondary_bg, node.getBackground());
            try std.testing.expectEqual(colors.button_secondary_fg, label(node).?.getText().?.color);
            try noOutline(node);
        }
        try std.testing.expectEqual(theme.popupInset(), execution.getBackground());
        try std.testing.expectEqual(theme.current().fg_1, label(execution).?.getText().?.color);
        try std.testing.expectEqual(ui.Color.TRANSPARENT, tool.getBackground());
        try std.testing.expect(blocked.behavior.interaction.a11y.?.disabled);
        try std.testing.expect(blocked.getOpacity() < 1);
        const disabled_rect = blocked.globalRect();
        cx.handleMouseDown(disabled_rect.x + 8, disabled_rect.y + 8, .{});
        cx.handleMouseUp(disabled_rect.x + 8, disabled_rect.y + 8);
        try std.testing.expectEqual(@as(usize, 0), sink.calls);
        const rect = notice.close.globalRect();
        cx.handleMouseMove(rect.x + rect.w / 2, rect.y + rect.h / 2);
        frames(cx);
        try std.testing.expectEqual(colors.bg_hover, notice.close.getBackground());
        cx.pressed_node = notice.close;
        cx.notifyPressWatchers();
        frames(cx);
        try std.testing.expectEqual(colors.bg_active, notice.close.getBackground());
        cx.pressed_node = null;
        cx.notifyPressWatchers();
        cx.handleMouseMove(899, 599);
        cx.setFocus(notice.close);
        frames(cx);
        try noOutline(notice.close);
        try std.testing.expectEqual(colors.bg_focus, notice.close.getBackground());
        for ([_]ui.Color{ colors.button_secondary_bg, colors.bg_hover, colors.bg_active, colors.bg_focus }) |background| {
            const painted = theme.patchPaint(background, theme.current().overlay.withAlpha(255));
            try std.testing.expect(@import("ui/theme_states.zig").contrast(painted, colors.button_secondary_fg) >= 4.5);
        }
    }
}

fn iconInk(node: *ui.Node) ?ui.Color {
    if (node.getIcon()) |icon| return icon.tint;
    for (node.children.items) |child| if (iconInk(child)) |ink| return ink;
    return null;
}

fn expectBody(node: *ui.Node, ink: ui.Color, minimum: f64) !ui.GlassParams {
    const glass = node.style.glass_params() orelse return error.ExpectedGlass;
    try std.testing.expect(!glass.capture_current_target);
    const coating = glass.base_veil orelse glass.glass_tint.?;
    const absorption = if (glass.tint_mode == .absorption) glass.tint_amount else 0;
    for (ui.widgets.button_material.bodyBounds(coating, absorption)) |background| {
        try std.testing.expect(ui.widgets.button_material.contrast(ink, background) >= minimum);
    }
    return glass;
}

test "button policy glass retains readable ink on 80 palettes in each appearance and interaction state" {
    const previous = theme.currentName();
    const surface = .{ theme.surfaceStyle(), theme.density(), theme.windowActive() };
    const preferences = ui.a11y.preferences.current();
    defer {
        ui.a11y.preferences.set(preferences);
        theme.setSurfacePreferences(surface[0], surface[1], surface[2]);
        theme.select(previous);
    }
    ui.a11y.preferences.set(.{});
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
    defer scope.dispose();
    const publication = try cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
    try cx.setTestFrameStep(16);
    cx.setViewport(400, 300);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column, .gap = 12 }, .{});
    cx.root = root;
    const disabled = try scope.createSignal(bool, false);
    const active_style = try scope.createSignal(Style, .{});
    const main = try ui.widgets.Button(.{ .variant = .primary, .label = "保存", .icon_asset = ui.icons.plus, .disabled = disabled, .base_style = active_style }).mount(scope, cx);
    const danger = try ui.widgets.Button(.{ .variant = .danger, .label = "删除", .disabled = disabled }).mount(scope, cx);
    const secondary = try ui.widgets.Button(.{ .variant = .secondary, .label = "取消" }).mount(scope, cx);
    const tool = try ui.widgets.Button(.{ .variant = .ghost, .icon_asset = ui.icons.x, .icon_only = true, .a11y_label = "关闭" }).mount(scope, cx);
    const items = [_]*ui.Node{ main, danger, secondary, tool };
    const retained = [_]u32{ main.id, danger.id, secondary.id, tool.id };
    for (items) |node| try root.appendChild(cx.allocator, node);
    const ids = @import("config/theme_presets.zig").ids;
    try std.testing.expectEqual(@as(usize, 80), ids.len);
    for ([_]theme.SurfaceStyle{ .blend_theme, .modern, .use_theme }) |mode| {
        theme.setSurfacePreferences(mode, .comfortable, true);
        for (ids) |id| {
            errdefer std.debug.print("\nbutton material theme {s} mode {s}\n", .{ id, @tagName(mode) });
            theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(id));
            publication.publish(cx, theme.widgetTheme(theme.currentName()));
            active_style.set(.{ .text_color = theme.actionForeground(theme.current().action_accent) });
            cx.handleMouseMove(399, 299);
            frames(cx);
            const palette = theme.current();
            try std.testing.expectEqual(theme.actionForeground(palette.action_accent), label(main).?.getText().?.color);
            try std.testing.expectEqual(theme.actionForeground(palette.action_danger), label(danger).?.getText().?.color);
            try std.testing.expectEqualStrings("关闭", tool.behavior.interaction.a11y.?.label.?);
            for (items, retained, 0..) |node, node_id, index| {
                errdefer std.debug.print("button material kind {d}\n", .{index});
                try std.testing.expectEqual(node_id, node.id);
                const ink = if (index == 3) iconInk(node).? else label(node).?.getText().?.color;
                const minimum: f64 = if (index == 3) 3 else 4.5;
                const mode_is_matte = mode == .use_theme;
                var idle_gloss: f32 = 0;
                if (index == 3) {
                    try std.testing.expect(node.style.glass_params() == null);
                    try std.testing.expectEqual(ui.Color.TRANSPARENT, node.getBackground());
                    try std.testing.expect(ui.widgets.button_material.contrast(ink, palette.app.withAlpha(255)) >= 3);
                } else {
                    const idle = try expectBody(node, ink, minimum);
                    idle_gloss = idle.specular_opacity;
                    try std.testing.expectEqual(index < 2, idle.tint_mode == .absorption);
                    if (index < 2) {
                        try std.testing.expectEqual((if (index == 0) palette.action_accent else palette.action_danger).withAlpha(255), idle.glass_tint.?);
                    }
                    try std.testing.expect(node.style.gradient() == null);
                    if (iconInk(node)) |symbol| _ = try expectBody(node, symbol, 3);
                }
                const rect = node.globalRect();
                cx.handleMouseMove(rect.x + rect.w / 2, rect.y + rect.h / 2);
                frames(cx);
                const hover = try expectBody(node, ink, minimum);
                try std.testing.expectEqual(mode_is_matte, hover.refraction_level == 0);
                if (!mode_is_matte) try std.testing.expect(hover.specular_opacity > idle_gloss);
                cx.pressed_node = node;
                cx.notifyPressWatchers();
                frames(cx);
                const pressed = try expectBody(node, ink, minimum);
                try std.testing.expectApproxEqAbs(@as(f32, 0.98), node.style.scale_x(), 0.001);
                try std.testing.expectEqual(@as(f32, 0.75), node.style.border.width);
                if (!mode_is_matte) try std.testing.expect(pressed.specular_opacity > hover.specular_opacity);
                cx.pressed_node = null;
                cx.notifyPressWatchers();
                cx.handleMouseMove(399, 299);
                frames(cx);
                try std.testing.expectApproxEqAbs(@as(f32, 1), node.style.scale_x(), 0.001);
                if (index == 3) try std.testing.expect(node.style.glass_params() == null);
                cx.focus_manager.setFocusWithVisibility(node, .tab, .show);
                frames(cx);
                const focused = try expectBody(node, ink, minimum);
                if (!mode_is_matte) try std.testing.expect(focused.specular_opacity > idle_gloss);
                cx.clearFocus();
                frames(cx);
            }
            disabled.set(true);
            frames(cx);
            for (items[0..2]) |node| {
                try std.testing.expect(node.behavior.interaction.a11y.?.disabled);
                try std.testing.expect(node.style.glass_params() == null);
                try std.testing.expect(ui.widgets.button_material.contrast(label(node).?.getText().?.color, node.getBackground()) >= 4.5);
            }
            disabled.set(false);
        }
    }
}

test "button policy glass accessibility preferences remove refraction and strengthen controls" {
    const saved = ui.a11y.preferences.current();
    defer ui.a11y.preferences.set(saved);
    const M = ui.widgets.button_material;
    for ([_]ui.a11y.preferences.Preferences{
        .{ .reduce_transparency = true },
        .{ .increase_contrast = true },
        .{ .reduce_motion = true },
        .{ .reduce_transparency = true, .increase_contrast = true, .reduce_motion = true },
    }) |preferences| {
        ui.a11y.preferences.set(preferences);
        for ([_]M.Kind{ .tinted, .clear }) |kind| {
            const paint = M.paint(kind, ui.Color.hex(0x0654a0), ui.Color.WHITE, .pressed, .regular);
            const glass = paint.glass.?;
            const matte = preferences.reduce_transparency or preferences.increase_contrast;
            try std.testing.expectEqual(matte, glass.refraction_level == 0 and glass.warp_gain == 0 and glass.backdrop_blur == 0);
            try std.testing.expectEqual(matte, (glass.base_veil orelse glass.glass_tint.?).a == 255);
            try std.testing.expectEqual(preferences.reduce_motion, paint.scale_x.? == 1);
            if (preferences.increase_contrast) {
                try std.testing.expectEqual(@as(f32, 1), paint.border_width.?);
                try std.testing.expectEqual(ui.Color.WHITE, paint.border_color.?);
                try std.testing.expect(M.contrast(paint.border_color.?, glass.base_veil orelse glass.glass_tint.?) >= 3);
            }
            try std.testing.expect(!glass.capture_current_target);
        }
    }
}
