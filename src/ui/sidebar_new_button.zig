//! Centered new-connection action shared by the empty and populated sidebar.
const std = @import("std");
const ui = @import("ui");
const S = @import("sidebar_styles.zig");
const T = S.theme;

pub fn mount(cx: *ui.Cx, scope: *ui.Scope, slot: *ui.Node, id: []const u8, empty: bool, disabled: *ui.Signal(bool), on_click: ui.Handler(void)) !void {
    const base = try scope.createSignal(ui.BoxStyle, if (empty) S.emptyFooter() else S.footer());
    const interaction = try scope.createSignal(?ui.BoxStyle, .{});
    const tint = try scope.createSignal(?ui.Color, T.current().fg_2);
    const button = try ui.widgets.Button(.{ .label = "新建连接", .icon_asset = ui.icons.plus, .icon_size = @as(f32, 14), .icon_tint = tint, .variant = .ghost, .focus_ring = .{ .color = T.current().accent, .width = 0, .offset = 0 }, .a11y_label = "新建连接", .base_style = base, .hover_style = interaction, .pressed_style = interaction, .disabled = disabled, .on_click = on_click }).mount(scope, cx);
    // This component paints keyboard focus with its theme fill, without an outline.
    if (button.meta.per_frame.hooks.slots.focus_ring_anim) |raw| {
        const focus: *ui.hooks.FocusRingAnimState = @ptrCast(@alignCast(raw));
        focus.focus_color = ui.Color.TRANSPARENT;
    }
    button.meta.ownership.meta.test_id = id;
    button.applyTransition(cx.allocator, &(comptime ui.transition("background 160ms ease")));
    try slot.appendChild(cx.allocator, button);
    _ = try @import("control_hint.zig").attach(cx, scope, button, "新建连接 ⌘N", .{ .layout = .{ .width = .fill(), .height = .fill() } });
    try scope.createEffect(.{ .cx = cx, .button = button, .base = base, .interaction = interaction, .tint = tint, .empty = empty, .disabled = disabled, .hovered = try ui.hooks.useHover(scope, button), .pressed = try ui.hooks.usePressed(scope, cx, button), .focused = (try ui.hooks.useFocusState(scope, cx, button)).visible, .publication = try cx.themeSignal(scope), .a11y = try cx.a11yPreferencesSignal(scope) }, struct {
        fn paint(ctx: anytype) void {
            _ = ctx.publication.get();
            _ = ctx.a11y.get();
            const unavailable = ctx.disabled.get();
            const hot = !unavailable and (ctx.hovered.get() or ctx.focused.get());
            const down = !unavailable and ctx.pressed.get() and ctx.hovered.get();
            var style = if (ctx.empty) S.emptyFooter() else S.footer();
            style.background = if (down)
                sidebarFill(T.states().pressed, T.material_transparency_base.well)
            else if (ctx.focused.get() and !unavailable)
                sidebarFill(T.states().focus, T.material_transparency_base.tab_on)
            else if (hot)
                sidebarFill(T.current().hover, T.material_transparency_base.hover)
            else
                style.background;
            const ink = T.current().fg_2;
            const material = ui.widgets.button_material;
            const state: material.State = if (down) .pressed else if (hot) .hover else .idle;
            const optical = material.paint(.clear, if (hot) style.background.? else T.states().action, ink, state, T.buttonGlassSkin());
            style.text_color = ink;
            style.glass = if (hot) optical.glass else null;
            if (ui.a11y.preferences.increaseContrast()) style.border = .{ .width = 1, .radius = 8, .color = ink };
            ctx.base.set(style);
            ctx.button.setStyleInline(ctx.cx.allocator, .{ .scale_x = optical.scale_x, .scale_y = optical.scale_y });
            ctx.interaction.set(.{ .background = style.background });
            ctx.tint.set(style.text_color);
        }
    }.paint);
}

/// Match the approved solid-color preview at zero transparency while retaining
/// the theme role's alpha and its response to the global material setting.
fn sidebarFill(target: ui.Color, base_transparency: f32) ui.Color {
    const background = T.baseColors().surface_1;
    const alpha = @round(255 * (1 - base_transparency)) / 255;
    var fill = target;
    inline for (.{ "r", "g", "b" }) |channel| {
        const bg: f32 = @floatFromInt(@field(background, channel));
        const color: f32 = @floatFromInt(@field(target, channel));
        @field(fill, channel) = @intFromFloat(@round(std.math.clamp(bg + (color - bg) / alpha, 0, 255)));
    }
    return fill;
}
