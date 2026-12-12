//! Read-only group overview: every member session's captured connection state.
//! The bubble never opens transports, samples latency or reconnects; member rows
//! only switch to the session they describe.
const std = @import("std");
const ui = @import("ui");
const S = @import("group_status_styles.zig");
const cd = @import("../proto/ssh/connection_details.zig");

pub const State = enum { online, connecting, offline };
pub const Text = cd.Text(160);
pub const max_members = 16;

pub const Member = struct {
    pane_id: u64 = 0,
    name: Text = .{},
    path: Text = .{},
    terminal: bool = true,
    address: Text = .{},
    state: State = .offline,
    latency_ms: ?u64 = null,
    current: bool = false,
};

pub const Snapshot = struct {
    group_id: u32 = 0,
    name: Text = .{},
    count: usize = 0,
    online: usize = 0,
    connecting: usize = 0,
    offline: usize = 0,
    members: [max_members]Member = @splat(.{}),

    /// The focused member leads; the remaining rows surface failures first and
    /// keep the roster order inside one state.
    pub fn ordered(self: *const Snapshot, out: *[max_members]usize) usize {
        var count: usize = 0;
        for (self.members[0..self.count], 0..) |member, index| if (member.current) {
            out[count] = index;
            count += 1;
        };
        for ([_]State{ .offline, .connecting, .online }) |state| {
            for (self.members[0..self.count], 0..) |member, index| {
                if (member.current or member.state != state) continue;
                out[count] = index;
                count += 1;
            }
        }
        return count;
    }
};

pub const Select = struct {
    context: *anyopaque,
    select: *const fn (*anyopaque, u64) void,
};

const RowAction = struct {
    view: *View,
    index: usize,
    fn click(self: *RowAction) void {
        self.view.activate(self.index);
    }
    fn enter(self: *RowAction) void {
        self.view.setHovered(self.index, true);
    }
    fn leave(self: *RowAction) void {
        self.view.setHovered(self.index, false);
    }
    fn cleanup(self: *RowAction) void {
        self.view.cx.allocator.destroy(self);
    }
};

const Row = struct {
    box: *ui.Node = undefined,
    icon: *ui.Node = undefined,
    name: *ui.Node = undefined,
    number: *ui.Node = undefined,
    current: bool = false,
    path: *ui.Node = undefined,
    address: *ui.Node = undefined,
    state: *ui.Node = undefined,
    latency: *ui.Node = undefined,
    label: [384]u8 = undefined,
    label_len: usize = 0,
};

const StateStyle = struct { label: []const u8, ink: ui.Color };

fn stateStyle(state: State) StateStyle {
    const c = S.theme.current();
    return switch (state) {
        .online => .{ .label = "在线", .ink = c.ok_ink },
        .connecting => .{ .label = "连接中", .ink = c.warn_ink },
        .offline => .{ .label = "已断开", .ink = c.danger_ink },
    };
}

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    select: ?Select = null,
    root: *ui.Node = undefined,
    chrome: *ui.Node = undefined,
    content: *ui.Node = undefined,
    open: *ui.Signal(bool),
    visible: bool = false,
    dirty: bool = false,
    snapshot: ?Snapshot = null,
    anchor_id: ?u32 = null,
    anchor_rect: ui.widgets.popover.AnchorRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    status_top: f32 = 0,
    viewport: ui.Size = .ZERO,
    row_count: usize = 0,
    hovered: ?usize = null,
    header: *ui.Node = undefined,
    title: *ui.Node = undefined,
    total: *ui.Node = undefined,
    seps: [3]*ui.Node = undefined,
    counts: [3]*ui.Node = undefined,
    rows: [S.visible_rows]Row = @splat(.{}),
    empty: *ui.Node = undefined,
    empty_label: *ui.Node = undefined,
    footer: *ui.Node = undefined,
    footer_line: *ui.Node = undefined,
    footer_label: *ui.Node = undefined,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, select: Select) !*View {
        const self = try cx.allocator.create(View);
        var registered = false;
        errdefer if (!registered) cx.allocator.destroy(self);
        self.* = .{ .cx = cx, .scope = scope, .select = select, .open = try scope.createSignal(bool, false) };
        try scope.onCleanup(View, self, cleanup);
        registered = true;
        const popup = try ui.widgets.Popover(.{
            .group = @import("floating_surface.zig").workspace_popup,
            .open = self.open,
            .trigger = .manual,
            .close_on_outside_click = true,
            .anchor = .{ .virtual = .{ .ctx = self, .getRect = anchor } },
            .position = .bottom_start,
            .width = S.width,
            .max_width = S.width,
            .max_height = S.height(S.visible_rows, true, true),
            .offset = .{ .static = S.anchor_gap },
            .viewport_padding = S.margin,
            .constrain_width_to_viewport = true,
            .flip = true,
            .shift_main_axis = false,
            .on_open_change = cx.on(View, self, openChanged),
        }).mount(scope, cx);
        self.scope = popup.scope;
        self.root = popup.wrapper;
        self.chrome = popup.chrome;
        self.content = popup.content;
        self.root.setStyleInline(cx.allocator, S.wrapper());
        self.chrome.setStyleInline(cx.allocator, S.panel(S.height(1, false, false), cx.viewport.width));
        self.chrome.meta.ownership.meta.test_id = "status.group";
        try self.build();
        return self;
    }

    fn build(self: *View) !void {
        const allocator = self.cx.allocator;
        const c = S.theme.current();
        self.content.setStyleInline(allocator, S.content());
        self.header = try ui.box(self.cx, S.header(false), .{});
        self.title = try ui.text(self.cx, "", S.title());
        self.title.setStyleInline(allocator, S.titleBox(false));
        self.title.meta.ownership.meta.test_id = "status.group.title";
        try self.header.appendChild(allocator, self.title);
        const subtitle = try ui.box(self.cx, S.subtitleRow(), .{});
        self.total = try ui.text(self.cx, "", S.subtitle());
        self.total.meta.ownership.meta.test_id = "status.group.total";
        try subtitle.appendChild(allocator, self.total);
        const inks = [3]ui.Color{ c.ok_ink, c.warn_ink, c.danger_ink };
        const ids = [3][]const u8{ "status.group.online", "status.group.connecting", "status.group.offline" };
        for (0..3) |index| {
            const sep = try ui.text(self.cx, " · ", S.subtitle());
            sep.setStyleInline(allocator, .{ .width = .{ .fit = .{} }, .height = .{ .px = 16 }, .flex_shrink = 0 });
            sep.setTextColor(c.fg_3);
            try subtitle.appendChild(allocator, sep);
            self.seps[index] = sep;
            const count = try ui.text(self.cx, "", S.subtitle());
            count.setStyleInline(allocator, .{ .width = .{ .fit = .{} }, .height = .{ .px = 16 }, .flex_shrink = 0 });
            count.setTextColor(inks[index]);
            count.meta.ownership.meta.test_id = ids[index];
            try subtitle.appendChild(allocator, count);
            self.counts[index] = count;
        }
        try self.header.appendChild(allocator, subtitle);
        try self.content.appendChild(allocator, self.header);
        try self.content.appendChild(allocator, try ui.box(self.cx, S.spacer(S.header_gap), .{}));

        const list = try ui.box(self.cx, S.list(), .{});
        list.meta.ownership.meta.test_id = "status.group.members";
        const row_ids = [S.visible_rows][]const u8{ "status.group.row.0", "status.group.row.1", "status.group.row.2", "status.group.row.3", "status.group.row.4" };
        for (&self.rows, 0..) |*row, index| {
            const box = try ui.box(self.cx, S.row(), .{});
            box.meta.ownership.meta.test_id = row_ids[index];
            const action = try allocator.create(RowAction);
            action.* = .{ .view = self, .index = index };
            try self.scope.onCleanup(RowAction, action, RowAction.cleanup);
            box.behavior.events.on_click = self.cx.on(RowAction, action, RowAction.click);
            box.behavior.events.on_hover = self.cx.on(RowAction, action, RowAction.enter);
            box.behavior.events.on_leave = self.cx.on(RowAction, action, RowAction.leave);
            box.behavior.interaction.focusable = true;
            box.behavior.interaction.a11y = .{ .role = .button, .label = "", .description = null };
            row.icon = try ui.iconTint(self.cx, ui.icons.terminal, c.fg_2, S.icon(S.icon_size));
            row.icon.setStyleInline(allocator, .{ .align_self = .start, .margin = .{ .top = 9 } });
            try box.appendChild(allocator, row.icon);
            const identity = try ui.box(self.cx, S.identity(), .{});
            const name_row = try ui.box(self.cx, S.nameRow(), .{});
            row.name = try ui.text(self.cx, "", S.name());
            try name_row.appendChild(allocator, row.name);
            row.number = try ui.text(self.cx, "", S.name());
            try name_row.appendChild(allocator, row.number);
            row.path = try ui.text(self.cx, "", S.path());
            row.path.setStyleInline(allocator, .{ .width = .fill(), .min_width = 0, .height = .{ .px = 18 }, .overflow_hidden = true });
            try name_row.appendChild(allocator, row.path);
            try identity.appendChild(allocator, name_row);
            row.address = try ui.text(self.cx, "", S.address());
            row.address.setStyleInline(allocator, S.addressBox());
            try identity.appendChild(allocator, row.address);
            try box.appendChild(allocator, identity);
            const right = try ui.box(self.cx, S.right(), .{});
            row.state = try ui.text(self.cx, "", S.stateText());
            row.state.setStyleInline(allocator, S.fillText());
            try right.appendChild(allocator, row.state);
            row.latency = try ui.text(self.cx, "", S.latency());
            row.latency.setStyleInline(allocator, S.fillSmall());
            try right.appendChild(allocator, row.latency);
            try box.appendChild(allocator, right);
            // The row box owns the click; its painted content must not steal it.
            passThrough(allocator, box);
            row.box = box;
            try list.appendChild(allocator, box);
        }
        try self.content.appendChild(allocator, list);

        self.empty = try ui.box(self.cx, S.empty(), .{});
        self.empty.meta.ownership.meta.test_id = "status.group.empty";
        self.empty_label = try ui.text(self.cx, "", S.emptyText());
        try self.empty.appendChild(allocator, self.empty_label);
        self.empty.setDisplay(.none);
        try self.content.appendChild(allocator, self.empty);

        self.footer = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 0, .margin = .{ .top = S.footer_gap }, .flex_shrink = 0 }, .{});
        self.footer_line = try ui.box(self.cx, S.footerLine(), .{});
        const footer_box = try ui.box(self.cx, S.footerBox(), .{});
        self.footer_label = try ui.text(self.cx, "", S.footerText());
        self.footer_label.meta.ownership.meta.test_id = "status.group.more";
        try footer_box.appendChild(allocator, self.footer_label);
        try self.footer.appendChild(allocator, self.footer_line);
        try self.footer.appendChild(allocator, footer_box);
        self.footer.setDisplay(.none);
        try self.content.appendChild(allocator, self.footer);
    }

    pub fn show(self: *View, snapshot: Snapshot, trigger: *ui.Node, status_top: f32) !void {
        if (!std.math.isFinite(status_top) or status_top < 0) return error.InvalidAnchor;
        if (self.visible and self.snapshot != null and self.snapshot.?.group_id == snapshot.group_id and self.anchor_id == trigger.id) {
            self.hide();
            return;
        }
        self.snapshot = snapshot;
        self.anchor_id = trigger.id;
        const rect = self.triggerRect(trigger);
        self.status_top = if (rect.y < self.cx.viewport.height / 2) rect.y else status_top;
        self.anchor_rect = .{ .x = rect.x, .y = self.status_top, .w = rect.w, .h = if (rect.y < self.cx.viewport.height / 2) rect.h else 0 };
        self.visible = true;
        self.open.set(true);
        self.dirty = true;
        try self.flush();
    }

    pub fn update(self: *View, snapshot: Snapshot) !void {
        const current = self.snapshot orelse return error.GroupNotVisible;
        if (current.group_id != snapshot.group_id) return error.GroupChanged;
        if (std.meta.eql(current, snapshot)) return;
        self.snapshot = snapshot;
        self.dirty = true;
        self.cx.requestRedraw();
    }

    pub fn isVisible(self: *const View) bool {
        return self.visible;
    }

    pub fn flush(self: *View) !void {
        if (!self.visible or self.snapshot == null) return;
        const snapshot = &self.snapshot.?;
        if (!std.meta.eql(self.viewport, self.cx.viewport)) {
            self.viewport = self.cx.viewport;
            self.dirty = true;
        }
        const room = self.availableHeight();
        const states = @as(u8, @intFromBool(snapshot.online > 0)) + @as(u8, @intFromBool(snapshot.connecting > 0)) + @as(u8, @intFromBool(snapshot.offline > 0));
        const stacked = states > 1 or self.cx.viewport.width < 280;
        var rows = @min(snapshot.count, S.visible_rows);
        while (rows > 1 and S.height(rows, snapshot.count > rows, stacked) > room) rows -= 1;
        self.row_count = rows;
        const footer = snapshot.count > rows;
        const desired = S.height(@max(rows, 1), footer, stacked);
        const h = @min(desired, @max(120, room));
        const w = @min(S.width, @max(0, self.cx.viewport.width - S.margin * 2));
        if (self.chrome.style.height != .px or self.chrome.style.height.px != h or self.chrome.style.width != .px or self.chrome.style.width.px != w) {
            self.dirty = true;
        }
        if (!self.dirty) return;
        self.dirty = false;
        // Before its first open, the popover can still have grow dimensions.
        // Apply the themed paint with the computed viewport bounds only here.
        self.chrome.setStyleInline(self.cx.allocator, S.panel(h, self.cx.viewport.width));
        self.header.setStyleInline(self.cx.allocator, S.header(stacked));
        self.title.setStyleInline(self.cx.allocator, S.titleBox(stacked));
        try self.refresh(w);
        self.cx.requestRedraw();
    }

    pub fn reanchor(self: *View, status_top: f32) void {
        if (!self.visible) return;
        const trigger = find(self.cx.root orelse return, self.anchor_id orelse return) orelse {
            self.dismiss();
            return;
        };
        if (!trigger.isDisplayedInTree()) {
            self.dismiss();
            return;
        }
        const rect = self.triggerRect(trigger);
        const next: ui.widgets.popover.AnchorRect = .{ .x = rect.x, .y = if (rect.y < self.cx.viewport.height / 2) rect.y else status_top, .w = rect.w, .h = if (rect.y < self.cx.viewport.height / 2) rect.h else 0 };
        if (std.meta.eql(next, self.anchor_rect)) return;
        self.status_top = if (rect.y < self.cx.viewport.height / 2) rect.y else status_top;
        self.anchor_rect = next;
        self.dirty = true;
        self.chrome.markLayoutDirty();
        self.cx.requestRedraw();
    }

    pub fn retheme(self: *View) !void {
        self.applyTheme();
        self.dirty = true;
        try self.flush();
    }

    pub fn hide(self: *View) void {
        self.hideWithoutFocus();
        if (find(self.cx.root orelse return, self.anchor_id orelse return)) |trigger| if (trigger.style.display != .none) self.cx.setFocus(trigger);
    }

    /// Context changes must not steal focus back from the newly selected pane.
    pub fn dismiss(self: *View) void {
        self.hideWithoutFocus();
    }

    fn hideWithoutFocus(self: *View) void {
        self.hovered = null;
        if (!self.visible and !self.open.peek()) return;
        self.visible = false;
        self.open.set(false);
        self.cx.requestRedraw();
    }

    fn openChanged(self: *View, value: bool) void {
        if (!value and self.visible) {
            const focused = self.cx.focus_manager.current_focus;
            if (focused != null and focused.?.isDescendantOf(self.chrome)) self.hide() else self.dismiss();
        }
    }

    fn applyTheme(self: *View) void {
        const c = S.theme.current();
        self.title.setTextColor(c.fg_1);
        self.total.setTextColor(c.fg_2);
        const inks = [3]ui.Color{ c.ok_ink, c.warn_ink, c.danger_ink };
        for (self.seps) |node| node.setTextColor(c.fg_3);
        for (self.counts, inks) |node, ink| node.setTextColor(ink);
        for (&self.rows) |*row| {
            row.name.setTextColor(c.fg_1);
            row.number.setTextColor(c.fg_1);
            row.path.setTextColor(c.fg_3);
            row.address.setTextColor(c.fg_3);
            row.latency.setTextColor(c.fg_3);
        }
        self.empty_label.setTextColor(c.fg_3);
        self.footer_label.setTextColor(c.fg_3);
        self.footer_line.setBackground(c.fg_1.withAlpha(18));
    }

    fn refresh(self: *View, panel_width: f32) !void {
        const allocator = self.cx.allocator;
        const snapshot = &self.snapshot.?;
        var buffer: [512]u8 = undefined;
        try self.title.setTextContent(allocator, if (snapshot.name.slice().len == 0) "会话组" else snapshot.name.slice());
        try self.total.setTextContent(allocator, try std.fmt.bufPrint(&buffer, "{d} 个会话", .{snapshot.count}));
        const entries = [3]struct { value: usize, label: []const u8 }{
            .{ .value = snapshot.online, .label = "在线" },
            .{ .value = snapshot.connecting, .label = "连接中" },
            .{ .value = snapshot.offline, .label = "已断开" },
        };
        for (entries, 0..) |entry, index| {
            const shown = entry.value != 0;
            self.counts[index].setDisplay(if (shown) .flex else .none);
            self.seps[index].setDisplay(if (shown) .flex else .none);
            if (!shown) continue;
            try self.counts[index].setTextContent(allocator, try std.fmt.bufPrint(&buffer, "{d} {s}", .{ entry.value, entry.label }));
        }

        var order: [max_members]usize = undefined;
        const ordered = snapshot.ordered(&order);
        const rows = @min(self.row_count, ordered);
        for (&self.rows, 0..) |*row, index| {
            const shown = index < rows and snapshot.count != 0;
            row.box.setDisplay(if (shown) .flex else .none);
            if (!shown) continue;
            const member = &snapshot.members[order[index]];
            const style = stateStyle(member.state);
            const asset = if (member.terminal) ui.icons.terminal else ui.icons.monitor;
            row.icon.setIcon(.{ .icon_id = asset.icon_id.?, .rep = asset.pickRep(S.icon_size).?, .tint = S.theme.current().fg_2 });
            row.current = member.current;
            self.paintRow(index);
            const name = if (member.name.slice().len == 0) "未知" else member.name.slice();
            try row.name.setTextContent(allocator, name);
            const with_path = member.path.slice().len != 0;
            // The session number is a separate, nonshrinking run. Long host names
            // may ellipsize, but two sessions on the same host stay distinguishable.
            const number = try std.fmt.bufPrint(&buffer, "#{d}", .{member.pane_id});
            try row.number.setTextContent(allocator, number);
            const font = S.name();
            // Keep a small shaping allowance for the fractional popover anchor.
            // On Retina, the rendered run can exceed the measured advance.
            const name_width = @ceil(self.cx.text.measureTextWidth(name, font.font_size, font.font_weight, false)) + 4;
            const number_width = @ceil(self.cx.text.measureTextWidth(number, font.font_size, font.font_weight, false)) + 1;
            row.number.setStyleInline(allocator, S.numberBox(number_width));
            row.name.setStyleInline(allocator, S.nameBox(panel_width, name_width, number_width, with_path));
            row.path.setDisplay(if (with_path) .flex else .none);
            try row.path.setTextContent(allocator, member.path.slice());
            try row.address.setTextContent(allocator, if (member.address.slice().len == 0) "—" else member.address.slice());
            try row.state.setTextContent(allocator, style.label);
            row.state.setTextColor(style.ink);
            try row.latency.setTextContent(allocator, if (member.state == .online and member.latency_ms != null) try std.fmt.bufPrint(&buffer, "{d} ms", .{member.latency_ms.?}) else "—");
            const label = std.fmt.bufPrint(&row.label, "{s}{s} #{d} {s} · {s}", .{ if (member.current) "当前 " else "", name, member.pane_id, member.path.slice(), style.label }) catch "";
            row.label_len = label.len;
            if (row.box.behavior.interaction.a11y) |*props| props.label = row.label[0..row.label_len];
        }
        self.empty.setDisplay(if (snapshot.count == 0) .flex else .none);
        if (snapshot.count == 0) try self.empty_label.setTextContent(allocator, "组内暂无会话");
        const hidden = snapshot.count -| rows;
        self.footer.setDisplay(if (hidden > 0) .flex else .none);
        if (hidden > 0) try self.footer_label.setTextContent(allocator, try std.fmt.bufPrint(&buffer, "还有 {d} 个会话", .{hidden}));
    }

    fn activate(self: *View, index: usize) void {
        const snapshot = &(self.snapshot orelse return);
        var order: [max_members]usize = undefined;
        const ordered = snapshot.ordered(&order);
        if (index >= ordered or index >= self.row_count) return;
        const member = snapshot.members[order[index]];
        const select = self.select orelse return;
        self.hide();
        select.select(select.context, member.pane_id);
    }

    fn setHovered(self: *View, index: usize, entered: bool) void {
        const previous = self.hovered;
        if (entered) {
            self.hovered = index;
        } else if (self.hovered != null and self.hovered.? == index) {
            self.hovered = null;
        } else return;
        if (previous) |old| self.paintRow(old);
        if (entered) self.paintRow(index);
    }

    fn paintRow(self: *View, index: usize) void {
        const row = &self.rows[index];
        row.box.setBackground(if (row.current) S.currentRow() else if (self.hovered == index) S.rowHover() else ui.Color.TRANSPARENT);
    }

    fn availableHeight(self: *View) f32 {
        const below = self.cx.viewport.height - self.status_top - self.anchor_rect.h - S.anchor_gap - S.margin;
        const above = self.status_top - S.anchor_gap - S.margin;
        return @max(0, @max(below, above));
    }

    fn anchor(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.visible) if (self.cx.root) |root| if (self.anchor_id) |id| if (find(root, id)) |trigger| {
            const rect = self.triggerRect(trigger);
            if (trigger.isDisplayedInTree() and rect.w > 0) return self.alignedAnchor(rect);
        };
        return self.alignedAnchor(self.anchor_rect);
    }

    fn triggerRect(self: *View, trigger: *ui.Node) ui.widgets.popover.AnchorRect {
        var r = trigger.globalRect();
        if (self.cx.root) |root| {
            if (@import("status_connection_view.zig").tabAt(root, r)) |tab| r = tab.globalRect();
        }
        return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }

    fn alignedAnchor(self: *View, rect: ui.widgets.popover.AnchorRect) ui.widgets.popover.AnchorRect {
        const w = @min(S.width, @max(0, self.cx.viewport.width - S.margin * 2));
        const x = rect.x - S.anchor_outset;
        return .{ .x = @max(S.margin, @min(x, self.cx.viewport.width - w - S.margin)), .y = rect.y, .w = 0, .h = if (rect.y < self.cx.viewport.height / 2) rect.h else 0 };
    }

    fn cleanup(self: *View) void {
        self.cx.allocator.destroy(self);
    }
};

fn passThrough(allocator: std.mem.Allocator, node: *ui.Node) void {
    for (node.children.items) |child| {
        child.setStyleInline(allocator, .{ .hit_behavior = .pass_through });
        passThrough(allocator, child);
    }
}

/// Bounded copy for a member label; truncation keeps UTF-8 valid.
pub fn textOf(value: []const u8) Text {
    var length = @min(value.len, 160);
    while (length > 0 and !std.unicode.utf8ValidateSlice(value[0..length])) length -= 1;
    var result: Text = .{};
    @memcpy(result.bytes[0..length], value[0..length]);
    result.len = length;
    return result;
}

fn find(node: *ui.Node, id: u32) ?*ui.Node {
    if (node.id == id) return node;
    for (node.children.items) |child| if (find(child, id)) |found| return found;
    return null;
}
