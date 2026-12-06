//! Shared segmented control: a quiet groove holding one floating glass thumb.
//!
//! Selection lives inside each segment's reactive `BoxStyle` rather than an
//! imperative `setBackground`: the Button recipe resolves hover/pressed layers
//! above `base`, so an imperatively written face is erased as soon as the
//! pointer leaves the segment.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");

pub const Segment = struct {
    node: *ui.Node,
    style: *ui.Signal(ui.BoxStyle),
    hover: *ui.Signal(?ui.BoxStyle),
    pressed: *ui.Signal(?ui.BoxStyle),
};

/// Geometry supplied by the call site; the group owns the selection paint.
pub const Spec = struct {
    /// Outer groove height. Segments are inset by `inset` on every side.
    height: f32 = 28,
    inset: f32 = 2,
    gap: f32 = 2,
    radius: f32 = 8,
    font_size: f32 = 12,
    padding_x: f32 = 10,
    /// Page tabs announce as `tab` inside a `tablist`; filter toggles stay plain
    /// buttons that expose their selected state.
    role: ui.A11yRole = .button,
};

pub const Group = struct {
    allocator: std.mem.Allocator,
    groove: *ui.Node,
    segments: []Segment,
    spec: Spec,
    selected: usize = 0,

    /// Repaint every segment for `selected_index` and move the a11y selected
    /// state with the visual thumb.
    pub fn paint(self: *Group, selected_index: usize) void {
        self.selected = selected_index;
        for (self.segments, 0..) |segment, index| {
            const active = index == selected_index;
            segment.style.set(face(self.spec, active));
            segment.hover.set(interactionFace(active, false));
            segment.pressed.set(interactionFace(active, true));
            if (segment.node.behavior.interaction.a11y) |*a11y| a11y.selected = active;
        }
    }

    fn release(self: *Group) void {
        self.allocator.free(self.segments);
        self.allocator.destroy(self);
    }
};

/// Mount one groove plus its segments in declaration order. The first segment
/// starts selected; call `Group.paint` once the owner knows the real index.
pub fn mount(
    cx: *ui.Cx,
    scope: *ui.Scope,
    spec: Spec,
    labels: []const []const u8,
    test_ids: []const []const u8,
    handlers: []const ui.HandlerRef,
) !*Group {
    std.debug.assert(labels.len == handlers.len);
    std.debug.assert(test_ids.len == 0 or test_ids.len == labels.len);
    const groove = try ui.box(cx, grooveStyle(spec), .{});
    groove.behavior.interaction.a11y = .{ .role = if (spec.role == .tab) .tablist else .group };
    const group = try cx.allocator.create(Group);
    errdefer cx.allocator.destroy(group);
    const segments = try cx.allocator.alloc(Segment, labels.len);
    errdefer cx.allocator.free(segments);
    for (labels, 0..) |label, index| {
        const style = try scope.createSignal(ui.BoxStyle, face(spec, index == 0));
        const hover = try scope.createSignal(?ui.BoxStyle, interactionFace(index == 0, false));
        const pressed = try scope.createSignal(?ui.BoxStyle, interactionFace(index == 0, true));
        const button = try ui.widgets.Button(.{
            .label = label,
            .variant = .ghost,
            .base_style = style,
            .hover_style = hover,
            .pressed_style = pressed,
            .on_click = handlers[index],
        }).mount(scope, cx);
        if (button.behavior.interaction.a11y) |*a11y| {
            a11y.role = spec.role;
            a11y.label = label;
            a11y.selected = index == 0;
        }
        if (test_ids.len != 0) button.meta.ownership.meta.test_id = test_ids[index];
        try groove.appendChild(cx.allocator, button);
        segments[index] = .{ .node = button, .style = style, .hover = hover, .pressed = pressed };
    }
    group.* = .{ .allocator = cx.allocator, .groove = groove, .segments = segments, .spec = spec };
    try scope.onCleanup(Group, group, Group.release);
    try scope.createEffect(.{ .group = group, .publication = try cx.themeSignal(scope) }, struct {
        fn repaint(ctx: anytype) void {
            _ = ctx.publication.get();
            ctx.group.groove.setStyleInline(ctx.group.allocator, grooveStyle(ctx.group.spec));
            ctx.group.paint(ctx.group.selected);
        }
    }.repaint);
    return group;
}

fn grooveStyle(spec: Spec) ui.BoxStyle {
    return .{
        .width = .{ .fit = .{} },
        .height = .{ .px = spec.height },
        .direction = .row,
        .align_items = .center,
        .gap = spec.gap,
        .padding = ui.Padding.all(spec.inset),
        .background = theme.popupInset(),
        .border = .{ .width = 0, .radius = spec.radius },
        .flex_shrink = 0,
    };
}

/// The selected segment is a bright glass thumb; idle segments stay transparent
/// so the groove is the only resting surface.
fn face(spec: Spec, active: bool) ui.BoxStyle {
    const colors = theme.current();
    const radius = @max(spec.radius - spec.inset, 0);
    return .{
        .height = .{ .px = spec.height - spec.inset * 2 },
        // Vertical padding stays zero: the fixed groove height is the whole control
        // height, and the label centers inside it.
        .padding = .{ .left = spec.padding_x, .right = spec.padding_x, .top = 0, .bottom = 0 },
        .font_size = spec.font_size,
        .font_weight = if (active) 600 else 400,
        .text_color = if (active) colors.fg_1 else colors.fg_2,
        .corner_radius = radius,
        .background = if (active) theme.popupSelection() else ui.Color.TRANSPARENT,
        .glass = if (active) theme.tabSelectionGlass() else null,
        .border = .{ .width = if (active) theme.glassRimWidth() else 0, .color = theme.glassRim(), .radius = radius },
        .flex_shrink = 0,
    };
}

/// Hover/pressed layers of the Button recipe sit above `base`, so the thumb
/// keeps its own brighter fill instead of falling back to the plain hover wash.
fn interactionFace(active: bool, pressed: bool) ?ui.BoxStyle {
    const states = theme.states();
    const background = if (active)
        states.selected_hover
    else if (pressed)
        states.pressed
    else
        states.hover;
    // The recipe declares `glass` on these layers too, so the thumb has to carry
    // it explicitly or the glass would drop out while the pointer is inside.
    return ui.BoxStyle{ .background = background, .glass = if (active) theme.tabSelectionGlass() else null };
}

fn firstText(node: *ui.Node) ?*ui.Node {
    if (node.getText() != null) return node;
    for (node.children.items) |child| if (firstText(child)) |found| return found;
    return null;
}

test "segmented control keeps the selected face inside the style signal" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    try cx.setTestFrameStep(16);
    cx.setViewport(320, 120);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const Picker = struct {
        picked: usize = 99,
        fn choose(self: *@This()) void {
            _ = self;
        }
    };
    const picker = try scope.createState(Picker, .{});
    const group = try mount(cx, scope, .{}, &.{ "待处理", "最近提醒" }, &.{ "segmented.a", "segmented.b" }, &.{ cx.on(Picker, picker, Picker.choose), cx.on(Picker, picker, Picker.choose) });
    try cx.root.?.appendChild(a, group.groove);
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqual(theme.popupInset(), group.groove.getBackground());
    try std.testing.expectEqual(theme.popupSelection(), group.segments[0].node.getBackground());
    try std.testing.expectEqual(ui.Color.TRANSPARENT, group.segments[1].node.getBackground());
    // The selected segment's hover layer must stay a selection tint: the ghost recipe
    // hover wash would otherwise erase the thumb the moment the pointer enters.
    try std.testing.expectEqual(theme.states().selected_hover, group.segments[0].hover.get().?.background.?);
    try std.testing.expectEqual(theme.states().hover, group.segments[1].hover.get().?.background.?);
    group.paint(1);
    // The background transition needs real frames before the new face lands.
    for (0..24) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(ui.Color.TRANSPARENT, group.segments[0].node.getBackground());
    try std.testing.expectEqual(theme.popupSelection(), group.segments[1].node.getBackground());
    try std.testing.expectEqual(false, group.segments[0].node.behavior.interaction.a11y.?.selected);
    try std.testing.expectEqual(true, group.segments[1].node.behavior.interaction.a11y.?.selected);
    try std.testing.expectEqualStrings("最近提醒", group.segments[1].node.behavior.interaction.a11y.?.label.?);
    // Ink and weight travel with the face, so the active label is brighter and heavier.
    const active_label = firstText(group.segments[1].node).?;
    const idle_label = firstText(group.segments[0].node).?;
    try std.testing.expectEqual(theme.current().fg_1, active_label.getText().?.color);
    try std.testing.expectEqual(theme.current().fg_2, idle_label.getText().?.color);
    try std.testing.expectEqual(@as(u16, 600), active_label.getText().?.font_weight);
    try std.testing.expectEqual(@as(u16, 400), idle_label.getText().?.font_weight);
    // Theme publication repaints both the groove and the thumb.
    const previous = theme.currentName();
    defer theme.select(previous);
    theme.select(if (previous == .sauber) .light else .sauber);
    cx.setTheme(theme.widgetTheme(theme.currentName()));
    for (0..24) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(theme.popupInset(), group.groove.getBackground());
    try std.testing.expectEqual(theme.popupSelection(), group.segments[1].node.getBackground());
    try std.testing.expectEqual(ui.Color.TRANSPARENT, group.segments[0].node.getBackground());
}
