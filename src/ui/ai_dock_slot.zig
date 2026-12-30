//! V0.8 附着式 AI 助手右侧固定槽位。The slot only owns layout: the assistant
//! card keeps its own AgentRuntime, ConversationId and worker while docked.
const std = @import("std");
const ui = @import("ui");
const styles = @import("ai_assistant_styles.zig");
const layout = @import("../config/workspace_layout.zig");
const motion = @import("layout_motion.zig");

pub const min_width: f32 = 360;
pub const default_width: f32 = layout.default_ai_dock_width;
const comfortable_width: f32 = 480;
pub const min_height: f32 = 220;
pub const default_height: f32 = layout.default_ai_dock_height;
pub const gap: f32 = 12;

pub const Edge = layout.DockEdge;

pub fn dockGap() f32 {
    return @import("shell_styles.zig").layoutMetrics().gap;
}
/// Even at the window minimum, reserve room for the terminal and the dock's
/// real controls rather than letting an oversized left rail clip them.
pub const min_row_width: f32 = 592;
const max_preference_width: f32 = 2400;
const max_preference_height: f32 = 1600;

pub const Hooks = struct {
    context: *anyopaque,
    persist: *const fn (*anyopaque, f32) void,
};

const WidthRange = struct { min: f32, max: f32 };

fn widthRange(row_width: f32, window_width: f32) WidthRange {
    // Ask the current row (after the host rail has taken its space), not the
    // window, how much room can be shared by the terminal and the assistant.
    const terminal_room = @min(260, row_width * 0.4);
    const current_gap = dockGap();
    const max = @max(0, @min(@max(min_width, window_width * 0.60), row_width - current_gap - terminal_room));
    return .{ .min = @min(comfortable_width, max), .max = max };
}

fn heightRange(row_height: f32, window_height: f32) WidthRange {
    const terminal_room = @min(180, row_height * 0.4);
    const current_gap = dockGap();
    const max = @max(0, @min(@max(min_height, window_height * 0.60), row_height - current_gap - terminal_room));
    return .{ .min = @min(min_height, max), .max = max };
}

pub const View = struct {
    cx: *ui.Cx,
    hooks: Hooks,
    parent: *ui.Node,
    root: *ui.Node,
    card_slot: *ui.Node,
    grip: *ui.Node,
    edge: Edge = .right,
    preferred_width: f32 = default_width,
    effective_width: f32 = default_width,
    preferred_height: f32 = default_height,
    effective_height: f32 = default_height,
    drag_start: f32 = default_width,
    drag_restore: f32 = default_width,
    dragging: bool = false,
    open_target: bool = false,
    motion: motion.Reveal = .{ .enter_ms = 220, .exit_ms = 170 },

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, parent: *ui.Node, hooks: Hooks, initial: f32) !*View {
        const root = try ui.box(cx, .{ .height = .fill(), .flex_shrink = 0, .direction = .row, .align_items = .stretch, .gap = 0, .min_width = 0, .min_height = 0 }, .{});
        root.meta.ownership.meta.test_id = "workspace.ai_dock";
        root.setDisplay(.none);
        const grip = try ui.box(cx, .{ .width = .{ .px = dockGap() }, .height = .fill(), .flex_shrink = 0, .cursor = .ew_resize, .hit_behavior = .@"opaque" }, .{});
        grip.meta.ownership.meta.test_id = "workspace.ai_dock.grip";
        try root.appendChild(cx.allocator, grip);
        const card_slot = try ui.box(cx, .{ .height = .fill(), .min_width = 0, .min_height = 0, .direction = .column, .flex_shrink = 0 }, .{});
        card_slot.meta.ownership.meta.test_id = "workspace.ai_dock.slot";
        try root.appendChild(cx.allocator, card_slot);
        const self = try scope.createState(View, .{ .cx = cx, .hooks = hooks, .parent = parent, .root = root, .card_slot = card_slot, .grip = grip });
        _ = try ui.interaction.drag.Binding.attach(scope, cx, grip, .{ .axis = .both, .activation_distance = 1 }, View.drag, self);
        try parent.appendChild(cx.allocator, root);
        self.setWidth(initial);
        try cx.addAfterLayoutHook(self, View.afterLayout);
        errdefer cx.removeAfterLayoutHook(self);
        try scope.onCleanup(View, self, View.cleanup);
        return self;
    }

    pub fn isHorizontal(self: *const View) bool {
        return self.edge == .left or self.edge == .right;
    }

    pub fn setEdge(self: *View, edge: Edge) void {
        self.edge = edge;
        self.applyEdgeLayout();
        _ = self.syncAnimation();
        self.cx.requestRedraw();
    }

    fn applyEdgeLayout(self: *View) void {
        const horiz = self.isHorizontal();
        const want_dir: @TypeOf(self.root.style.direction) = if (horiz) .row else .column;
        if (self.parent.style.direction != want_dir) self.parent.setStyleInline(self.cx.allocator, .{ .direction = want_dir });
        if (self.root.style.direction != want_dir) self.root.setStyleInline(self.cx.allocator, .{ .direction = want_dir });
        const want_first = self.edge == .left or self.edge == .top;
        if (self.parent.children.items.len >= 2) {
            if (want_first and self.parent.children.items[0] != self.root) {
                const sibling = self.parent.children.items[0];
                self.parent.removeChild(self.root);
                self.parent.insertChildBefore(self.cx.allocator, self.root, sibling) catch {};
            } else if (!want_first and self.parent.children.items[self.parent.children.items.len - 1] != self.root) {
                self.parent.removeChild(self.root);
                self.parent.appendChild(self.cx.allocator, self.root) catch {};
            }
        }
        const grip_first = self.edge == .right or self.edge == .bottom;
        if (grip_first and self.root.children.items[0] != self.grip) {
            self.root.removeChild(self.grip);
            self.root.insertChildBefore(self.cx.allocator, self.grip, self.card_slot) catch {};
        } else if (!grip_first and self.root.children.items[0] != self.card_slot) {
            self.root.removeChild(self.card_slot);
            self.root.insertChildBefore(self.cx.allocator, self.card_slot, self.grip) catch {};
        }
        self.grip.setStyleInline(self.cx.allocator, .{ .cursor = if (horiz) .ew_resize else .ns_resize });
    }

    pub fn setOpen(self: *View, open: bool) void {
        if (self.open_target == open and (open == (self.root.style.display != .none))) return;
        self.open_target = open;
        if (open) {
            self.applyEdgeLayout();
            self.root.setDisplay(.flex);
            _ = self.applyWidth();
        }
        _ = self.syncAnimation();
        self.cx.requestRedraw();
    }

    pub fn snapOpen(self: *View, open: bool) void {
        self.open_target = open;
        self.motion.snap(self.cx, open);
        if (open) self.applyEdgeLayout();
        self.root.setDisplay(if (open) .flex else .none);
        self.root.style.overflow_hidden = false;
        self.root.style.overflow = .visible;
        motion.applyCompositeMotion(self.card_slot, self.cx.allocator, 1, 0, 0, 1, false);
        _ = self.syncAnimation();
        self.cx.requestRedraw();
    }

    pub fn setWidth(self: *View, value: f32) void {
        self.preferred_width = if (std.math.isFinite(value)) std.math.clamp(value, min_width, max_preference_width) else default_width;
        _ = self.applyWidth();
    }

    pub fn setHeight(self: *View, value: f32) void {
        self.preferred_height = if (std.math.isFinite(value)) std.math.clamp(value, min_height, max_preference_height) else default_height;
        _ = self.syncAnimation();
    }

    fn limits(self: *const View) WidthRange {
        const parent_width = self.parent.globalRect().w;
        const window_width = self.cx.viewport.width;
        return widthRange(if (parent_width > 0) parent_width else window_width, window_width);
    }

    fn verticalLimits(self: *const View) WidthRange {
        const parent_height = self.parent.globalRect().h;
        const window_height = self.cx.viewport.height;
        return heightRange(if (parent_height > 0) parent_height else window_height, window_height);
    }

    /// Bounds of the dock after dropping `edge`. The drop preview and the
    /// final slot must show the same box; a half-area preview (as used for
    /// equal-ratio session splits) lies about a dump whose width/height comes
    /// from the saved dock extent.
    pub fn dropBounds(self: *const View, edge: Edge, area: ui.ComputedRect) ui.ComputedRect {
        const extent = if (edge == .left or edge == .right) blk: {
            const range = widthRange(area.w, self.cx.viewport.width);
            break :blk std.math.clamp(self.preferred_width, range.min, range.max);
        } else blk: {
            const range = heightRange(area.h, self.cx.viewport.height);
            break :blk std.math.clamp(self.preferred_height, range.min, range.max);
        };
        return switch (edge) {
            .left => .{ .x = area.x, .y = area.y, .w = extent, .h = area.h },
            .right => .{ .x = area.x + area.w - extent, .y = area.y, .w = extent, .h = area.h },
            .top => .{ .x = area.x, .y = area.y, .w = area.w, .h = extent },
            .bottom => .{ .x = area.x, .y = area.y + area.h - extent, .w = area.w, .h = extent },
        };
    }

    pub fn syncDensity(self: *View) void {
        _ = self.applyWidth();
    }

    fn applyWidth(self: *View) bool {
        return self.syncAnimation();
    }

    fn syncAnimation(self: *View) bool {
        const current_gap = dockGap();
        const horiz = self.isHorizontal();
        const range = if (horiz) self.limits() else self.verticalLimits();
        if (horiz) {
            self.effective_width = std.math.clamp(self.preferred_width, range.min, range.max);
        } else {
            self.effective_height = std.math.clamp(self.preferred_height, range.min, range.max);
        }
        const frame = self.motion.step(self.cx, self.open_target);
        if (!self.open_target and !frame.moving) {
            var changed = false;
            if (self.root.style.display != .none) {
                self.root.setDisplay(.none);
                changed = true;
            }
            if (self.parent.style.direction != .row) {
                self.parent.setStyleInline(self.cx.allocator, .{ .direction = .row });
                changed = true;
            }
            self.root.style.overflow_hidden = false;
            self.root.style.overflow = .visible;
            self.grip.setHitTestVisible(false);
            motion.applyCompositeMotion(self.card_slot, self.cx.allocator, 1, 0, 0, 1, false);
            return changed;
        }
        var changed = false;
        if (self.root.style.display != .flex) {
            self.applyEdgeLayout();
            self.root.setDisplay(.flex);
            changed = true;
        }
        self.grip.setHitTestVisible(!frame.moving and (range.max - range.min > 0.5));
        if (horiz) {
            const grip_width: ui.Sizing = .{ .px = current_gap };
            const width: ui.Sizing = .{ .px = self.effective_width };
            const target_root = self.effective_width + current_gap;
            const root_width: ui.Sizing = .{ .px = if (frame.moving) target_root * frame.eased else target_root };
            if (!std.meta.eql(self.grip.style.width, grip_width) or !std.meta.eql(self.grip.style.height, .fill())) {
                self.grip.setStyleInline(self.cx.allocator, .{ .width = grip_width, .height = .fill() });
                changed = true;
            }
            if (!std.meta.eql(self.root.style.width, root_width) or !std.meta.eql(self.root.style.height, .fill())) {
                self.root.setStyleInline(self.cx.allocator, .{ .width = root_width, .height = .fill() });
                changed = true;
            }
            if (!std.meta.eql(self.card_slot.style.width, width) or !std.meta.eql(self.card_slot.style.height, .fill())) {
                self.card_slot.setStyleInline(self.cx.allocator, .{ .width = width, .height = .fill() });
                changed = true;
            }
        } else {
            const grip_height: ui.Sizing = .{ .px = current_gap };
            const height: ui.Sizing = .{ .px = self.effective_height };
            const target_root = self.effective_height + current_gap;
            const root_height: ui.Sizing = .{ .px = if (frame.moving) target_root * frame.eased else target_root };
            if (!std.meta.eql(self.grip.style.height, grip_height) or !std.meta.eql(self.grip.style.width, .fill())) {
                self.grip.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = grip_height });
                changed = true;
            }
            if (!std.meta.eql(self.root.style.height, root_height) or !std.meta.eql(self.root.style.width, .fill())) {
                self.root.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = root_height });
                changed = true;
            }
            if (!std.meta.eql(self.card_slot.style.height, height) or !std.meta.eql(self.card_slot.style.width, .fill())) {
                self.card_slot.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = height });
                changed = true;
            }
        }
        if (self.root.style.overflow_hidden != frame.moving) {
            self.root.style.overflow_hidden = frame.moving;
            self.root.style.overflow = if (frame.moving) .hidden else .visible;
            changed = true;
        }
        const slide_mag: f32 = if (motion.reduced(self.cx)) 0 else (1 - frame.eased) * 24.0;
        const slide_x: f32 = switch (self.edge) {
            .right => slide_mag,
            .left => -slide_mag,
            .top, .bottom => 0,
        };
        const slide_y: f32 = switch (self.edge) {
            .bottom => slide_mag,
            .top => -slide_mag,
            .left, .right => 0,
        };
        const opacity: f32 = std.math.clamp(frame.eased * 1.25, 0.0, 1.0);
        motion.applyCompositeMotion(self.card_slot, self.cx.allocator, opacity, slide_x, slide_y, 1, frame.moving);
        return changed;
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.open_target and self.root.style.display == .none and !self.motion.target) return .done;
        return if (self.syncAnimation()) .needs_layout else .done;
    }

    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
    }

    pub fn attach(self: *View, card: *ui.Node) !void {
        try self.card_slot.appendChild(self.cx.allocator, card);
        _ = self.applyWidth();
        var shell = styles.panel(self.cx.tokens);
        shell.position = .relative;
        shell.inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } };
        shell.width = .fill();
        shell.height = .fill();
        shell.min_width = 0;
        shell.min_height = 0;
        shell.max_height = null;
        shell.flex_shrink = 0;
        shell.padding = styles.dockPadding();
        card.setStyleInline(self.cx.allocator, shell);
        styles.dockMaterial(self.cx, card);
        card.setDisplay(.flex);
        card.setHitTestVisible(true);
        card.setOpacityRaw(1);
    }

    fn drag(event: ui.interaction.drag.Event, raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        switch (event.phase) {
            .start => {
                self.dragging = true;
                self.drag_start = if (self.isHorizontal()) self.effective_width else self.effective_height;
                self.drag_restore = if (self.isHorizontal()) self.preferred_width else self.preferred_height;
            },
            .move => {
                const horiz = self.isHorizontal();
                const range = if (horiz) self.limits() else self.verticalLimits();
                if (range.max - range.min <= 0.5) return;
                switch (self.edge) {
                    .right => self.setWidth(std.math.clamp(self.drag_start - event.delta.x, range.min, range.max)),
                    .left => self.setWidth(std.math.clamp(self.drag_start + event.delta.x, range.min, range.max)),
                    .bottom => self.setHeight(std.math.clamp(self.drag_start - event.delta.y, range.min, range.max)),
                    .top => self.setHeight(std.math.clamp(self.drag_start + event.delta.y, range.min, range.max)),
                }
                self.cx.requestRedraw();
            },
            .end => {
                self.dragging = false;
                const current = if (self.isHorizontal()) self.preferred_width else self.preferred_height;
                if (@abs(current - self.drag_restore) > 0.5)
                    self.hooks.persist(self.hooks.context, current);
            },
            .cancel => {
                self.dragging = false;
                if (self.isHorizontal()) self.setWidth(self.drag_restore) else self.setHeight(self.drag_restore);
            },
        }
    }
};

test "dock budget respects the actual row and retains terminal room" {
    const small = widthRange(592, 860);
    try std.testing.expectApproxEqAbs(@as(f32, 347.2), small.max, 0.01);
    try std.testing.expectEqual(small.min, small.max);
    const wide = widthRange(1154, 1440);
    try std.testing.expectEqual(comfortable_width, wide.min);
    try std.testing.expectEqual(@as(f32, 600), default_width);
    try std.testing.expect(wide.min <= default_width and wide.max >= default_width);
    try std.testing.expect(wide.max + dockGap() < 1154);
}

test "dock gap tracks global shell density metrics" {
    const app_theme = @import("app_theme.zig");
    const shell = @import("shell_styles.zig");
    const saved_style = app_theme.surfaceStyle();
    const saved_density = app_theme.density();
    const saved_active = app_theme.windowActive();
    defer app_theme.setSurfacePreferences(saved_style, saved_density, saved_active);

    app_theme.setSurfacePreferences(.blend_theme, .comfortable, true);
    try std.testing.expectEqual(shell.layoutMetrics().gap, dockGap());
    try std.testing.expectEqual(@as(f32, 8), dockGap());

    app_theme.setSurfacePreferences(.blend_theme, .compact, true);
    try std.testing.expectEqual(shell.layoutMetrics().gap, dockGap());
    try std.testing.expectEqual(@as(f32, 6), dockGap());
    const compact_range = widthRange(592, 860);
    try std.testing.expectApproxEqAbs(@as(f32, 349.2), compact_range.max, 0.01);
}

test "dock slot supports left, right, top and bottom split ordering without creating session groups" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 800);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    const row = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row }, .{});
    const pane = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0 }, .{});
    try row.appendChild(a, pane);
    cx.root = row;

    const Sink = struct {
        fn persist(_: *anyopaque, _: f32) void {}
    };
    var dummy: u8 = 0;
    const dock = try View.mount(cx, scope, row, .{ .context = &dummy, .persist = Sink.persist }, 420);
    dock.snapOpen(true);

    try std.testing.expect(dock.isHorizontal());
    try std.testing.expectEqual(pane, row.children.items[0]);
    try std.testing.expectEqual(dock.root, row.children.items[1]);
    try std.testing.expectEqual(dock.grip, dock.root.children.items[0]);
    try std.testing.expectEqual(ui.CursorShape.ew_resize, dock.grip.style.cursor);

    dock.setEdge(.left);
    try std.testing.expect(dock.isHorizontal());
    try std.testing.expectEqual(dock.root, row.children.items[0]);
    try std.testing.expectEqual(pane, row.children.items[1]);
    try std.testing.expectEqual(dock.card_slot, dock.root.children.items[0]);
    try std.testing.expectEqual(ui.CursorShape.ew_resize, dock.grip.style.cursor);

    dock.setEdge(.top);
    try std.testing.expect(!dock.isHorizontal());
    try std.testing.expectEqual(@TypeOf(row.style.direction).column, row.style.direction);
    try std.testing.expectEqual(dock.root, row.children.items[0]);
    try std.testing.expectEqual(dock.card_slot, dock.root.children.items[0]);
    try std.testing.expectEqual(ui.CursorShape.ns_resize, dock.grip.style.cursor);

    dock.setEdge(.bottom);
    try std.testing.expect(!dock.isHorizontal());
    try std.testing.expectEqual(@TypeOf(row.style.direction).column, row.style.direction);
    try std.testing.expectEqual(pane, row.children.items[0]);
    try std.testing.expectEqual(dock.root, row.children.items[1]);
    try std.testing.expectEqual(dock.grip, dock.root.children.items[0]);
    try std.testing.expectEqual(ui.CursorShape.ns_resize, dock.grip.style.cursor);
}

test "dock drop preview box uses the resolved dock extent on every edge" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 800);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const row = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row }, .{});
    const pane = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0 }, .{});
    try row.appendChild(a, pane);
    cx.root = row;
    const Sink = struct {
        fn persist(_: *anyopaque, _: f32) void {}
    };
    var dummy: u8 = 0;
    const dock = try View.mount(cx, scope, row, .{ .context = &dummy, .persist = Sink.persist }, 420);
    dock.snapOpen(true);
    const area: ui.ComputedRect = .{ .x = 10, .y = 20, .w = 1000, .h = 800 };
    const right = dock.dropBounds(.right, area);
    try std.testing.expectEqual(area.x + area.w, right.x + right.w);
    try std.testing.expectEqual(area.y, right.y);
    try std.testing.expectEqual(area.h, right.h);
    try std.testing.expectEqual(@as(f32, 480), right.w); // saved 420 is below the comfortable minimum
    const left = dock.dropBounds(.left, area);
    try std.testing.expectEqual(area.x, left.x);
    try std.testing.expectEqual(right.w, left.w);
    const top = dock.dropBounds(.top, area);
    try std.testing.expectEqual(area.y, top.y);
    try std.testing.expectEqual(area.w, top.w);
    try std.testing.expectEqual(@as(f32, 300), top.h);
    const bottom = dock.dropBounds(.bottom, area);
    try std.testing.expectEqual(area.y + area.h, bottom.y + bottom.h);
    try std.testing.expectEqual(top.h, bottom.h);
    // The preview is the final dock box, not half of the full content area.
    try std.testing.expect(right.w < area.w / 2 or right.w != area.w / 2);
    try std.testing.expect(top.h != area.h / 2);
}
