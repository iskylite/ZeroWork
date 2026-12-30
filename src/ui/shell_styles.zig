const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");

pub const LayoutMetrics = struct {
    outer: f32,
    gap: f32,
    title_gap: f32,
    card_radius: f32,
    terminal_h: f32,
    terminal_v: f32,
};

const comfortable: LayoutMetrics = .{ .outer = 6, .gap = 8, .title_gap = 6, .card_radius = theme.radius.card_comfortable, .terminal_h = 11, .terminal_v = 4 };
const compact: LayoutMetrics = .{ .outer = 6, .gap = 6, .title_gap = 6, .card_radius = theme.radius.card_compact, .terminal_h = 8, .terminal_v = 3 };

pub fn layoutMetrics() LayoutMetrics {
    return switch (theme.density()) {
        .comfortable => comfortable,
        .compact => compact,
    };
}

pub fn gripMargin() ui.Padding {
    const spacing = layoutMetrics().gap;
    return .{ .left = -spacing, .right = -spacing };
}

/// Workspace paint owns its own depth and must retain its optical recipe
/// when the floating-surface policy processes surrounding overlays.
pub fn markGlass(node: *ui.Node) void {
    if (node.meta.ownership.meta.component_name == null) node.meta.ownership.meta.component_name = "WorkspaceGlass";
}

pub fn applyGlass(allocator: std.mem.Allocator, node: *ui.Node, glass: ?ui.GlassParams) void {
    if (std.meta.eql(node.style.glass_params(), glass)) return;
    const ext = node.style.ensureExtFallible(allocator) catch return;
    ext.glass = glass;
    node.markRenderDirty();
}

pub const outer = comfortable.outer;
pub const gap = comfortable.gap;
pub const card_radius = comfortable.card_radius;
pub const title_height: f32 = 28;

/// Immersive chrome floats the title bar over the content and hides it, so the
/// columns below run to the window top again and the rails have to clear the
/// traffic lights with their own inner padding. The shell publishes this once
/// per frame; every rail recipe reads it while it builds.
var immersive_chrome: bool = false;

pub fn setImmersiveChrome(value: bool) void {
    immersive_chrome = value;
}

pub fn immersiveChrome() bool {
    return immersive_chrome;
}

/// Extra inner top padding a rail needs when it starts at the window top.
pub fn railTopClearance() f32 {
    return if (immersive_chrome) title_height + layoutMetrics().title_gap else 0;
}
pub const status_height: f32 = @import("v3_geometry.zig").status_height;
pub const sidebar_width: f32 = @import("sidebar_model.zig").default_width;
pub const sidebar_collapsed: f32 = 0;
// Native traffic lights are hosted above the sidebar, outside the tool row.
pub const title_controls_inset: f32 = 72;
pub const title_content_inset: f32 = 10;

/// Left segment of the fixed title bar. It only covers the native traffic
/// lights and carries the rail's show/hide control right after them, so the
/// tab track starts next to it rather than at the far edge of the sidebar.
pub fn titleRail(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = titleRailWidth(sidebar_width) }, .height = .{ .px = title_height }, .flex_shrink = 0, .direction = .row, .align_items = .center, .justify = .end, .padding = .{ .right = titleRailInset() } };
}
/// Right inset of the rail control: the gap the track starts after.
pub fn titleRailInset() f32 {
    return 8;
}
/// The rail segment is independent of the rail column: the traffic lights plus
/// the collapse control, so the tabs start at the same x in both rail states.
pub fn titleRailWidth(_: f32) f32 {
    return titleRailHiddenWidth();
}
pub fn titleRailHiddenWidth() f32 {
    return title_controls_inset + title_height + titleRailInset();
}
pub fn titlePaddingForChrome(chrome: anytype) ui.Padding {
    _ = chrome;
    return .{};
}

/// Apply after theme publication: boxStyled replays its windowed default.
/// Compare the retained node itself so a theme replay cannot mask the change.
pub fn syncTitleChrome(allocator: std.mem.Allocator, node: *ui.Node, chrome: anytype) bool {
    const padding = titlePaddingForChrome(chrome);
    if (std.meta.eql(node.style.padding, padding)) return false;
    node.setStyleInline(allocator, .{ .padding = padding });
    return true;
}

/// The title bar is one fixed row across the window; the title rail reserves
/// the native controls and the rail column, so the bar itself never pads for a
/// hidden sidebar. Kept as the single reconciliation point for that invariant.
pub fn syncWorkspaceChrome(allocator: std.mem.Allocator, node: *ui.Node, chrome: anytype, hidden_sidebar: bool) bool {
    _ = chrome;
    _ = hidden_sidebar;
    // A retained bar must not carry a previous layout's inset forward.
    if (std.meta.eql(node.style.padding, ui.Padding{})) return false;
    node.setStyleInline(allocator, .{ .padding = .{} });
    return true;
}

/// Registry tokens reuse one address. Publish a different, window-owned
/// snapshot so Cx and native widgets observe each actual palette change.
/// Allocate this through cx.bindState to keep both addresses valid for Cx.
pub const ThemePublication = struct {
    snapshots: [2]ui.ThemeTokens = undefined,
    slot: u1 = 0,

    pub fn publish(self: *ThemePublication, cx: *ui.Cx, prepared: *const ui.ThemeTokens) void {
        self.slot ^= 1;
        self.snapshots[self.slot] = prepared.*;
        cx.setTheme(&self.snapshots[self.slot]);
    }
};

pub fn root(_: *const ui.ThemeTokens) ui.BoxStyle {
    // Retained portal wrappers can have zero height while still participating
    // in flex gap. Space the three chrome sections themselves instead.
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .padding = ui.Padding.all(layoutMetrics().outer), .gap = 0, .background = theme.current().app };
}
pub fn title(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = title_height }, .margin = .{ .bottom = layoutMetrics().title_gap }, .flex_shrink = 0, .direction = .row, .align_items = .center, .background = ui.Color.TRANSPARENT };
}
pub fn floating(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .height = .{ .px = 44 }, .direction = .row, .align_items = .center, .padding = ui.Padding.all(6), .gap = 8, .flex_shrink = 0, .background = chromeCoat(), .glass = theme.chromeIslandGlass(), .border = .{ .width = theme.glassRimWidth(), .radius = 14, .color = theme.glassRim() }, .shadow = .{ .blur = 14, .offset_y = 3, .color = theme.baseColors().shadow.withAlpha(18) } };
}
/// Compact top-level chrome; content-page toolbars retain floating().
pub fn titleFloating(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .height = .{ .px = title_height }, .direction = .row, .align_items = .center, .padding = ui.Padding.ZERO, .gap = 4, .flex_shrink = 0, .background = ui.Color.TRANSPARENT };
}
pub fn titleFloatingSquare(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = titleFloating(t);
    style.width = .{ .px = title_height };
    style.justify = .center;
    return style;
}
pub fn tabTrack(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .flex = 1, .min_width = 0, .height = .{ .px = title_height }, .direction = .row, .align_items = .center, .background = ui.Color.TRANSPARENT };
}
pub fn titleDivider(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 1 }, .height = .{ .px = 12 }, .margin = .{ .left = 4, .right = 4 }, .background = theme.current().fg_1.withAlpha(if (ui.a11y.preferences.increaseContrast()) 72 else 30), .hit_behavior = .pass_through, .flex_shrink = 0 };
}
fn chromeCoat() ui.Color {
    const c = theme.current();
    return c.overlay.withAlpha(@intCast((@as(u16, c.overlay.a) * 225 + 127) / 255));
}
pub fn tabCapsule(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = titleFloating(t);
    style.width = .{ .fit = .{} };
    style.min_width = 0;
    style.flex_shrink = 1;
    style.gap = 0;
    style.padding = ui.Padding.all(2);
    style.border = .{ .width = 0.5, .color = theme.current().fg_1.withAlpha(if (theme.currentName() == .dark) 22 else 14), .radius = title_height / 2 };
    style.background = tabCapsuleCoat();
    return style;
}
pub fn tabCapsuleCoat() ui.Color {
    const alpha: u8 = if (ui.a11y.preferences.increaseContrast()) 34 else if (theme.isDefaultDark()) 13 else if (theme.currentName() == .dark) 18 else 11;
    return theme.current().fg_1.withAlpha(alpha);
}
pub fn body(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0, .direction = .row, .gap = layoutMetrics().gap };
}
// Outer card edges use a subtle exterior hairline outline in glass modes so
// the native inner optical rim is never overwritten. Matte and high-contrast
// modes keep their drawn border.
pub fn workspaceBorder() ui.Border {
    const radius = layoutMetrics().card_radius;
    if (theme.surfaceStyle() != .use_theme and !ui.a11y.preferences.increaseContrast())
        return .{ .width = 0, .color = ui.Color.TRANSPARENT, .radius = radius };
    return .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = radius };
}

pub fn workspaceOutline() ui.Outline {
    if (theme.surfaceStyle() == .use_theme or ui.a11y.preferences.increaseContrast())
        return .{ .width = 0, .color = ui.Color.TRANSPARENT };
    const dark = theme.currentName() == .dark;
    const width: f32 = if (dark) 0.75 else 0.5;
    const alpha: u8 = if (dark) (if (theme.windowActive()) 72 else 54) else (if (theme.windowActive()) 22 else 14);
    return .{ .width = width, .offset = 0, .color = ui.Color.BLACK.withAlpha(alpha) };
}

pub fn workspaceCardShape() ui.ShapeSpec {
    return if (theme.surfaceStyle() == .use_theme) .rounded_rect else .continuous_rect;
}

pub fn workspaceHighlight() @typeInfo(@FieldType(ui.BoxStyle, "inset_shadow")).optional.child {
    if (theme.surfaceStyle() == .use_theme or ui.a11y.preferences.increaseContrast()) return cardHighlight();
    const dark = theme.currentName() == .dark;
    return .{ .blur = 5.0, .offset_y = 1.5, .color = ui.Color.WHITE.withAlpha(if (dark) 26 else 165) };
}

pub fn sidebar(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    return .{ .shadow = workspaceShadow(), .width = .{ .px = sidebar_width }, .height = .fill(), .flex_shrink = 0, .direction = .column, .background = c.surface_1, .glass = theme.sidebarGlass(), .border = workspaceBorder(), .outline = workspaceOutline(), .shape = workspaceCardShape(), .inset_shadow = cardHighlight(), .overflow = .hidden };
}
pub fn workspaceShadow() ui.Shadow {
    if (ui.a11y.preferences.increaseContrast()) {
        var shadow = cardShadow();
        shadow.offset_y = 1;
        return shadow;
    }
    const dark = theme.currentName() == .dark;
    const active = theme.windowActive();
    if (dark) return .{ .blur = 10.0, .offset_y = 2.5, .color = theme.current().shadow.withAlpha(if (active) 54 else 36) };
    return .{ .blur = 8.0, .offset_y = 2.0, .color = ui.Color.BLACK.withAlpha(if (active) 14 else 9) };
}
pub fn terminalShadow(raised: bool) ui.Shadow {
    const dark = theme.currentName() == .dark;
    const shadow = theme.current().shadow;
    if (raised) return .{ .blur = 26, .offset_y = 10, .color = shadow.withAlpha(@max(shadow.a, if (dark) @as(u8, 112) else 59)) };
    return workspaceShadow();
}
pub fn pane(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    const opacity: u8 = @intCast((@as(u16, c.surface_1.a) * 235 + 127) / 255);
    return .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0, .direction = .column, .background = c.terminal.withAlpha(opacity), .glass = theme.contentCardGlass(), .border = workspaceBorder(), .outline = workspaceOutline(), .shape = workspaceCardShape(), .inset_shadow = cardHighlight(), .shadow = terminalShadow(false), .overflow = .hidden, .overflow_hidden = true };
}
pub fn status(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    return .{ .shadow = cardShadow(), .inset_shadow = cardHighlight(), .width = .fill(), .height = .{ .px = status_height }, .flex_shrink = 0, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 10, .right = 10 }, .background = c.surface_1, .border = .{ .width = 0, .color = c.border, .radius = layoutMetrics().card_radius }, .shape = workspaceCardShape() };
}
pub fn settingsBackdrop(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .position = .absolute,
        .inset = .{ .top = .{ .px = 0 }, .right = .{ .px = 0 }, .bottom = .{ .px = 0 }, .left = .{ .px = 0 } },
        .width = .fill(),
        .height = .fill(),
        .hit_behavior = .@"opaque",
        .hit_roles = .{ .pointer = true, .scroll = true },
        .direction = .column,
        .align_items = .center,
        .justify = .center,
        .background = ui.Color.rgba(24, 24, 27, 41),
    };
}

test "light settings surfaces stay light across transparency and retained theme changes" {
    const previous = theme.currentName();
    const parameters = theme.materialParameters();
    defer {
        theme.select(previous);
        _ = theme.setMaterialParameters(parameters.transparency, parameters.blur);
    }
    theme.select(.dark);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const publication = try cx.bindState(ThemePublication, .{});
    publication.publish(cx, theme.widgetTheme(.dark));
    const backdrop = try ui.boxStyled(cx, settingsBackdrop, .{});
    cx.root = backdrop;
    const id = backdrop.id;
    for ([_]theme.Name{ .light, .sauber, .dark }) |name| {
        for ([_]f32{ 0, 50, 75, 100 }) |transparency| {
            theme.select(name);
            _ = theme.setMaterialParameters(transparency, 0);
            publication.publish(cx, theme.widgetTheme(name));
            try std.testing.expectEqual(id, backdrop.id);
            try std.testing.expectEqual(ui.Color.rgba(24, 24, 27, 41), backdrop.getBackground());
            if (name != .dark) {
                const card = theme.settingsCard();
                try std.testing.expect(card.r > 210 and card.g > 210 and card.b > 210);
                try std.testing.expectEqual(theme.current().surface_2.a, card.a);
            }
        }
    }
}

pub fn settingsPanel(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    const min_alpha: u8 = if (dark) 228 else 236;
    const alpha: u8 = if (theme.materialParameters().transparency == 0) (if (dark) 248 else 252) else @max(min_alpha, c.overlay.a);
    return .{ .width = .{ .px = @import("v3_geometry.zig").settings_width }, .height = .{ .px = @import("v3_geometry.zig").settings_height }, .direction = .row, .background = c.overlay.withAlpha(alpha), .glass = theme.floatingPaneGlass(), .shape = workspaceCardShape(), .border = .{ .width = 0.75, .radius = theme.radius.dialog, .color = if (dark) ui.Color.WHITE.withAlpha(32) else c.border.withAlpha(135) }, .shadow = .{ .blur = 32, .offset_y = 14, .color = c.shadow }, .overflow_hidden = true, .hit_behavior = .@"opaque", .hit_roles = .{ .pointer = true, .scroll = true } };
}
pub fn settingsBody(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .row };
}
pub fn settingsNavigation(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    const bg = if (dark)
        ui.Color.lerp(c.overlay.withAlpha(255), c.surface_1.withAlpha(255), 0.55).withAlpha(@max(@as(u8, 224), @min(@as(u8, 238), c.overlay.a)))
    else
        ui.Color.lerp(c.overlay.withAlpha(255), c.surface_2.withAlpha(255), 0.42).withAlpha(@max(@as(u8, 236), @min(@as(u8, 246), c.overlay.a)));
    return .{
        .width = .{ .px = @import("v3_geometry.zig").settings_sidebar },
        .height = .fill(),
        .flex_shrink = 0,
        .direction = .column,
        .gap = 8,
        .padding = .{ .left = 10, .right = 10, .top = 12, .bottom = 12 },
        .background = bg,
        .border = .{ .side_widths = .{ 0, 1, 0, 0 }, .color = c.border.withAlpha(if (dark) 120 else 140), .radius = 0 },
        .overflow = .hidden,
    };
}
pub fn settingsContent(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    const bg = if (dark)
        c.overlay.withAlpha(238)
    else
        ui.Color.lerp(c.overlay.withAlpha(255), ui.Color.WHITE, 0.35).withAlpha(244);
    return .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0, .direction = .column, .background = bg };
}
pub fn toolbarButton(allocator: std.mem.Allocator, node: *ui.Node) void {
    const c = theme.current();
    node.setStyleInline(allocator, .{ .width = .{ .px = @import("v3_geometry.zig").icon_action }, .height = .{ .px = @import("v3_geometry.zig").icon_action }, .corner_radius = 12, .padding = ui.Padding.ZERO, .flex_shrink = 0, .border = .{ .width = 0, .color = c.border, .radius = 12 } });
}

// Compact native workspace tool hit target.
pub fn titleToolbarButton(allocator: std.mem.Allocator, node: *ui.Node) void {
    toolbarButton(allocator, node);
    node.setStyleInline(allocator, .{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .corner_radius = 13, .border = .{ .width = 0, .radius = 13 } });
}

pub fn emptyGuide(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 520 }, .max_width = 520, .height = .{ .fit = .{} }, .flex_shrink = 0, .direction = .column, .align_items = .center, .padding = .ZERO, .gap = 13 };
}
pub fn emptyActions(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .height = .{ .px = 38 }, .margin = .{ .top = 5 }, .flex_shrink = 0, .direction = .row, .gap = 8, .align_items = .center };
}

pub fn collapsedSidebar(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    return .{ .shadow = cardShadow(), .inset_shadow = cardHighlight(), .width = .{ .px = sidebar_collapsed }, .height = .fill(), .flex_shrink = 0, .direction = .column, .align_items = .center, .gap = 4, .padding = .{ .top = 8, .bottom = 8 }, .background = c.surface_1, .border = .{ .width = 0, .color = c.border, .radius = layoutMetrics().card_radius }, .shape = workspaceCardShape() };
}

pub fn collapsedAction() ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .{ .px = 34 }, .height = .{ .px = 34 }, .flex_shrink = 0, .align_items = .center, .justify = .center, .padding = ui.Padding.ZERO, .background = ui.Color.TRANSPARENT, .border = .{ .width = 0, .color = c.border, .radius = 9 } };
}

test "workspace shell density preserves glass hierarchy and terminal insets" {
    const saved_style = theme.surfaceStyle();
    const saved_density = theme.density();
    const saved_active = theme.windowActive();
    defer theme.setSurfacePreferences(saved_style, saved_density, saved_active);

    const tokens = theme.widgetTheme(theme.currentName());
    theme.setSurfacePreferences(.blend_theme, .comfortable, true);
    try std.testing.expectEqual(ui.Padding.all(6), root(tokens).padding.?);
    try std.testing.expectEqual(@as(f32, 8), body(tokens).gap.?);
    try std.testing.expectEqual(@as(f32, 40), layoutMetrics().outer + title(tokens).height.?.px + title(tokens).margin.?.bottom);
    try std.testing.expectEqual(ui.Color.TRANSPARENT, title(tokens).background.?);
    try std.testing.expect(title(tokens).glass == null);
    try std.testing.expectEqual(@as(f32, 12), pane(tokens).border.?.radius);
    try std.testing.expectEqual(sidebar(tokens).border, pane(tokens).border);
    try std.testing.expectEqual(@as(f32, 0), pane(tokens).border.?.width);
    try std.testing.expect(pane(tokens).outline.?.width > 0);
    try std.testing.expectEqual(ui.ShapeSpec.continuous_rect, pane(tokens).shape.?);
    try std.testing.expectEqual(@as(u8, 0), pane(tokens).inset_shadow.?.color.a);
    try std.testing.expectEqual(ui.Padding{ .left = -8, .right = -8 }, gripMargin());
    try std.testing.expectEqual(ui.Padding{ .left = 11, .right = 11, .top = 4, .bottom = 4 }, @import("terminal_styles.zig").contentPadding(false));
    try std.testing.expectEqual(sidebar(tokens).inset_shadow, pane(tokens).inset_shadow);
    try std.testing.expectEqual(sidebar(tokens).shadow, pane(tokens).shadow);
    const active_lens = @import("workspace_tab_styles.zig").tab(120, true, false);
    try std.testing.expect(active_lens.glass == null);
    try std.testing.expectEqual(@as(f32, 0.5), active_lens.border.?.width);
    try std.testing.expectEqual(@as(f32, 0), active_lens.outline.?.width);
    try std.testing.expect(active_lens.inset_shadows == null);
    try std.testing.expect(active_lens.inset_shadow != null);
    try std.testing.expectEqual(@as(f32, 4.0), active_lens.shadow.?.blur);
    try std.testing.expectEqual(@as(f32, 1.0), active_lens.shadow.?.offset_y);

    theme.setSurfacePreferences(.blend_theme, .compact, false);
    try std.testing.expectEqual(ui.Padding.all(6), root(tokens).padding.?);
    try std.testing.expectEqual(@as(f32, 6), body(tokens).gap.?);
    try std.testing.expectEqual(@as(f32, 6), title(tokens).margin.?.bottom);
    try std.testing.expectEqual(@as(f32, 10), pane(tokens).border.?.radius);
    try std.testing.expectEqual(ui.Padding{ .left = -6, .right = -6 }, gripMargin());
    try std.testing.expectEqual(ui.Padding{ .left = 8, .right = 8, .top = 3, .bottom = 3 }, @import("terminal_styles.zig").contentPadding(true));
    const idle_lens = @import("workspace_tab_styles.zig").tab(120, true, false);
    try std.testing.expect(idle_lens.shadow == null);
    try std.testing.expect(idle_lens.glass == null);
    const sidebar_styles = @import("sidebar_styles.zig");
    try std.testing.expect(sidebar_styles.host(false, true).glass == null);
    try std.testing.expectEqual(@as(f32, 13), sidebar_styles.search().border.?.radius);
    try std.testing.expectEqual(@as(f32, 26), sidebar_styles.search().height.?.px);
    try std.testing.expectEqual(@as(f32, 12), sidebar_styles.hostConnect().border.?.radius);
    try std.testing.expect(sidebar_styles.hostConnect().glass == null);
    try std.testing.expectEqual(@as(u8, 0), sidebar_styles.hostConnect().background.?.a);
    try std.testing.expectEqual(@as(f32, 8), sidebar_styles.footer().border.?.radius);
    for ([_]ui.BoxStyle{ sidebar(tokens), pane(tokens), sidebar_styles.search() }) |style| {
        try std.testing.expect(!style.glass.?.capture_current_target);
    }
    for ([_]ui.BoxStyle{ titleFloating(tokens), titleFloatingSquare(tokens), tabCapsule(tokens) }) |style| {
        try std.testing.expect(style.glass == null and style.shadow == null);
        try std.testing.expectEqual(@as(f32, 28), style.height.?.px);
    }
    const square = titleFloatingSquare(tokens);
    try std.testing.expectEqual(@as(f32, 28), square.width.?.px);
    try std.testing.expectEqual(ui.Color.TRANSPARENT, square.background.?);
    const track = tabCapsule(tokens);
    try std.testing.expectEqual(@as(f32, 14), track.border.?.radius);
    try std.testing.expectEqual(ui.Sizing{ .fit = .{} }, track.width.?);
    try std.testing.expectEqual(ui.Padding.all(2), track.padding.?);
    try std.testing.expectEqual(@as(f32, 0), track.min_width.?);
    try std.testing.expect(sidebar_styles.host(true, false).glass == null);
    try std.testing.expect(sidebar_styles.footer().glass == null);
}

test "shell publishes reused registry tokens and repaints retained chrome" {
    const previous = theme.currentName();
    defer theme.select(previous);
    var registry = try @import("../config/theme_registry.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const publication = try cx.bindState(ThemePublication, .{});
    theme.selectTokens(registry.get("dark").?.ui_tokens);
    const prepared = theme.widgetTheme(theme.currentName());
    publication.publish(cx, prepared);
    const shell = try ui.boxStyled(cx, root, .{});
    cx.root = shell;
    const titlebar = try ui.boxStyled(cx, title, .{});
    try shell.appendChild(cx.allocator, titlebar);
    const side = try ui.boxStyled(cx, sidebar, .{});
    try shell.appendChild(cx.allocator, side);
    const title_id = titlebar.id;
    const side_id = side.id;
    const content = try ui.boxStyled(cx, pane, .{});
    try shell.appendChild(cx.allocator, content);
    const content_id = content.id;
    var previous_publication = cx.tokens;
    for ([_][]const u8{ "light", "sauber", "dark" }, [_]f32{ 860, 1185, 1440 }) |id, width| {
        cx.setViewport(width, 590);
        theme.selectTokens(registry.get(id).?.ui_tokens);
        // The prepared registry address never changes, so passing it straight
        // to Cx.setTheme would skip the second and following updates.
        try std.testing.expectEqual(prepared, theme.widgetTheme(theme.currentName()));
        publication.publish(cx, prepared);
        try std.testing.expect(cx.tokens != previous_publication);
        previous_publication = cx.tokens;
        const c = theme.current();
        try std.testing.expectEqual(c.app, shell.getBackground());
        try std.testing.expectEqual(ui.Color.TRANSPARENT, titlebar.getBackground());
        cx.layout();
        try std.testing.expect(titlebar.style.multi_gradient() == null);
        try std.testing.expect(titlebar.style.glass_params() == null);
        try std.testing.expectEqual(c.surface_1, side.getBackground());
        try std.testing.expectEqual(pane(cx.tokens).background.?, content.getBackground());
        try std.testing.expectEqual(content_id, content.id);
        try std.testing.expectEqual(layoutMetrics().card_radius, content.style.border.radius);
        try std.testing.expect(!content.style.glass_params().?.capture_current_target);
        try std.testing.expect(content.style.glass_params().?.refraction_level <= 0.26);
        try std.testing.expect(titlebar.style.shadow() == null);
        try std.testing.expectEqual(sidebar(cx.tokens).shadow.?.color, side.style.shadow().?.color);
        try std.testing.expectEqual(c.fg_1, cx.tokens.tokens.color.fg_primary);
        try std.testing.expectEqual(title_id, titlebar.id);
        try std.testing.expectEqual(side_id, side.id);
        try std.testing.expectEqual(title_height, titlebar.style.height.px);
        try std.testing.expectEqual(sidebar_width, side.style.width.px);
    }
}

test "global material publication repaints retained shell after an image becomes ready" {
    const saved_parameters = theme.materialParameters();
    defer _ = theme.setMaterialParameters(saved_parameters.transparency, saved_parameters.blur);
    _ = theme.setMaterialParameters(75, 24);
    const previous = theme.currentName();
    const was_visible = theme.materialVisible();
    defer {
        theme.select(previous);
        _ = theme.setMaterialVisible(was_visible);
    }
    _ = theme.setMaterialVisible(false);
    theme.select(.dark);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const publication = try cx.bindState(ThemePublication, .{});
    publication.publish(cx, theme.widgetTheme(.dark));
    const shell = try ui.boxStyled(cx, root, .{});
    cx.root = shell;
    const recipes = .{ title, sidebar, status, settingsPanel, settingsNavigation };
    var nodes: [recipes.len]*ui.Node = undefined;
    var ids: [recipes.len]u32 = undefined;
    inline for (recipes, 0..) |recipe, index| {
        nodes[index] = try ui.boxStyled(cx, recipe, .{});
        ids[index] = nodes[index].id;
        try shell.appendChild(cx.allocator, nodes[index]);
    }
    const revision = cx.theme_version;
    _ = theme.setMaterialVisible(true);
    publication.publish(cx, theme.widgetTheme(.dark));
    try std.testing.expect(cx.theme_version > revision);
    try std.testing.expectEqual(@as(u8, 0), shell.getBackground().a);
    inline for (recipes, 0..) |recipe, index| {
        const node = nodes[index];
        try std.testing.expectEqual(ids[index], node.id);
        try std.testing.expectEqual(recipe(cx.tokens).background, node.getBackground());
        try std.testing.expect(node.getBackground().a < 255);
    }
    try std.testing.expectEqual(title_height, nodes[0].style.height.px);
    try std.testing.expectEqual(sidebar_width, nodes[1].style.width.px);
    try std.testing.expectEqual(status_height, nodes[2].style.height.px);
    try std.testing.expectEqual(@import("v3_geometry.zig").settings_width, nodes[3].style.width.px);
    try std.testing.expectEqual(@import("v3_geometry.zig").settings_sidebar, nodes[4].style.width.px);
    _ = theme.setMaterialVisible(false);
    publication.publish(cx, theme.widgetTheme(.dark));
    for (nodes, 0..) |node, index| {
        if (index == 3) {
            try std.testing.expect(node.getBackground().a >= 228);
        } else if (index == 4) {
            try std.testing.expect(node.getBackground().a >= 224);
        } else {
            const expected = if (index == 0) @as(u8, 0) else theme.current().surface_1.a;
            try std.testing.expectEqual(expected, node.getBackground().a);
        }
    }
    try std.testing.expectEqual(@as(u8, 0), shell.getBackground().a);
}

pub fn emptyTitle(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 17, .font_weight = 700, .line_height = 24.0 / 17.0, .color = theme.current().fg_1 };
}
pub fn emptyDescription(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .line_height = 1.65, .color = theme.current().fg_2 };
}
pub fn emptyIcon(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 88 }, .height = .{ .px = 88 }, .margin = .{ .bottom = 3 }, .flex_shrink = 0, .align_items = .center, .justify = .center };
}
pub fn emptyButton(primary: bool) ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .{ .px = 156 }, .height = .{ .px = 38 }, .padding = .{ .left = 14, .right = 14 }, .gap = 7, .font_size = 12, .font_weight = 500, .background = if (primary) c.action_accent else theme.states().action, .text_color = if (primary) theme.actionForeground(c.action_accent) else c.fg_1, .corner_radius = 10, .flex_shrink = 0 };
}

pub fn cardHighlight() @typeInfo(@FieldType(ui.BoxStyle, "inset_shadow")).optional.child {
    // Keep the outer shell shadow, without a hard one-pixel highlight rim.
    return .{ .offset_y = 0, .blur = 0, .color = ui.Color.TRANSPARENT };
}
pub fn cardShadow() @typeInfo(@FieldType(ui.BoxStyle, "shadow")).optional.child {
    return .{ .blur = 4.4, .offset_y = 2, .color = theme.current().shadow };
}

test "unified corner radius scale stays consistent across tiers and densities" {
    const saved_style = theme.surfaceStyle();
    const saved_density = theme.density();
    const saved_active = theme.windowActive();
    defer theme.setSurfacePreferences(saved_style, saved_density, saved_active);

    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const tokens = theme.widgetTheme(theme.currentName());
    const dock_card = try ui.box(cx, .{}, .{});
    cx.root = dock_card;

    for ([_]struct { density: @TypeOf(saved_density), expected: f32 }{
        .{ .density = .comfortable, .expected = theme.radius.card_comfortable },
        .{ .density = .compact, .expected = theme.radius.card_compact },
    }) |case| {
        theme.setSurfacePreferences(.blend_theme, case.density, true);
        const ai_styles = @import("ai_assistant_styles.zig");
        ai_styles.dockMaterial(cx, dock_card);
        try std.testing.expectEqual(case.expected, layoutMetrics().card_radius);
        try std.testing.expectEqual(case.expected, pane(tokens).border.?.radius);
        try std.testing.expectEqual(case.expected, sidebar(tokens).border.?.radius);
        try std.testing.expectEqual(case.expected, status(tokens).border.?.radius);
        try std.testing.expectEqual(case.expected, collapsedSidebar(tokens).border.?.radius);
        try std.testing.expectEqual(case.expected, @import("local_session_styles.zig").pane().border.?.radius);
        try std.testing.expectEqual(case.expected, @import("local_status_styles.zig").bar().border.?.radius);
        try std.testing.expectEqual(case.expected, @import("file_workspace_styles.zig").card(tokens).border.?.radius);
        try std.testing.expectEqual(workspaceBorder(), @import("file_workspace_styles.zig").card(tokens).border.?);
        try std.testing.expectEqual(case.expected, @import("../plugins/bmc_ikvm/styles.zig").videoCardRadius());
        try std.testing.expectEqual(case.expected, dock_card.style.border.radius);
        try std.testing.expectEqual(workspaceBorder(), dock_card.style.border);
    }

    // Floating dialogs share `theme.radius.dialog` (14pt).
    try std.testing.expectEqual(theme.radius.dialog, settingsPanel(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("command_palette_styles.zig").panel(560, 400).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("quick_connect_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("broadcast_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("asset_action_styles.zig").panel(200).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("history_styles.zig").card().border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("ai_assistant_styles.zig").panel(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("ai_attachments_styles.zig").previewPanel().border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("ai_children_styles.zig").settings(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("ai_close_confirmation_styles.zig").chrome(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("transfer_styles.zig").v3Panel(false).border.?.radius);
    try std.testing.expectEqual(theme.radius.dialog, @import("v3_geometry.zig").overlay_radius);

    // Popovers share `theme.radius.popover` (12pt).
    try std.testing.expectEqual(theme.radius.popover, @import("session_menu_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("status_detail_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("socks_config_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("terminal_overlay_styles.zig").cataloguePanel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("ai_assistant_styles.zig").workspacePopup(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("ai_children_styles.zig").popup(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("command_history_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("notification_history_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("connection_details_styles.zig").panel(312, 1000).border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("file_actions_styles.zig").panel(true).border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("file_actions_styles.zig").panel(false).border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("status_theme_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("workspace_tab_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.popover, @import("../plugins/bmc_ikvm/styles.zig").selectDropdown().border.?.radius);

    // Toasts share `theme.radius.toast` (12pt).
    try std.testing.expectEqual(theme.radius.toast, @import("notification_styles.zig").card(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.toast, @import("terminal_search_styles.zig").panel().border.?.radius);
    try std.testing.expectEqual(theme.radius.toast, @import("terminal_styles.zig").copiedMessage(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.toast, @import("file_workspace_styles.zig").dragGhost().border.?.radius);

    // Settings inner cards share `theme.radius.inset_card` (10pt).
    const settings_styles = @import("../config/settings_styles.zig");
    try std.testing.expectEqual(theme.radius.inset_card, settings_styles.geometry.card_radius);
    try std.testing.expectEqual(theme.radius.inset_card, settings_styles.geometry.section_radius);
    try std.testing.expectEqual(theme.radius.inset_card, @import("../config/settings_parts/appearance_styles.zig").g.card_radius);
    try std.testing.expectEqual(@as(f32, 0), @import("../config/settings_mcp_styles.zig").service(tokens).border.?.radius);
    try std.testing.expectEqual(theme.radius.inset_card, @import("../config/settings_parts/settings_updates_styles.zig").card(tokens).border.?.radius);
}
