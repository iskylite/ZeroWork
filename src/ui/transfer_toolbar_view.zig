//! Global queue progress in the retained transfer button.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
pub const Phase = enum { idle, running, waiting, paused, failed, completed };

/// Holds the `.completed` checkmark above the mascot briefly, then expires so
/// the collapsed rail returns to idle instead of staying permanently visible.
pub const CompletedAutoDismiss = struct {
    pub const duration_ms: u64 = 4000;

    signature: u64 = 0,
    remaining_ms: u64 = 0,
    deadline_ms: ?u64 = null,
    active: bool = false,

    pub const Outcome = enum { inactive, hold, expired };
    pub const Step = struct {
        outcome: Outcome,
        wake_after_ms: ?u64 = null,
    };

    pub fn reset(self: *CompletedAutoDismiss) void {
        self.* = .{};
    }

    pub fn step(self: *CompletedAutoDismiss, show_completed: bool, signature: u64, paused: bool, now_ms: u64) Step {
        if (!show_completed) {
            self.reset();
            return .{ .outcome = .inactive };
        }
        if (!self.active or self.signature != signature) {
            self.active = true;
            self.signature = signature;
            self.remaining_ms = duration_ms;
            self.deadline_ms = if (paused) null else now_ms +| duration_ms;
            return .{ .outcome = .hold, .wake_after_ms = if (paused) null else duration_ms };
        }
        if (paused) {
            if (self.deadline_ms) |deadline| {
                self.remaining_ms = deadline -| now_ms;
                self.deadline_ms = null;
            }
            return .{ .outcome = .hold, .wake_after_ms = null };
        }
        if (self.deadline_ms == null) {
            if (self.remaining_ms == 0) {
                self.reset();
                return .{ .outcome = .expired };
            }
            self.deadline_ms = now_ms +| self.remaining_ms;
        }
        const deadline = self.deadline_ms.?;
        if (now_ms >= deadline) {
            self.reset();
            return .{ .outcome = .expired };
        }
        return .{ .outcome = .hold, .wake_after_ms = deadline - now_ms };
    }
};
const centered_inset: ui.Inset = .{
    .left = .{ .px = 0 },
    .top = .{ .px = 0 },
    .right = .{ .px = 0 },
    .bottom = .{ .px = 0 },
};
pub const View = struct {
    cx: *ui.Cx,
    root: *ui.Node,
    idle: *ui.Node,
    ring: *ui.Node,
    label: *ui.Node,
    phase: Phase = .idle,
    fraction: ?f32 = null,
    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, button: *ui.Node) !*View {
        const self = try scope.createState(View, .{ .cx = cx, .root = button, .idle = undefined, .ring = undefined, .label = undefined });
        self.idle = try theme.icon(cx, ui.icons.arrow_down_up, "fg_2", .{
            .width = .{ .px = 16 },
            .height = .{ .px = 16 },
        });
        // Center all layers against the button's live box instead of assuming 28×28.
        self.idle.setStyleInline(cx.allocator, .{
            .position = .absolute,
            .inset = centered_inset,
            .margin_spec = ui.Margin.auto(),
        });
        try button.appendChild(cx.allocator, self.idle);
        self.ring = try ui.box(cx, .{
            .position = .absolute,
            .inset = centered_inset,
            .margin_spec = ui.Margin.auto(),
            .width = .{ .px = 24 },
            .height = .{ .px = 24 },
            .hit_behavior = .pass_through,
        }, .{});
        self.ring.meta.ownership.meta.test_id = "toolbar.transfers.progress";
        self.ring.setCustomDraw(draw, self);
        try button.appendChild(cx.allocator, self.ring);
        self.label = try ui.text(cx, "", .{ .font_size = 8, .font_weight = 600, .color = theme.current().accent_ink, .line_height = 1.5, .text_align = .center, .selectable = false });
        self.label.setStyleInline(cx.allocator, .{
            .position = .absolute,
            .inset = centered_inset,
            .margin_spec = ui.Margin.auto(),
            .width = .fill(),
            .height = .{ .px = 12 },
            .hit_behavior = .pass_through,
        });
        self.label.meta.ownership.meta.test_id = "toolbar.transfers.percent";
        try button.appendChild(cx.allocator, self.label);
        self.update(.idle, null);
        return self;
    }
    pub fn update(self: *View, phase: Phase, fraction: ?f32) void {
        const changed = self.phase != phase or self.fraction != fraction;
        self.phase = phase;
        self.fraction = fraction;
        self.idle.setDisplay(if (phase == .idle) .flex else .none);
        self.ring.setDisplay(if (phase == .idle) .none else .flex);
        self.label.setDisplay(if (phase == .idle) .none else .flex);
        var text: [16]u8 = undefined;
        const label = switch (phase) {
            .idle => "",
            .failed => "!",
            .paused => "Ⅱ",
            .completed => "✓",
            else => if (fraction) |f| std.fmt.bufPrint(&text, "{d:.0}%", .{std.math.clamp(f, 0, 1) * 100}) catch "" else "·",
        };
        if (!std.mem.eql(u8, self.label.getText().?.content, label)) self.label.setTextContent(self.cx.allocator, label) catch {};
        self.label.setTextColor(if (phase == .failed) theme.current().danger_ink else if (phase == .completed) theme.current().ok_ink else theme.current().accent_ink);
        if (self.root.behavior.interaction.a11y) |*props| props.description = switch (phase) {
            .idle => "全局传输队列",
            .running => if (fraction == null) "正在传输，大小未知" else "全局传输进度",
            .waiting => "等待传输",
            .paused => "传输已暂停",
            .failed => "传输失败，打开查看详情",
            .completed => "传输已完成",
        };
        if (changed or (fraction == null and phase == .running)) self.ring.markRenderDirty();
        if (fraction == null and phase == .running) self.cx.scheduleRedrawAfterNs(100 * std.time.ns_per_ms);
    }
    pub fn isInteracting(self: *const View) bool {
        if (!self.root.isDisplayedInTree()) return false;
        const rect = self.root.globalRect();
        const hovered = if (self.cx.hovered_node) |node|
            (node == self.root or node.isDescendantOf(self.root)) and rect.w > 0 and rect.h > 0 and rect.contains(self.cx.mouse_x, self.cx.mouse_y)
        else
            false;
        const focused = if (self.cx.focus_manager.focus_visible)
            if (self.cx.focus_manager.current_focus) |node|
                node == self.root or node.isDescendantOf(self.root)
            else
                false
        else
            false;
        return hovered or focused;
    }
    fn draw(ctx: ui.DrawContext, raw: ?*anyopaque) anyerror!void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        const dl = ctx.display_list orelse return;
        const header = ctx.display_header orelse return;
        const center_x = ctx.local_w / 2;
        const center_y = ctx.local_h / 2;
        const radius = @min(center_x, center_y);
        try dl.append(.{ .arc = .{ .header = header, .cx = center_x, .cy = center_y, .outer_radius = radius, .stroke_width = 2, .start_angle = 0, .end_angle = std.math.tau, .color = theme.current().well_border } });
        const start: f32 = if (self.fraction == null and self.phase == .running) @floatCast(@mod(self.cx.frame_time_ms / 800, 1) * std.math.tau) else -std.math.pi / 2.0;
        const ratio: f32 = if (self.phase == .failed or self.phase == .completed) 1 else self.fraction orelse 0.22;
        if (ratio > 0) try dl.append(.{ .arc = .{ .header = header, .cx = center_x, .cy = center_y, .outer_radius = radius, .stroke_width = 2, .start_angle = start, .end_angle = start + std.math.tau * ratio, .color = if (self.phase == .failed) theme.current().danger else if (self.phase == .completed) theme.current().ok else theme.current().accent } });
    }
};

fn expectCenteredIn(inner: ui.ComputedRect, outer: ui.ComputedRect) !void {
    try std.testing.expectApproxEqAbs(outer.x + outer.w / 2, inner.x + inner.w / 2, 0.01);
    try std.testing.expectApproxEqAbs(outer.y + outer.h / 2, inner.y + inner.h / 2, 0.01);
    try std.testing.expect(inner.x >= outer.x - 0.01 and inner.y >= outer.y - 0.01);
    try std.testing.expect(inner.x + inner.w <= outer.x + outer.w + 0.01 and inner.y + inner.h <= outer.y + outer.h + 0.01);
}

test "transfer toolbar ring, checkmark label, and idle icon stay centered in 26pt mascot rail and 28pt trigger" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(60);
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;

    const Mascot = @import("mascot_island.zig");
    const hooks = struct {
        fn save(_: *anyopaque, _: f32, _: f32) void {}
        fn noop(_: *anyopaque, _: Mascot.Slot) void {}
        fn panel(_: *anyopaque, _: Mascot.Slot) ?*ui.Node {
            return null;
        }
    };
    const mascot = try Mascot.View.mount(cx, scope, root, .{
        .context = root,
        .save_anchor = hooks.save,
        .open_preview = hooks.noop,
        .close_preview = hooks.noop,
        .panel = hooks.panel,
        .pin_preview = hooks.noop,
    }, 1, 0.72);
    const button = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .a11y_label = "全局传输管理器",
    }).mount(scope, cx);
    button.setStyleInline(cx.allocator, .{
        .position = .relative,
        .inset = .{},
        .width = .{ .px = 26 },
        .height = .{ .px = 26 },
        .padding = .{},
        .gap = 0,
        .flex_shrink = 0,
    });
    const view = try View.mount(cx, scope, button);
    try mascot.slot(.transfer).appendChild(cx.allocator, button);

    // Completed state collapsed above the mascot: ring and checkmark center inside both 26pt button and 36pt rail.
    view.update(.completed, null);
    mascot.setActivity(.{ .transfer_active = true });
    for (0..4) |_| {
        cx.requestRedraw();
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    const rail_rect = mascot.rail.globalRect();
    const btn_rect = button.globalRect();
    const ring_rect = view.ring.globalRect();
    const label_rect = view.label.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 36), rail_rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 36), rail_rect.h, 0.01);
    try expectCenteredIn(btn_rect, rail_rect);
    try expectCenteredIn(ring_rect, btn_rect);
    try expectCenteredIn(ring_rect, rail_rect);
    try expectCenteredIn(label_rect, btn_rect);
    try expectCenteredIn(label_rect, rail_rect);

    // Idle state in expanded rail: arrow icon centers inside 26pt button and 28pt slot.
    view.update(.idle, null);
    mascot.setActivity(.{ .transfer_active = false });
    mascot.expanded = true;
    mascot.pinned = true;
    cx.focus_manager.setFocusWithReason(mascot.grab, .tab);
    for (0..10) |_| {
        cx.requestRedraw();
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try expectCenteredIn(view.idle.globalRect(), button.globalRect());
    try expectCenteredIn(view.idle.globalRect(), mascot.slot(.transfer).globalRect());

    // Resizing the trigger between 28pt and 26pt keeps every layer centered.
    button.setStyleInline(cx.allocator, .{ .width = .{ .px = 28 }, .height = .{ .px = 28 } });
    view.update(.completed, null);
    cx.requestRedraw();
    cx.layout();
    try expectCenteredIn(view.ring.globalRect(), button.globalRect());
    try expectCenteredIn(view.label.globalRect(), button.globalRect());
}

test "completed transfer auto-dismiss expires after duration, pauses on interaction, and resets on new completions" {
    var timer: CompletedAutoDismiss = .{};

    // Entering completed starts a 4s hold.
    const start = timer.step(true, 101, false, 10_000);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, start.outcome);
    try std.testing.expectEqual(@as(?u64, CompletedAutoDismiss.duration_ms), start.wake_after_ms);

    // Mid-way check reports exact remaining wait.
    const mid = timer.step(true, 101, false, 11_500);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, mid.outcome);
    try std.testing.expectEqual(@as(?u64, 2500), mid.wake_after_ms);

    // Hovering / focusing pauses countdown without scheduling wakeups.
    const paused = timer.step(true, 101, true, 12_000);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, paused.outcome);
    try std.testing.expectEqual(@as(?u64, null), paused.wake_after_ms);
    const still_paused = timer.step(true, 101, true, 20_000);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, still_paused.outcome);
    try std.testing.expectEqual(@as(?u64, null), still_paused.wake_after_ms);

    // Leaving resumes with the frozen 2000ms remaining.
    const resumed = timer.step(true, 101, false, 20_000);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, resumed.outcome);
    try std.testing.expectEqual(@as(?u64, 2000), resumed.wake_after_ms);

    // A second transfer completing resets to a fresh full duration.
    const renewed = timer.step(true, 202, false, 21_500);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, renewed.outcome);
    try std.testing.expectEqual(@as(?u64, CompletedAutoDismiss.duration_ms), renewed.wake_after_ms);

    // Reaching deadline expires and clears state.
    const expired = timer.step(true, 202, false, 21_500 + CompletedAutoDismiss.duration_ms);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.expired, expired.outcome);
    try std.testing.expect(!timer.active);

    // Leaving completed state (active job starts or user acknowledges) resets cleanly.
    _ = timer.step(true, 303, false, 30_000);
    const inactive = timer.step(false, 0, false, 30_500);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.inactive, inactive.outcome);
    try std.testing.expect(!timer.active);
}

test "transfer toolbar interaction pauses completion and mascot rail hides once auto-dismiss expires" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(60);
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;

    const Mascot = @import("mascot_island.zig");
    const hooks = struct {
        fn save(_: *anyopaque, _: f32, _: f32) void {}
        fn noop(_: *anyopaque, _: Mascot.Slot) void {}
        fn panel(_: *anyopaque, _: Mascot.Slot) ?*ui.Node {
            return null;
        }
    };
    const mascot = try Mascot.View.mount(cx, scope, root, .{
        .context = root,
        .save_anchor = hooks.save,
        .open_preview = hooks.noop,
        .close_preview = hooks.noop,
        .panel = hooks.panel,
        .pin_preview = hooks.noop,
    }, 1, 0.72);
    const button = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .a11y_label = "全局传输管理器",
    }).mount(scope, cx);
    button.setStyleInline(cx.allocator, .{
        .position = .relative,
        .inset = .{},
        .width = .{ .px = 26 },
        .height = .{ .px = 26 },
        .padding = .{},
        .gap = 0,
        .flex_shrink = 0,
    });
    const view = try View.mount(cx, scope, button);
    try mascot.slot(.transfer).appendChild(cx.allocator, button);

    // Completed state shows collapsed transfer pill above mascot.
    var timer: CompletedAutoDismiss = .{};
    view.update(.completed, null);
    mascot.setActivity(.{ .transfer_active = true });
    for (0..4) |_| {
        cx.requestRedraw();
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expect(mascot.rail.isDisplayedInTree());
    try std.testing.expect(mascot.slot(.transfer).isDisplayedInTree());
    try std.testing.expect(!view.isInteracting());

    // Hovering the transfer button reports interacting and pauses expiry.
    const btn_rect = button.globalRect();
    cx.hovered_node = button;
    cx.mouse_x = btn_rect.x + btn_rect.w / 2;
    cx.mouse_y = btn_rect.y + btn_rect.h / 2;
    try std.testing.expect(view.isInteracting());
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, timer.step(true, 1, false, 1000).outcome);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.hold, timer.step(true, 1, view.isInteracting(), 1000 + CompletedAutoDismiss.duration_ms + 5000).outcome);

    // Keyboard focus (focus_visible = true) also counts as interacting; non-visible focus does not.
    cx.hovered_node = null;
    cx.mouse_x = 0;
    cx.mouse_y = 0;
    cx.focus_manager.setFocusWithReason(button, .tab);
    try std.testing.expect(view.isInteracting());
    cx.focus_manager.setFocusWithReason(button, .click);
    try std.testing.expect(!view.isInteracting());

    // Once pointer/focus leave and timer expires, view returns to idle and mascot rail hides.
    const done = timer.step(true, 1, view.isInteracting(), 10_000);
    try std.testing.expectEqual(CompletedAutoDismiss.Outcome.expired, done.outcome);
    view.update(.idle, null);
    mascot.setActivity(.{ .transfer_active = false });
    for (0..4) |_| {
        cx.requestRedraw();
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(Phase.idle, view.phase);
    try std.testing.expect(!mascot.rail.isDisplayedInTree());
    try std.testing.expect(!mascot.slot(.transfer).isDisplayedInTree());
}
