//! Low-refraction glass well for single-line search fields.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const shell = @import("shell_styles.zig");
const contrast = @import("theme_states.zig").contrast;

pub fn bindInput(input: ui.widgets.input.InputResult) void {
    refreshInput(input.input_container);
    input.input_container.addBeforeRender(refreshInput);
}

fn refreshInput(node: *ui.Node) void {
    const state: *ui.widgets.input.TextInputState = @ptrCast(@alignCast(node.behavior.events.event_context orelse return));
    if (state.cx_ref) |cx| if (state.tokens != cx.tokens) {
        state.tokens = cx.tokens;
        state.dirty = true;
    };
    const placeholder = theme.current().fg_2;
    const selection = selectionPaint();
    if (!std.meta.eql(state.placeholder_color, @as(?ui.Color, placeholder)) or
        !std.meta.eql(state.selection_bg_override, @as(?ui.Color, selection.background)) or
        !std.meta.eql(state.selection_fg_override, @as(?ui.Color, selection.foreground)))
    {
        state.placeholder_color = placeholder;
        state.selection_bg_override = selection.background;
        state.selection_fg_override = selection.foreground;
        state.dirty = true;
        node.markRenderDirty();
    }
    if (!state.embedded_chrome) paint(node, state.allocator, state.focused);
    tintSearchIcons(node, placeholder);
}

fn tintSearchIcons(node: *ui.Node, color: ui.Color) void {
    if (node.getIcon()) |icon| {
        if (icon.icon_id == ui.icons.search.icon_id and !ui.Color.eql(icon.tint, color)) _ = node.setTint(color);
    }
    for (node.children.items) |child| tintSearchIcons(child, color);
}

const SelectionPaint = struct { background: ui.Color, foreground: ui.Color };

fn selectionPaint() SelectionPaint {
    const c = theme.current();
    const focused_well = wellPaint(true);
    for ([_]ui.Color{ c.action_accent, c.accent_ink, c.fg_1 }) |candidate| {
        const background = candidate.withAlpha(255);
        if (veilContrast(background, focused_well) >= 1.5 and
            contrast(background, theme.patchPaint(focused_well, ui.Color.BLACK)) >= 1.5 and
            contrast(background, theme.patchPaint(focused_well, ui.Color.WHITE)) >= 1.5)
        {
            return .{ .background = background, .foreground = theme.actionForeground(background) };
        }
    }
    const background = theme.actionForeground(focused_well.withAlpha(255));
    return .{ .background = background, .foreground = theme.actionForeground(background) };
}

pub fn matte() bool {
    return ui.a11y.preferences.reduceTransparency() or ui.a11y.preferences.increaseContrast();
}

/// Bound the effect of the sampled backdrop for the flat fallback and the
/// glass shader's linear-light veil.
pub fn readableCoat(fill: ui.Color, min_alpha: u8) ui.Color {
    if (matte()) return fill.withAlpha(255);
    const c = theme.current();
    for ([_]u8{ min_alpha, @max(200, min_alpha), @max(224, min_alpha), @max(246, min_alpha), @max(254, min_alpha) }) |alpha| {
        const coat = fill.withAlpha(alpha);
        const dark = theme.patchPaint(coat, ui.Color.BLACK);
        const light = theme.patchPaint(coat, ui.Color.WHITE);
        if (contrast(c.fg_1, dark) >= 4.5 and contrast(c.fg_1, light) >= 4.5 and
            contrast(c.fg_2, dark) >= 4.5 and contrast(c.fg_2, light) >= 4.5 and
            veilContrast(c.fg_1, coat) >= 4.5 and veilContrast(c.fg_2, coat) >= 4.5)
        {
            return coat;
        }
    }
    return fill.withAlpha(255);
}

fn veilContrast(ink: ui.Color, coat: ui.Color) f64 {
    const black_offset = 0.05;
    const ink_luma = (contrast(ink, ui.Color.BLACK) - 1) * black_offset;
    const coat_luma = (contrast(coat, ui.Color.BLACK) - 1) * black_offset;
    const alpha = @as(f64, @floatFromInt(coat.a)) / 255;
    const lo = coat_luma * alpha;
    const hi = lo + (1 - alpha);
    const worst_background = std.math.clamp(ink_luma, lo, hi);
    return (@max(ink_luma, worst_background) + black_offset) / (@min(ink_luma, worst_background) + black_offset);
}

fn wellPaint(focused: bool) ui.Color {
    const states = theme.states();
    return readableCoat(if (focused) states.focus else states.control, 144);
}

pub fn style(radius: f32, focused: bool) ui.BoxStyle {
    const fill = wellPaint(focused);
    const rim = if (ui.a11y.preferences.increaseContrast()) theme.actionForeground(fill.withAlpha(255)) else if (focused) theme.current().accent.withAlpha(112) else theme.glassRim();
    var glass = theme.chromeIslandGlass();
    glass.glass_tint = fill;
    glass.bezel_width = 0.035;
    glass.lens_bezel_px = 5.0;
    glass.lens_height_px = 4.0;
    glass.lens_base_px = 9.0;
    glass.refraction_level *= 0.25;
    glass.specular_opacity *= 0.55;
    glass.warp_gain *= 0.2;
    return .{
        .background = fill,
        .border = .{ .width = theme.glassRimWidth(), .color = rim, .radius = radius },
        .glass = if (matte()) null else glass,
    };
}

pub fn paint(node: *ui.Node, allocator: std.mem.Allocator, focused: bool) void {
    shell.markGlass(node);
    const radius = if (node.style.height == .px) node.style.height.px / 2 else 999;
    const recipe = style(radius, focused);
    const border = recipe.border.?;
    if (node.style.border.width != border.width or !ui.Color.eql(node.style.border.color, border.color) or node.style.effectiveRadius() != radius) {
        node.setStyleInline(allocator, .{ .border = recipe.border, .corner_radius = radius });
    }
    if (node.style.outline()) |outline| {
        if (outline.width != 0) node.setStyleInline(allocator, .{ .outline = .{ .width = 0, .color = ui.Color.TRANSPARENT } });
    }
    if (!ui.Color.eql(node.getBackground(), recipe.background.?)) node.setBackground(recipe.background.?);
    shell.applyGlass(allocator, node, recipe.glass);
}

pub fn bindWell(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, input: ui.widgets.input.InputResult) !void {
    bindInput(input);
    const focus = try ui.hooks.useFocusState(scope, cx, input.input_container);
    try scope.createEffect(.{
        .node = node,
        .allocator = cx.allocator,
        .focused = focus.focused,
        .theme = try cx.themeSignal(scope),
        .preferences = try cx.a11yPreferencesSignal(scope),
    }, struct {
        fn run(ctx: anytype) void {
            _ = ctx.theme.get();
            _ = ctx.preferences.get();
            paint(ctx.node, ctx.allocator, ctx.focused.get());
        }
    }.run);
}

test "search and filter glass preserve text and selection contrast across 80 themes" {
    const previous = theme.currentName();
    const previous_preferences = ui.a11y.preferences.current();
    defer {
        theme.select(previous);
        ui.a11y.preferences.set(previous_preferences);
    }
    ui.a11y.preferences.set(.{});
    var registry = try @import("../config/theme_registry.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 80), registry.records.items.len);
    for (registry.records.items) |record| {
        theme.selectTokens(record.ui_tokens);
        const c = theme.current();
        for ([_]bool{ false, true }) |focused| {
            const recipe = style(16, focused);
            try std.testing.expect(!recipe.glass.?.capture_current_target);
            try std.testing.expect(veilContrast(c.fg_1, recipe.glass.?.glass_tint.?) >= 4.5);
            try std.testing.expect(veilContrast(c.fg_2, recipe.glass.?.glass_tint.?) >= 4.5);
            for ([_]ui.Color{ ui.Color.BLACK, ui.Color.WHITE }) |backdrop| {
                const background = theme.patchPaint(recipe.background.?, backdrop);
                try std.testing.expect(contrast(c.fg_1, background) >= 4.5);
                try std.testing.expect(contrast(c.fg_2, background) >= 4.5);
                if (focused) {
                    const selection = selectionPaint();
                    try std.testing.expect(contrast(selection.foreground, selection.background) >= 4.5);
                    try std.testing.expect(contrast(selection.background, background) >= 1.5);
                    try std.testing.expect(veilContrast(selection.background, recipe.glass.?.glass_tint.?) >= 1.5);
                }
            }
        }
        for ([_]ui.Color{ theme.states().control, theme.popupSelection() }) |fill| {
            const coat = readableCoat(fill, 96);
            try std.testing.expect(veilContrast(c.fg_1, coat) >= 4.5);
            try std.testing.expect(veilContrast(c.fg_2, coat) >= 4.5);
            for ([_]ui.Color{ ui.Color.BLACK, ui.Color.WHITE }) |backdrop| {
                const background = theme.patchPaint(coat, backdrop);
                try std.testing.expect(contrast(c.fg_1, background) >= 4.5);
                try std.testing.expect(contrast(c.fg_2, background) >= 4.5);
            }
        }
    }
    ui.a11y.preferences.set(.{ .reduce_transparency = true });
    try std.testing.expect(style(16, false).glass == null);
    try std.testing.expectEqual(@as(u8, 255), style(16, true).background.?.a);
    ui.a11y.preferences.set(.{ .increase_contrast = true });
    const increased = style(16, true);
    try std.testing.expectEqual(@as(f32, 1), increased.border.?.width);
    try std.testing.expect(contrast(increased.border.?.color, increased.background.?) >= 3);
}
