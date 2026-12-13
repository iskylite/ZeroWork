const std = @import("std");
const ui = @import("ui");
pub const sizing = @import("group_layout.zig");
pub const Layout = sizing.Layout;
pub const Member = @import("group_close_controller.zig").Member;
pub const ClosePhase = @import("group_close_controller.zig").ClosePhase;
pub const ClosePlan = @import("group_close_controller.zig").Plan;
pub const Pane = struct { session: u64, node: *ui.Node };
pub const View = struct {
    id: u32,
    layout: Layout = .side_by_side,
    root: ?*ui.Node = null,
    scope: ?*ui.Scope = null,
    dirty: bool = true,
    panes: std.ArrayList(Pane) = .empty,
    // Presentation only: membership, service handles and the saved split tree do not move.
    floating: std.ArrayList(Float) = .empty,
    zoomed: ?u64 = null,
    before_zoom: ?ui.ComputedRect = null,
    drag_source: ?u64 = null,
    drag_target: ?u64 = null,
    focused: ?u64 = null,
    tree: sizing.Tree = .{},
    saved_layout: ?sizing.Snapshot = null,
    pending_placement: ?struct { source: u64, session: u64, edge: sizing.Edge } = null,
    layout_loaded: bool = false,
    resizing: bool = false,
    persist_pending: bool = false,
    drag_label: ?*ui.Node = null,
    drop_marker: ?*ui.Node = null,
    presented_pin: ?u64 = null,
    drop_edge: sizing.Edge = .right,
    state_hash: u64 = 0,
    close: ?ClosePlan = null,
    dialog: ?*ui.Node = null,
    dialog_scope: ?*ui.Scope = null,
    dialog_open: ?*ui.Signal(bool) = null,
    pub const Float = struct {
        session: u64,
        rect: ui.ComputedRect,
        pub fn constrain(rect: ui.ComputedRect, area: ui.ComputedRect) ui.ComputedRect {
            // Projection and movement must not enlarge a compact tiled pane.
            const w = std.math.clamp(rect.w, 0, @max(0, area.w));
            const h = std.math.clamp(rect.h, 0, @max(0, area.h));
            return .{ .w = w, .h = h, .x = std.math.clamp(rect.x, 0, @max(0, area.w - w)), .y = std.math.clamp(rect.y, 0, @max(0, area.h - h)) };
        }
    };
    pub fn floatingIndex(self: *const View, session: u64) ?usize {
        for (self.floating.items, 0..) |entry, i| if (entry.session == session) return i;
        return null;
    }
    pub fn reconcile(self: *View) void {
        var i: usize = 0;
        while (i < self.floating.items.len) {
            if (self.tree.find(self.floating.items[i].session) == null) {
                _ = self.floating.orderedRemove(i);
            } else i += 1;
        }
        if (self.zoomed) |z| if (self.tree.find(z) == null) {
            self.zoomed = null;
        };
        // Keep one tiled session if the last background pane closed.
        if (self.floating.items.len > 0 and self.floating.items.len == self.tree.count()) _ = self.floating.orderedRemove(0);
    }
    pub fn project(self: *const View, a: std.mem.Allocator) !sizing.Tree {
        var tree: sizing.Tree = .{ .root = self.tree.root };
        errdefer tree.deinit(a);
        try tree.nodes.appendSlice(a, self.tree.nodes.items);
        var tiled: std.ArrayList(u64) = .empty;
        defer tiled.deinit(a);
        for (self.panes.items) |pane| {
            if (self.zoomed) |z| {
                if (pane.session != z) continue;
            } else if (self.floatingIndex(pane.session) != null) continue;
            try tiled.append(a, pane.session);
        }
        try tree.sync(a, tiled.items, self.layout);
        return tree;
    }
    pub fn deinit(self: *View, allocator: std.mem.Allocator) void {
        if (self.close) |*plan| plan.members.deinit(allocator);
        self.floating.deinit(allocator);
        self.panes.deinit(allocator);
        self.tree.deinit(allocator);
        if (self.saved_layout) |snapshot| allocator.free(snapshot.nodes);
    }
};
