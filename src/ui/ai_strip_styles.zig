//! Compact entry in the gap immediately below the title bar.
const ui = @import("ui");
const T = @import("app_theme.zig");
pub const width: f32 = 120;
pub const tick_ms = 50;
pub const height: f32 = 6;
pub const State = enum { idle, working, approval, success, failed, unknown };
pub fn project(flags: struct { pending: bool, busy: bool, failed: bool, unknown: bool, has_answer: bool }) State {
    return if (flags.pending) .approval else if (flags.busy) .working else if (flags.failed) .failed else if (flags.unknown) .unknown else if (flags.has_answer) .success else .idle;
}
pub fn trigger() ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = width }, .height = .{ .px = height }, .padding = .{}, .background = ui.Color.TRANSPARENT, .align_items = .center, .justify = .center, .gap = 0, .z_index = 199, .corner_radius = 3, .flex_shrink = 0 };
}
pub fn lip(_: *const ui.ThemeTokens) ui.BoxStyle {
    var paint = activeLip(false);
    paint.width = .{ .px = 84 };
    paint.height = .{ .px = height };
    paint.padding = .{};
    paint.direction = .row;
    paint.justify = .center;
    paint.align_items = .center;
    paint.gap = 5;
    paint.flex_shrink = 0;
    return paint;
}
pub fn activeLip(active: bool) ui.BoxStyle {
    var glass = T.chromeIslandGlass();
    if (active) glass.specular_opacity *= 1.2;
    const tint = T.current().fg_1;
    const center = tint.withAlpha(if (active) 49 else 26);
    const edge = tint.withAlpha(if (active) 22 else 11);
    return .{
        .background = T.baseColors().overlay.withAlpha(if (active) 60 else 36),
        .multi_gradient = ui.MultiGradient.fromSlice(&.{
            .{ .position = 0, .color = edge },
            .{ .position = 0.28, .color = center },
            .{ .position = 0.72, .color = center },
            .{ .position = 1, .color = edge },
        }, .horizontal),
        .glass = glass,
        .border = .{ .width = T.glassRimWidth(), .color = T.glassRim(), .radius = 3 },
        .shadow = .{ .blur = 3, .offset_y = 1, .color = T.baseColors().shadow.withAlpha(16) },
    };
}
pub fn dot(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 3 }, .height = .{ .px = 3 }, .background = T.current().accent_ink, .border = .{ .radius = 2 }, .flex_shrink = 0 };
}
// One 1.4 s sweep with a short trail, sampled at 50 ms.
fn wave(index: usize, phase: usize) u8 {
    const samples = [_]u8{ 255, 245, 235, 224, 212, 201, 190, 177, 164, 150, 136, 122, 108, 95, 82, 82, 82, 82, 82, 82, 82, 82, 82, 98, 129, 164, 203, 237 };
    return samples[(phase % samples.len + samples.len - (index * 17 + 2) / 5) % samples.len];
}
pub fn scale(state: State, index: usize, phase: usize) f32 {
    if (state != .working) return 1;
    return 0.8 + 0.35 * @as(f32, @floatFromInt(wave(index, phase) - 82)) / 173;
}
pub fn color(state: State, index: usize, phase: usize) ui.Color {
    const t = T.current();
    switch (state) {
        .idle => return t.fg_1.withAlpha(([_]u8{ 87, 166, 235, 166, 87 })[index]),
        .working => return t.accent_ink.withAlpha(wave(index, phase)),
        .approval => {
            const pulse = [_]u8{ 255, 225, 190, 155, 122, 155, 190, 225, 255, 222, 188, 155, 122 };
            const step = (phase % 48) / 2;
            const alpha: u8 = if (step < pulse.len) pulse[step] else if (step < 21) 122 else pulse[step - 16];
            return t.warn.withAlpha(if (index == 2) alpha / 4 else alpha);
        },
        .success => return t.ok,
        .failed => return t.danger,
        .unknown => return t.warn,
    }
}
