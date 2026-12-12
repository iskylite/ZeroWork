//! Figma Local Bridge: 274:913661, 499:657547, 300:593434.
const std = @import("std");
const ui = @import("ui");
pub fn dropMarker() ui.BoxStyle {
    return .{ .position = .absolute, .height = .{ .px = 2 }, .background = theme.current().accent, .hit_behavior = .pass_through };
}
pub const theme = @import("app_theme.zig");
const shell = @import("shell_styles.zig");
pub const expanded_width: f32 = @import("sidebar_model.zig").default_width;
pub const collapsed_width: f32 = 48;
pub const host_height: f32 = 30;
pub const group_height: f32 = 24;
pub const forward_badge_width: f32 = 36;
pub const action_size: f32 = 24;
pub const host_connect_size: f32 = 24;
pub const host_action_gap: f32 = 4;
pub const host_icon_size: f32 = 15;
pub const group_member_indent: f32 = 12;

pub fn hostHeight() f32 {
    return if (theme.density() == .compact) 26 else host_height;
}
pub fn groupHeight() f32 {
    return if (theme.density() == .compact) 22 else group_height;
}
pub fn footerHeight() f32 {
    return if (theme.density() == .compact) 28 else 30;
}

/// Saved KVM consoles keep a blue identity in every theme family.
pub fn kvmIconInk() ui.Color {
    return ui.Color.hex(if (theme.currentName() == .dark) 0x88b4ff else 0x2d5ca8);
}

pub fn panel(tokens: *const ui.ThemeTokens) ui.BoxStyle {
    return shell.sidebar(tokens);
}
pub fn full() ui.BoxStyle {
    // The rail card starts on the content card's top edge, so this padding only
    // aligns the rail's title with the first terminal line. Immersive chrome
    // hides the title bar and lets the card run to the window top, which is
    // when the card has to clear the traffic lights itself.
    const metrics = shell.layoutMetrics();
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .min_height = 0, .padding = .{ .top = metrics.terminal_v - 1 + shell.railTopClearance(), .left = 10, .right = 10, .bottom = 10 }, .gap = 12 };
}
pub fn header() ui.BoxStyle {
    return .{ .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 6, .padding = .{}, .flex_shrink = 0 };
}
pub fn search() ui.BoxStyle {
    var result = @import("search_glass.zig").style(13, false);
    result.height = .{ .px = 26 };
    result.direction = .row;
    result.align_items = .center;
    result.padding = .{ .left = 9, .right = 9 };
    result.gap = 7;
    result.flex_shrink = 0;
    return result;
}
pub fn viewport() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0 };
}
pub fn list() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = if (theme.density() == .compact) 8 else 10, .min_width = 0 };
}

/// Main workspace Sidebar 233:335283: each asset group is one inset surface.
pub fn groupCard() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 0, .padding = .{}, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 0 }, .flex_shrink = 0, .min_width = 0 };
}
pub fn members() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .padding = .{ .left = group_member_indent, .top = if (theme.density() == .compact) 3 else 4 }, .gap = 1, .min_width = 0 };
}
/// IDs start at one. Slot zero belongs to the implicit ungrouped section;
/// neither the display name, revision nor the current sort order is a color key.
pub fn automaticGroupInk(id: ?@import("../host/identity.zig").AssetGroupId) ui.Color {
    const colors = [_]struct { light: u24, dark: u24 }{
        .{ .light = 0x74618e, .dark = 0xb7a3d1 },
        .{ .light = 0x387767, .dark = 0x7cbca9 },
        .{ .light = 0x4c64ac, .dark = 0x94ade9 },
        .{ .light = 0x93633b, .dark = 0xd4a77c },
        .{ .light = 0x6e5ba0, .dark = 0xb5a0df },
        .{ .light = 0x367185, .dark = 0x78b5cc },
        .{ .light = 0x92556c, .dark = 0xd89bad },
        .{ .light = 0x62753d, .dark = 0xa3bb7f },
    };
    const value = colors[if (id) |key| @backingInt(key) % colors.len else 0];
    return ui.Color.hex(if (theme.currentName() == .dark) value.dark else value.light);
}
// Search can show fewer hosts than the group count (including none). Anchor
// the bend to the visible stack, clipping it completely for an empty group.
pub fn guideFrame() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 6 }, .top = .{ .px = 0 }, .bottom = .{ .px = hostHeight() / 2 - 1 } }, .width = .{ .px = 7 }, .height = .fill(), .overflow_hidden = true, .hit_behavior = .pass_through, .hit_roles = .{ .pointer = false, .scroll = false, .inspect = false } };
}
pub fn groupGuide(ink: ui.Color) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 }, .bottom = .{ .px = 6 } }, .width = .{ .px = 1 }, .height = .fill(), .background = ink.withAlpha(120), .hit_behavior = .pass_through, .hit_roles = .{ .pointer = false, .scroll = false, .inspect = false } };
}
// The production shell has no SVG texture loader. Sample the quadratic at
// compile time so the same vector can be tinted and scaled by native Zenit.
const ir = @import("icon_ir");
const bend_points = blk: {
    var points: [10]ir.Point = undefined;
    for (0..9) |i| {
        const t = @as(f32, @floatFromInt(i)) / 8;
        points[i] = .{ .x = 0.5 + 5 * t * t, .y = 5 * t * (2 - t) };
    }
    points[9] = .{ .x = 6.5, .y = 5 };
    break :blk points;
};
pub const guide_bend: ir.Asset = .{
    .svg_data =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 7 6"><path d="M.5 0q0 5 5 5h1" stroke="currentColor" fill="none" stroke-linecap="round"/></svg>
    ,
    .default_width = 7,
    .default_height = 6,
    .icon_id = 60025,
    .reps = &.{.{ .size = 7, .view_width = 7, .view_height = 6, .shapes = &.{.{ .contours = &.{.{ .points = &bend_points, .closed = false }}, .stroke_width = 1 }} }},
};
pub fn guideBend() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .bottom = .{ .px = 0 } }, .width = .{ .px = 7 }, .height = .{ .px = 6 }, .hit_behavior = .pass_through, .hit_roles = .{ .pointer = false, .scroll = false, .inspect = false } };
}
pub fn footer() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = footerHeight() }, .padding = .{ .left = 10, .right = 10 }, .direction = .row, .align_items = .center, .justify = .center, .gap = 6, .background = theme.current().well.withAlpha(48), .glass = theme.clearGlassButton().glass, .corner_radius = 8, .border = .{ .width = theme.glassRimWidth(), .radius = 8, .color = theme.glassRim() }, .font_size = 12, .font_weight = 500, .text_color = theme.current().fg_2, .flex_shrink = 0 };
}
pub fn footerSlot(empty: bool) ui.BoxStyle {
    var style: ui.BoxStyle = .{ .width = .fill(), .height = .{ .px = footerHeight() }, .direction = .row, .flex_shrink = 0 };
    if (empty) {
        // Rewrapping the guide must not move the bottom action.
        style.position = .absolute;
        style.inset = .{ .left = .{ .px = 8 }, .right = .{ .px = 8 }, .bottom = .{ .px = 2 } };
    }
    return style;
}
pub fn footerFrame() ui.Style {
    return .{ .position = .absolute, .width = .{ .px = 208 }, .height = .{ .px = footerHeight() } };
}
pub fn emptyFooter() ui.BoxStyle {
    return footer();
}
pub fn headerAction() ui.BoxStyle {
    var value = action(24);
    value.border = .{ .radius = 8 };
    return value;
}
pub fn railAction(size: f32) ui.BoxStyle {
    var value = action(size);
    value.border = .{ .radius = 8 };
    return value;
}
pub fn action(size: f32) ui.BoxStyle {
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .padding = .{}, .align_items = .center, .justify = .center, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn hostSelection() ui.Color {
    const colors = theme.current();
    if (!theme.windowActive()) return colors.surface_2.withAlpha(@min(96, colors.surface_2.a));
    var selection = colors.selection;
    const transparency = theme.materialParameters().transparency / 100;
    const start_alpha: f32 = @floatFromInt(selection.a);
    const material_alpha: f32 = @floatFromInt(theme.states().selected.a);
    selection.a = @intFromFloat(@round(start_alpha + (material_alpha - start_alpha) * transparency));
    const opacity = @as(f32, @floatFromInt(selection.a)) / 255;
    const composite = ui.Color.lerp(theme.baseColors().surface_1.withAlpha(255), selection.withAlpha(255), opacity);
    if (@import("theme_states.zig").contrast(composite, colors.fg_1) < @import("theme_states.zig").text_min) return theme.states().selected;
    return selection;
}
pub fn host(selected: bool, hot: bool) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = hostHeight() },
        .direction = .row,
        .align_items = .center,
        .gap = 8,
        .padding = .{ .left = 8, .right = 8 },
        .background = if (selected) (if (hot and theme.windowActive()) theme.states().selected_hover else hostSelection()) else if (hot) theme.states().hover else ui.Color.TRANSPARENT,
        .glass = if (selected) subtleGlass() else null,
        .corner_radius = 8,
        .border = .{ .width = if (selected) theme.glassRimWidth() else 0, .radius = 8, .color = theme.glassRim() },
        .flex_shrink = 0,
        .min_width = 0,
    };
}
pub fn content() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } }, .width = .fill(), .height = .fill(), .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 8, .right = 5 }, .min_width = 0 };
}
pub fn titleViewport() ui.BoxStyle {
    return .{ .height = .{ .px = 18 }, .width = .{ .grow = .{ .min = 0 } }, .flex = 1, .flex_shrink = 1, .min_width = 0, .overflow = .hidden, .direction = .row, .align_items = .center };
}
pub fn hostTrailing() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = host_connect_size }, .direction = .row, .align_items = .center, .gap = host_action_gap, .flex_shrink = 0 };
}
pub fn groupTrailing() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = action_size }, .direction = .row, .align_items = .center, .justify = .end, .gap = 4, .flex_shrink = 0 };
}
pub fn hostConnect() ui.BoxStyle {
    var value = action(host_connect_size);
    value.background = ui.Color.TRANSPARENT;
    value.glass = null;
    value.border = .{ .width = 0, .radius = host_connect_size / 2, .color = ui.Color.TRANSPARENT };
    return value;
}
fn subtleGlass() ui.GlassParams {
    var glass = theme.chromeIslandGlass();
    glass.glass_intensity *= 0.55;
    glass.specular_opacity *= 0.75;
    glass.refraction_level *= 0.42;
    glass.warp_gain *= 0.42;
    glass.lens_bezel_px = 6.0;
    glass.lens_height_px = 4.0;
    glass.lens_base_px = 10.0;
    if (glass.glass_tint) |tint| glass.glass_tint = tint.withAlpha(tint.a / 3);
    return glass;
}
/// Host icon slot: the icon button and the hop badge share this 15x15 box.
pub fn hostIconFrame() ui.BoxStyle {
    return .{ .width = .{ .px = host_icon_size }, .height = .{ .px = host_icon_size }, .direction = .row, .align_items = .center, .justify = .center, .flex_shrink = 0 };
}
/// The host icon doubles as the live-chain entry; it stays a bare 15x15 box.
pub fn hostChain() ui.BoxStyle {
    return .{ .width = .{ .px = host_icon_size }, .height = .{ .px = host_icon_size }, .padding = .{}, .align_items = .center, .justify = .center, .background = ui.Color.TRANSPARENT, .border = .{ .width = 0, .radius = 4 }, .cursor = .pointer, .flex_shrink = 0 };
}
/// Diameter of the hop badge. It only ever carries one digit, so the circle is
/// fixed instead of growing with the text.
pub const host_hops_size: f32 = 10;
/// Pin the centre to the top-right corner (still on the 45° diagonal).
/// No extra outward offset: even a compact 26pt row must clear the whole rim.
/// Multi-hop count is a red dot resting on the icon's top-right corner. The
/// digit uses the ink that contrasts with that fill, and a 1pt rim of the row
/// surface separates the circle from the OS artwork underneath.
pub fn hostHopsBadge() ui.BoxStyle {
    const radius = host_hops_size / 2;
    return .{ .position = .absolute, .inset = .{ .right = .{ .px = -radius }, .top = .{ .px = -radius } }, .width = .{ .px = host_hops_size }, .height = .{ .px = host_hops_size }, .padding = .{}, .direction = .row, .align_items = .center, .justify = .center, .background = theme.current().danger, .border = .{ .width = 0.8, .radius = radius, .color = hostHopsRing() }, .flex_shrink = 0, .hit_behavior = .pass_through };
}
/// Rim colour: the row surface the badge is painted over.
pub fn hostHopsRing() ui.Color {
    return theme.current().surface_1;
}
pub fn hostHopsText() ui.TextStyle {
    return .{ .font_size = 7.5, .font_weight = 700, .line_height = 1, .color = @import("theme_states.zig").foreground(theme.current().danger), .text_align = .center, .use_monospace_font = true, .selectable = false };
}
pub fn icon(size: f32) ui.Style {
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 };
}
pub fn text(size: f32, weight: u16, secondary: bool) ui.TextStyle {
    return .{ .font_size = size, .font_weight = weight, .line_height = if (size == 13) 20.0 / 13.0 else if (size >= 12) 18.0 / size else 16.0 / size, .color = if (secondary) theme.current().fg_2 else theme.current().fg_1, .selectable = false, .text_overflow = .ellipsis };
}
pub fn status(online: bool) ui.BoxStyle {
    return .{ .width = .{ .px = 6 }, .height = .{ .px = 6 }, .background = if (online) theme.current().ok else theme.current().fg_3, .border = .{ .radius = 3 }, .flex_shrink = 0 };
}
pub fn group() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = groupHeight() }, .padding = .{ .left = 0, .right = 8 }, .direction = .row, .align_items = .center, .gap = 6, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn groupContent() ui.BoxStyle {
    var value = content();
    // The panel already contributes 10pt; keep counts 14pt from the edge.
    value.padding = .{ .left = 0, .right = 4 };
    value.gap = 5;
    return value;
}
pub fn badgeInk() ui.Color {
    return theme.current().fg_1.withAlpha(19); // 7.5% neutral tint, independent of group color.
}
pub fn badge(count: usize) ui.BoxStyle {
    // Reserve a fixed slot for up to three digits, growing left for larger counts.
    const extra: f32 = @floatFromInt(std.fmt.count("{d}", .{count}) -| 3);
    return .{ .width = .{ .px = 22 + extra * 7 }, .height = .{ .px = 16 }, .direction = .row, .align_items = .center, .justify = .center, .background = badgeInk(), .padding = .{}, .border = .{ .radius = 5 }, .flex_shrink = 0 };
}
pub fn badgeText() ui.TextStyle {
    return .{ .font_size = 10.5, .font_weight = 500, .line_height = 16.0 / 10.5, .color = theme.current().fg_2, .text_align = .center, .use_monospace_font = true, .selectable = false, .text_overflow = .clip };
}
pub fn badgeLabel() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .flex_shrink = 0 };
}
pub fn menu(height: f32) ui.BoxStyle {
    return .{ .width = .{ .px = 258 }, .height = .{ .px = height }, .direction = .column, .gap = 1, .padding = ui.Padding.all(14), .background = theme.current().overlay, .border = .{ .radius = 11 }, .shadow = .{ .offset_y = 4, .blur = 10, .color = theme.current().shadow.withAlpha(if (theme.currentName() == .dark) 51 else if (theme.currentName() == .light) 18 else 20) } };
}
pub fn menuRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 30 }, .direction = .row, .align_items = .center, .justify = .start, .gap = 6, .padding = ui.Padding.all(6), .background = ui.Color.TRANSPARENT, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn hint() ui.BoxStyle {
    return .{ .padding = .{ .top = 8, .bottom = 8, .left = 10, .right = 10 }, .direction = .column, .gap = 4, .background = theme.current().overlay, .border = .{ .radius = 8 } };
}
pub fn rail(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = collapsed_width }, .height = .fill(), .direction = .column, .align_items = .center, .gap = 10, .padding = .{ .top = 12, .bottom = 8 }, .background = theme.current().surface_1, .border = .{ .radius = 11 }, .flex_shrink = 0 };
}
pub fn collectionEntry() ui.BoxStyle {
    var value = action(32);
    value.background = theme.current().accent;
    value.border = .{ .radius = 8 };
    return value;
}
pub fn detail() ui.BoxStyle {
    return .{ .width = .{ .px = 344 }, .height = .{ .px = 128 }, .min_height = 128, .direction = .column, .padding = .{ .top = 10, .bottom = 14, .left = 14, .right = 14 }, .gap = 0, .background = theme.current().overlay, .border = .{ .radius = 14 }, .shadow = .{ .offset_y = 4, .blur = 10, .color = theme.current().shadow.withAlpha(if (theme.currentName() == .dark) 51 else if (theme.currentName() == .light) 18 else 20) } };
}
pub fn repaint(node: *ui.Node, old: theme.Colors) void {
    // Button owns reactive styles, including the in-flight background color.
    // An imperative repaint becomes an inline override and can pin an
    // interpolated old-theme color above its base_style signal forever.
    if (node.meta.ownership.meta.component_name) |name| if (std.mem.eql(u8, name, "Button")) return;
    node.setBackground(remap(node.getBackground(), old));
    node.setBorderColor(remap(node.style.border.color, old));
    if (node.getText()) |value| node.setTextColor(theme.remapUiInk(value.color, old));
    if (node.getIcon()) |value| _ = node.setTint(theme.remapUiInk(value.tint, old));
    if (node.getImage()) |value| _ = node.setTint(theme.remapUiInk(value.tint, old));
    for (node.children.items) |child| repaint(child, old);
}
fn remap(value: ui.Color, old: theme.Colors) ui.Color {
    if (theme.remapUiSurface(value, old)) |next| return next;
    const current = theme.current();
    inline for (@typeInfo(theme.Colors).@"struct".field_names) |field| if (ui.Color.eql(value, @field(old, field))) return @field(current, field);
    return value;
}

pub fn railHost(selected: bool) ui.BoxStyle {
    var value = railAction(32);
    if (selected) {
        // Figma 231 selected rail: Dark #6164ec, Light/Sauber accent.
        // The selected surface is a light tint; status remains the icon tint.
        // Only the complete default Dark palette has the prototype's
        // #6164ec exception; custom palettes retain their own accent hue.
        value.background = (if (std.meta.eql(theme.baseColors(), theme.colors(.dark))) ui.Color.hex(0x6164ec) else theme.current().accent).withAlpha(64);
    }
    return value;
}
pub fn railDetail() ui.BoxStyle {
    return .{ .width = .{ .px = 320 }, .height = .{ .fit = .{} }, .direction = .column, .padding = ui.Padding.all(14), .gap = 8, .background = theme.current().overlay, .border = .{ .radius = 11 }, .flex_shrink = 0 };
}
pub fn railDetailButton(width: f32) ui.BoxStyle {
    return .{ .width = .{ .px = width }, .height = .{ .px = 30 }, .padding = ui.Padding.all(0), .font_size = 12, .font_weight = 500, .border = .{ .radius = 8 }, .flex_shrink = 0 };
}
