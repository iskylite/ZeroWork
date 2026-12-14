//! Short, interruptible geometry changes. Typing and live output stay immediate.
const std = @import("std");
const ui = @import("ui");

pub fn reduced(cx: *ui.Cx) bool {
    return cx.reduced_motion or cx.renderer_reduced_motion or ui.a11y.preferences.reduceMotion();
}

pub const Easing = enum { cubic_out, sine_in_out };

pub const Reveal = struct {
    enter_ms: f32 = 220,
    exit_ms: f32 = 170,
    easing: Easing = .cubic_out,
    target: bool = false,
    value: ?f32 = null,
    from: f32 = 0,
    started_ms: f64 = 0,

    pub const Frame = struct {
        linear: f32,
        eased: f32,
        moving: bool,
    };

    pub fn snap(self: *Reveal, cx: *ui.Cx, open: bool) void {
        const end: f32 = if (open) 1 else 0;
        self.target = open;
        self.value = end;
        self.from = end;
        self.started_ms = cx.frame_time_ms;
    }

    pub fn step(self: *Reveal, cx: *ui.Cx, open: bool) Frame {
        const end: f32 = if (open) 1 else 0;
        if (self.value == null or reduced(cx)) {
            self.snap(cx, open);
            return .{ .linear = end, .eased = end, .moving = false };
        }
        if (open != self.target) {
            self.from = self.value.?;
            self.target = open;
            self.started_ms = cx.frame_time_ms;
        }
        const dur = if (open) self.enter_ms else self.exit_ms;
        if (dur <= 0 or @abs(end - self.from) < 0.0001) {
            self.value = end;
            return .{ .linear = end, .eased = end, .moving = false };
        }
        const elapsed: f32 = @floatCast(@max(0.0, cx.frame_time_ms - self.started_ms));
        const t = std.math.clamp(elapsed / dur, 0, 1);
        const eased_t: f32 = switch (self.easing) {
            .cubic_out => blk: {
                const rest = 1 - t;
                break :blk 1 - rest * rest * rest;
            },
            .sine_in_out => 0.5 * (1 - @cos(std.math.pi * t)),
        };
        const current = std.math.clamp(self.from + (end - self.from) * eased_t, 0, 1);
        self.value = current;
        const moving = t < 1 and @abs(current - end) > 0.0005;
        if (moving) {
            cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        } else {
            self.value = end;
            self.from = end;
        }
        return .{ .linear = current, .eased = if (moving) current else end, .moving = moving };
    }
};

pub fn setManualCompositeFlags(node: *ui.Node, opacity_active: bool, transform_active: bool) void {
    const bits = &node.frame_state.state_bits.flags;
    if (bits.manual_opacity_animation_active == opacity_active and bits.manual_transform_animation_active == transform_active) return;
    const opacity_completed = bits.manual_opacity_animation_active and !opacity_active;
    const transform_completed = bits.manual_transform_animation_active and !transform_active;
    bits.manual_opacity_animation_active = opacity_active;
    bits.manual_transform_animation_active = transform_active;
    if (opacity_completed or transform_completed) {
        node.requestCompositeAnimationLinger(opacity_completed, transform_completed);
    }
    node.markCompositeDirty();
}

pub fn applyCompositeMotion(node: *ui.Node, allocator: std.mem.Allocator, opacity: f32, translate_x: f32, translate_y: f32, scale: f32, active: bool) void {
    const ext = node.style.ensureExtPanic(allocator);
    const has_transform = @abs(translate_x) > 0.001 or @abs(translate_y) > 0.001 or @abs(scale - 1.0) > 0.0001;
    ext.composited_group = active or has_transform;
    setManualCompositeFlags(node, active, active and has_transform);
    node.setOpacityRaw(opacity);
    node.style.translate_x = translate_x;
    node.style.translate_y = translate_y;
    ext.scale_x = scale;
    ext.scale_y = scale;
    node.markCompositeAnimFrameDirty();
}

pub const Height = struct {
    value: ?f32 = null,
    target: f32 = 0,
    from: f32 = 0,
    started: f64 = 0,

    pub fn sample(self: *Height, cx: *ui.Cx, target: f32, animate: bool) f32 {
        if (self.value == null or !animate or reduced(cx)) {
            self.* = .{ .value = target, .target = target, .from = target, .started = cx.frame_time_ms };
            return target;
        }
        if (@abs(target - self.target) > 0.1) {
            self.from = self.value.?;
            self.target = target;
            self.started = cx.frame_time_ms;
        }
        const t: f32 = @floatCast(std.math.clamp((cx.frame_time_ms - self.started) / 200, 0, 1));
        const rest = 1 - t;
        self.value = self.from + (self.target - self.from) * (1 - rest * rest * rest);
        if (t < 1 and @abs(self.value.? - self.target) > 0.1) cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms) else self.value = self.target;
        return self.value.?;
    }
};

pub const Disclosure = struct {
    cx: *ui.Cx,
    root: *ui.Node,
    content: *ui.Node,
    expanded: bool,
    animating: bool = false,
    motion: Height = .{},

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, content: *ui.Node, expanded: bool) !*Disclosure {
        const root = try ui.box(cx, .{ .width = .fill(), .height = if (expanded) .{ .fit = .{} } else .{ .px = 0 }, .direction = .column, .flex_shrink = 0, .overflow_hidden = true }, .{});
        try root.appendChild(cx.allocator, content);
        return attach(cx, scope, root, content, expanded);
    }
    /// Reuse an existing widget's content slot without replacing its nodes.
    pub fn attach(cx: *ui.Cx, scope: *ui.Scope, root: *ui.Node, content: *ui.Node, expanded: bool) !*Disclosure {
        root.setStyleInline(cx.allocator, .{ .overflow_hidden = true, .flex_shrink = 0 });
        const self = try scope.createState(Disclosure, .{ .cx = cx, .root = root, .content = content, .expanded = expanded });
        try cx.addAfterLayoutHook(self, afterLayout);
        try scope.onCleanup(Disclosure, self, cleanup);
        root.setHitTestVisible(expanded);
        return self;
    }
    pub fn setExpanded(self: *Disclosure, expanded: bool) void {
        if (expanded == self.expanded) return;
        // Freeze the current natural height only for the user transition.
        // Restored/open disclosures otherwise participate in normal layout.
        const current = if (self.root.style.height == .px) self.root.style.height.px else self.root.globalRect().h;
        self.motion = .{ .value = current, .target = current, .from = current, .started = self.cx.frame_time_ms };
        self.root.setStyle(self.cx.allocator, .height, .{ .px = current });
        self.expanded = expanded;
        self.animating = true;
        // Collapsing retains the nodes; only clear focus/input references.
        if (!expanded) self.cx.invalidateReferencesToEx(self.content, false);
        self.root.setHitTestVisible(expanded);
        self.cx.requestRedraw();
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Disclosure = @ptrCast(@alignCast(raw));
        const target = if (self.expanded) self.content.globalRect().h else 0;
        if (self.expanded and !self.animating) {
            // Keeping an open group at a sampled pixel height makes nested
            // details one layout behind after a transcript rebuild. That
            // transient shorter tree clamps the outer reader's scroll offset.
            if (self.root.style.height == .fit) return .done;
            self.root.setStyle(self.cx.allocator, .height, .{ .fit = .{} });
            return .needs_layout;
        }
        const height = self.motion.sample(self.cx, target, self.animating);
        if (@abs(height - target) < 0.1) self.animating = false;
        if (self.expanded and !self.animating) {
            self.root.setStyle(self.cx.allocator, .height, .{ .fit = .{} });
            return .needs_layout;
        }
        if (self.root.style.height == .px and @abs(self.root.style.height.px - height) < 0.05) return .done;
        self.root.setStyle(self.cx.allocator, .height, .{ .px = height });
        return .needs_layout;
    }
    fn cleanup(self: *Disclosure) void {
        self.cx.removeAfterLayoutHook(self);
    }
};

test "layout motion reverses at its current height and finishes at the latest target" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var height: Height = .{};
    cx.frame_time_ms = 0;
    try std.testing.expectEqual(@as(f32, 100), height.sample(cx, 100, true));
    _ = height.sample(cx, 300, true);
    cx.frame_time_ms = 80;
    const expanding = height.sample(cx, 300, true);
    try std.testing.expect(expanding > 100 and expanding < 300);
    try std.testing.expectEqual(expanding, height.sample(cx, 100, true));
    cx.frame_time_ms = 160;
    const shrinking = height.sample(cx, 100, true);
    try std.testing.expect(shrinking > 100 and shrinking < expanding);
    cx.frame_time_ms = 300;
    try std.testing.expectEqual(@as(f32, 100), height.sample(cx, 100, true));
}

test "layout motion honors system reduced motion and immediate viewport constraints" {
    const preferences = ui.a11y.preferences;
    const saved = preferences.current();
    defer preferences.set(saved);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var height: Height = .{};
    _ = height.sample(cx, 100, true);
    preferences.set(.{ .reduce_motion = true });
    try std.testing.expectEqual(@as(f32, 300), height.sample(cx, 300, true));
    preferences.set(.{});
    try std.testing.expectEqual(@as(f32, 80), height.sample(cx, 80, false));
}

test "layout motion disclosure clips both directions and releases its hook with its scope" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(400, 400);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    const content = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 160 }, .flex_shrink = 0 }, .{});
    const disclosure = try Disclosure.mount(cx, scope, content, false);
    try root.appendChild(a, disclosure.root);
    cx.frame_time_ms = 0;
    cx.layout();
    _ = afterTestFrame(disclosure);
    try std.testing.expectEqual(@as(f32, 0), disclosure.root.style.height.px);
    disclosure.setExpanded(true);
    _ = afterTestFrame(disclosure);
    cx.frame_time_ms = 80;
    _ = afterTestFrame(disclosure);
    const opening = disclosure.root.style.height.px;
    try std.testing.expect(opening > 0 and opening < 160);
    disclosure.setExpanded(false);
    _ = afterTestFrame(disclosure);
    try std.testing.expectEqual(opening, disclosure.root.style.height.px);
    cx.frame_time_ms = 300;
    _ = afterTestFrame(disclosure);
    try std.testing.expectEqual(@as(f32, 0), disclosure.root.style.height.px);
}
fn afterTestFrame(disclosure: *Disclosure) ui.AfterLayoutResult {
    disclosure.cx.layout();
    return Disclosure.afterLayout(disclosure, 0, false);
}

test "layout motion restored nested disclosures keep their full height when mounted after layout" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(400, 400);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    const Mount = struct {
        cx: *ui.Cx,
        scope: *ui.Scope,
        group: ?*Disclosure = null,
        clipped: bool = false,
        fn run(raw: *anyopaque, round: u8, _: bool) ui.AfterLayoutResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.group) |group| {
                if (round > 0 and group.root.globalRect().h < 160) self.clipped = true;
                return .done;
            }
            const content = ui.box(self.cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .flex_shrink = 0 }, .{}) catch unreachable;
            const group = Disclosure.mount(self.cx, self.scope, content, true) catch unreachable;
            self.group = group;
            self.cx.root.?.appendChild(a, group.root) catch unreachable;
            const detail = ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 160 }, .flex_shrink = 0 }, .{}) catch unreachable;
            const card = Disclosure.mount(self.cx, self.scope, detail, true) catch unreachable;
            content.appendChild(a, card.root) catch unreachable;
            return .needs_layout;
        }
    };
    var mount: Mount = .{ .cx = cx, .scope = scope };
    try cx.addAfterLayoutHook(&mount, Mount.run);
    defer cx.removeAfterLayoutHook(&mount);
    cx.advanceFrameClock();
    cx.layout();
    _ = cx.render();
    try std.testing.expect(!mount.clipped);
    try std.testing.expectApproxEqAbs(@as(f32, 160), mount.group.?.root.globalRect().h, 0.1);
    try std.testing.expect(mount.group.?.root.style.height == .fit);
}

test "layout motion reveal snaps on first read, reverses continuously, and honors reduced motion" {
    const preferences = ui.a11y.preferences;
    const saved = preferences.current();
    defer preferences.set(saved);
    preferences.set(.{});

    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var reveal: Reveal = .{ .enter_ms = 200, .exit_ms = 160 };
    cx.frame_time_ms = 0;

    const initial = reveal.step(cx, false);
    try std.testing.expectEqual(@as(f32, 0), initial.eased);
    try std.testing.expect(!initial.moving);

    const start_open = reveal.step(cx, true);
    try std.testing.expectEqual(@as(f32, 0), start_open.eased);
    try std.testing.expect(start_open.moving);

    cx.frame_time_ms = 100;
    const mid = reveal.step(cx, true);
    try std.testing.expect(mid.eased > 0.5 and mid.eased < 1.0);
    try std.testing.expect(mid.moving);

    const reversed = reveal.step(cx, false);
    try std.testing.expectApproxEqAbs(mid.eased, reversed.eased, 0.0001);
    try std.testing.expect(reversed.moving);

    cx.frame_time_ms = 260;
    const done = reveal.step(cx, false);
    try std.testing.expectEqual(@as(f32, 0), done.eased);
    try std.testing.expect(!done.moving);

    preferences.set(.{ .reduce_motion = true });
    const instant = reveal.step(cx, true);
    try std.testing.expectEqual(@as(f32, 1), instant.eased);
    try std.testing.expect(!instant.moving);
}
