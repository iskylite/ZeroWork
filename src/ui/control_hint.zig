//! Contextual help for existing controls, shared by the affected panels.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");

const keys = @import("../config/keybindings.zig");

pub const Shortcut = struct {
    map: *const keys.Map,
    action: keys.Action,
    label: []const u8,

    // Read the current binding each time the tooltip opens, including after
    // preferences change without remounting the control.
    pub fn bind(self: Shortcut, scope: *ui.Scope, tip: ui.widgets.TooltipResult, text: *ui.Signal([]const u8)) !void {
        const owner = tip.wrapper.meta.ownership.scope.scope orelse scope;
        try owner.createEffect(.{ .shortcut = self, .open = tip.open.?, .text = text }, struct {
            fn update(ctx: anytype) void {
                if (!ctx.open.get()) return;
                var buffer: [160]u8 = undefined;
                const s = ctx.shortcut;
                ctx.text.set(keys.hint(s.label, s.map.get(s.action), &buffer));
            }
        }.update);
    }
};

pub const Options = struct {
    /// Optional test id for the hint content; omit when the control already
    /// carries the identity and the hint only repeats its name.
    id: ?[]const u8 = null,
    /// Slot style shared by the hover target and its wrapper. Null copies the
    /// control's own style so a hint never changes the control's footprint.
    layout: ?ui.BoxStyle = null,
    width: ?f32 = null,
    toolbar: bool = false,
    wrap: ui.TextWrap = .word,
    visible: ?*ui.Signal(bool) = null,
    enabled: ?*ui.Signal(bool) = null,
    /// Preserve keyboard help when the hover target wraps an actual input.
    focus_target: ?*ui.Node = null,
};

const Visibility = struct {
    cx: *ui.Cx,
    control_id: u32,
    open: *ui.Signal(bool),
    enabled: ?*ui.Signal(bool),

    fn check(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Visibility = @ptrCast(@alignCast(raw));
        if (!self.open.peek()) return .done;
        if (self.enabled == null or self.enabled.?.peek()) {
            // Retained portal detach/reopen changes input generations. Node IDs
            // are never reused, so the current registry entry proves this same
            // live control without keeping a stale input handle or raw pointer.
            if (self.cx.node_registry.entries.get(self.control_id)) |entry| {
                const node = entry.ptr;
                if (node.isDisplayedInTree() and node.globalRect().w > 0 and node.globalRect().h > 0) return .done;
            }
        }
        self.open.set(false);
        self.cx.requestRedraw();
        return .needs_layout;
    }

    fn release(self: *Visibility) void {
        self.cx.removeAfterLayoutHook(self);
    }
};

const Hover = struct {
    enabled: *ui.Signal(bool),
    open: *ui.Signal(bool),

    fn show(self: *Hover) void {
        if (self.enabled.peek()) self.open.set(true);
    }
};

/// Only explicit keyboard traversal (`Tab` / `Shift+Tab`) should open a
/// tooltip from focus. Programmatic focus (modal auto-focus, focus restore
/// after dismissing an overlay) and pointer clicks leave tooltips to hover.
pub fn keyboardFocusOpens(cx: *const ui.Cx) bool {
    return cx.focus_manager.focus_visible and cx.focus_manager.last_focus_reason == .tab;
}

pub fn mount(cx: *ui.Cx, scope: *ui.Scope, control: *ui.Node, text: anytype, options: Options) !ui.widgets.TooltipResult {
    const tip = try ui.widgets.Tooltip(.{ .text = text, .open_delay_ms = 450, .position = if (options.toolbar) ui.widgets.popover.PopoverPosition.bottom else .bottom_end, .width = options.width, .wrap = options.wrap, .font_size = 11, .background = theme.current().overlay.withAlpha(255), .text_color = theme.current().fg_1 }).mount(scope, cx);
    if (options.toolbar) {
        tip.content.setStyleInline(cx.allocator, .{ .padding = ui.Padding.symmetric(5, 16), .min_height = 26, .align_items = .center, .justify = .center, .border = .{ .radius = 6 }, .shadow = .{ .offset_y = 5, .blur = 14, .color = theme.current().shadow } });
    }
    const layout = options.layout orelse slotStyle(control);
    tip.wrapper.setStyleInline(cx.allocator, layout);
    // An absolutely placed control keeps its offset on the wrapper; the trigger
    // and the control then lay out inside that box instead of stacking another
    // copy of the same inset.
    if ((layout.position orelse .relative) != .relative) {
        if (options.layout == null) control.setStyleInline(cx.allocator, .{ .position = .relative, .inset = .{} });
        tip.trigger.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .position = .relative });
    } else {
        var trigger_layout = layout;
        trigger_layout.display = .flex;
        tip.trigger.setStyleInline(cx.allocator, trigger_layout);
    }
    if (options.id) |id| tip.content.meta.ownership.meta.test_id = id;
    tip.content.meta.per_frame.hooks.on_theme = struct {
        fn paint(node: *ui.Node, _: *const ui.ThemeTokens, _: @import("std").mem.Allocator) void {
            node.setBackground(theme.current().overlay.withAlpha(255));
        }
    }.paint;
    theme.bindInk(tip.content.children.items[0], "fg_1");
    // Closed tooltip content is detached even when its trigger remains live.
    // Own this effect with the tooltip, and refresh its paint independently of
    // window-tree theme replay without changing hover/focus visibility.
    const tip_scope = tip.wrapper.meta.ownership.scope.scope orelse scope;
    if (options.toolbar) {
        tip.wrapper.setStyleInline(cx.allocator, .{ .corner_radius = 14 });
        try tip_scope.createEffect(.{ .hover = try ui.hooks.useHover(tip_scope, control), .publication = try cx.themeSignal(tip_scope), .button = control, .wrapper = tip.wrapper }, struct {
            fn paint(ctx: anytype) void {
                _ = ctx.publication.get();
                const hovered = ctx.hover.get();
                const pressed = if (ctx.button.behavior.interaction.a11y) |attrs| attrs.pressed else false;
                ctx.wrapper.setBackground(if (hovered) theme.popupSelection() else ui.Color.TRANSPARENT);
                const ink = if (hovered or pressed) theme.current().accent else theme.current().fg_2;
                for (ctx.button.children.items) |child| {
                    if (child.setTint(ink)) break;
                }
            }
        }.paint);
    }
    try tip_scope.createEffect(.{ .publication = try cx.themeSignal(tip_scope), .content = tip.content, .label = tip.content.children.items[0] }, struct {
        fn paint(ctx: anytype) void {
            _ = ctx.publication.get();
            ctx.content.setBackground(theme.current().overlay.withAlpha(255));
            ctx.label.setTextColor(theme.current().fg_1);
        }
    }.paint);
    try tip.trigger.appendChild(cx.allocator, control);
    // Menu rows can be destroyed while the containing popover stays mounted.
    // No observer of tip.open may outlive the wrapper that owns it.
    if (options.enabled) |enabled| {
        const hover = try tip_scope.createState(Hover, .{ .enabled = enabled, .open = tip.open.? });
        tip.wrapper.behavior.events.on_hover = cx.on(Hover, hover, Hover.show);
    }
    const focus = try ui.hooks.useFocusState(tip_scope, cx, options.focus_target orelse control);
    try tip_scope.createEffect(.{ .cx = cx, .focused = focus.visible, .open = tip.open.?, .visible = options.visible, .enabled = options.enabled }, struct {
        fn update(value: anytype) void {
            const focused = value.focused.get() and keyboardFocusOpens(value.cx);
            const visible = if (value.visible) |signal| signal.get() else true;
            const enabled = if (value.enabled) |signal| signal.get() else true;
            value.open.set(visible and enabled and focused);
        }
    }.update);
    const visibility = try tip_scope.createState(Visibility, .{ .cx = cx, .control_id = control.id, .open = tip.open.?, .enabled = options.enabled });
    try cx.addAfterLayoutHook(visibility, Visibility.check);
    errdefer cx.removeAfterLayoutHook(visibility);
    try tip_scope.onCleanup(Visibility, visibility, Visibility.release);
    return tip;
}

/// Attach a hint to a control that is already mounted under its final parent.
/// The wrapper takes the control's slot, so callers keep append order, index
/// bookkeeping and neighbouring geometry untouched. Returns the wrapper that
/// now occupies that slot.
pub fn attach(cx: *ui.Cx, scope: *ui.Scope, control: *ui.Node, text: anytype, options: Options) !*ui.Node {
    // A hint portals into the window root; a detached subtree has nowhere to
    // show it, so the control stays exactly as it was.
    if (cx.root == null) return control;
    // A hint may only wrap a control that already sits in its final parent;
    // otherwise the caller's later append would silently drop the wrapper.
    const parent = control.parent orelse return error.UnmountedControl;
    const siblings = parent.children.items;
    const index = std.mem.indexOfScalar(*ui.Node, siblings, control) orelse return error.UnmountedControl;
    const next: ?*ui.Node = if (index + 1 < siblings.len) siblings[index + 1] else null;
    const tip = if (@TypeOf(text) == Shortcut) blk: {
        const label = try scope.createText(text.label, .{});
        const result = try mount(cx, scope, control, label, options);
        try text.bind(scope, result, label);
        break :blk result;
    } else try mount(cx, scope, control, text, options);
    try parent.insertChildBefore(cx.allocator, tip.wrapper, next);
    return tip.wrapper;
}

/// Box declaration for the hint wrapper. It mirrors the control's layout only
/// (never its paint), so the wrapper keeps the exact slot the control occupied.
pub fn slotStyle(control: *ui.Node) ui.BoxStyle {
    const style = control.style;
    return .{
        .width = style.width,
        .height = style.height,
        .flex = style.flex,
        .flex_shrink = style.flex_shrink,
        .margin = style.margin,
        .display = style.display,
        .position = style.position,
        .inset = style.inset(),
    };
}

/// Same as `attach`, using the control's own owning scope for factories that
/// never keep the scope they mounted into.
pub fn attachOwned(cx: *ui.Cx, control: *ui.Node, text: anytype, options: Options) !*ui.Node {
    const scope = control.meta.ownership.scope.scope orelse return error.UnmountedControl;
    return attach(cx, scope, control, text, options);
}

/// Return the direct child of `parent` holding `node` (either `node` itself
/// or an intermediate wrapper such as a tooltip shell), or null if unrelated.
pub fn slotIn(parent: *ui.Node, node: *ui.Node) ?*ui.Node {
    var cursor: ?*ui.Node = node;
    while (cursor) |current| {
        const current_parent = current.parent orelse return null;
        if (current_parent == parent) return current;
        cursor = current_parent;
    }
    return null;
}

test "slotIn resolves tooltip wrapper slot for parent.insertChildBefore" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    cx.root = try ui.box(cx, .{ .direction = .column }, .{});
    const parent = try ui.box(cx, .{ .direction = .row }, .{});
    try cx.root.?.appendChild(a, parent);
    const button = try ui.box(cx, .{ .width = .{ .px = 28 }, .height = .{ .px = 28 } }, .{});
    try parent.appendChild(a, button);

    const wrapper = try attach(cx, scope, button, "偏好设置", .{});
    try std.testing.expect(wrapper != button);
    try std.testing.expectEqual(@as(?*ui.Node, wrapper), slotIn(parent, button));

    const sibling = try ui.box(cx, .{ .width = .{ .px = 28 }, .height = .{ .px = 28 } }, .{});
    try std.testing.expectError(error.InvalidAnchor, parent.insertChildBefore(a, sibling, button));
    try parent.insertChildBefore(a, sibling, slotIn(parent, button));
    try std.testing.expectEqual(sibling, parent.children.items[0]);
    try std.testing.expectEqual(wrapper, parent.children.items[1]);
}

test "control hint releases layout observer when a menu row is replaced" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{}, .{});
    cx.root = root;
    const before = cx.after_layout_hooks.items.len;
    for (0..3) |_| {
        const button = try ui.box(cx, .{}, .{});
        const tip = try mount(cx, scope, button, "关闭终端操作", .{});
        try root.appendChild(a, tip.wrapper);
        try std.testing.expect(cx.after_layout_hooks.items.len > before);
        cx.detachChild(root, tip.wrapper);
        cx.destroyDetached(tip.wrapper);
        try std.testing.expectEqual(before, cx.after_layout_hooks.items.len);
    }
}

test "control hint opens on Tab focus only and suppresses programmatic or click focus" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .{ .px = 400 }, .height = .{ .px = 300 } }, .{});
    cx.root = root;
    const button = try ui.box(cx, .{ .width = .{ .px = 28 }, .height = .{ .px = 28 } }, .{});
    button.setFocusable(true);
    const tip = try mount(cx, scope, button, "关闭窗口", .{});
    try root.appendChild(a, tip.wrapper);

    // Even while keyboard modality is active (e.g. after Cmd+T / Esc), programmatic
    // modal auto-focus or focus restoration must not auto-open the tooltip.
    cx.focus_manager.noteInputModality(.keyboard);
    cx.focus_manager.setFocusWithReason(button, .programmatic);
    try std.testing.expect(!tip.open.?.peek());

    cx.focus_manager.setFocusWithReason(button, .click);
    try std.testing.expect(!tip.open.?.peek());

    cx.focus_manager.setFocusWithReason(button, .tab);
    try std.testing.expect(tip.open.?.peek());

    cx.focus_manager.clearFocus();
    try std.testing.expect(!tip.open.?.peek());
}

test "control hint wrapper controls visibility cleanly when hidden before attach" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .{ .px = 400 }, .height = .{ .px = 300 } }, .{});
    cx.root = root;
    const parent = try ui.box(cx, .{ .direction = .row }, .{});
    try root.appendChild(a, parent);
    const button = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } }, .{});
    button.setDisplay(.none);
    try parent.appendChild(a, button);

    const slot = try attach(cx, scope, button, "恢复浮动窗口", .{});
    try std.testing.expect(slot != button);
    try std.testing.expect(!button.isDisplayedInTree());

    slot.setDisplay(.flex);
    button.setDisplay(.flex);
    try std.testing.expect(button.isDisplayedInTree());

    slot.setDisplay(.none);
    try std.testing.expect(!button.isDisplayedInTree());
}
