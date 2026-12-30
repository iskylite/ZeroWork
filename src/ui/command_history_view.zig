//! Per-execution terminal history. Opening or locating a record never writes PTY input.
//! Showing a card never replays a command or changes PTY input.
const std = @import("std");
const ui = @import("ui");
const Workspace = @import("workspace.zig").Workspace;
const Terminal = @import("terminal_view.zig").TerminalViewNode;
const Command = @import("../vt/snapshot.zig").Command;
const annotations = @import("command_annotations.zig");
const S = @import("command_history_styles.zig");
const clock = @import("../platform/realtime.zig");

pub const Mode = enum { closed, preview, pinned };
const floating_surface = @import("floating_surface.zig");
pub const View = struct {
    workspace_chrome: bool = false,
    mascot: ?*@import("mascot_island.zig").View = null,
    unavailable: *ui.Signal(bool),
    cx: *ui.Cx,
    scope: *ui.Scope,
    workspace: *Workspace,
    root: *ui.Node,
    floating: *floating_surface.Surface,
    title: *ui.Node,
    count: *ui.Node,
    summary: *ui.Node,
    empty_text: *ui.Node,
    scroll: ui.widgets.ScrollAreaResult,
    empty: *ui.Node,
    virtual: *ui.widgets.VirtualListState,
    records: std.ArrayList(Command) = .empty,
    buttons: [2]*ui.Node,
    rows: std.ArrayList(Row) = .empty,
    mode: Mode = .closed,
    force_refresh: bool = false,
    suppressed: bool = false,
    leave_ns: ?i128 = null,
    signature: u64 = 0,
    active_id: u64 = 0,
    visible_count: usize = 0,
    colors: S.theme.Colors,
    const Action = struct {
        view: *View,
        id: u64 = 0,
        owner_id: u64 = 0,
        fn invoke(action: *Action) void {
            const self = action.view;
            if (self.active_id != action.owner_id) return;
            const terminal_node = self.terminal() orelse return;
            self.mode = .pinned;
            _ = terminal_node.locateCommand(action.id);
            self.cx.requestRedraw();
        }
    };
    const Row = struct { root: *ui.Node, card: *ui.Node, state: *ui.Node, command: *ui.Node, meta: *ui.Node, locate: *ui.Node, tip: *ui.Node, tip_open: ?*ui.Signal(bool), action: *Action };

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, workspace: *Workspace, parent: *ui.Node, ssh_bar: *ui.Node, local_bar: *ui.Node) !*View {
        const self = try cx.allocator.create(View);
        const root = try ui.box(cx, S.panel(), .{});
        @import("floating_input.zig").protect(cx, root);
        root.meta.ownership.meta.test_id = "terminal.command-history";
        root.setDisplay(.none);
        const header = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 22 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 }, .{});
        try header.appendChild(cx.allocator, try S.theme.icon(cx, ui.icons.list_restart, "accent_ink", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 } }));
        const heading = try ui.text(cx, "命令历史", S.text(13, 600, false));
        heading.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
        try header.appendChild(cx.allocator, heading);
        const title = try ui.text(cx, "", S.text(11, 400, true));
        title.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0 });
        try header.appendChild(cx.allocator, title);
        const close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .a11y_label = "关闭命令历史", .base_style = @import("socks_info_styles.zig").iconButton(22), .hover_style = .{ .background = S.theme.states().hover }, .on_click = cx.on(View, self, hide) }).mount(scope, cx);
        close.setStyleInline(cx.allocator, @import("socks_info_styles.zig").iconButton(22));
        close.meta.ownership.meta.test_id = "terminal.command-history.close";
        try close.appendChild(cx.allocator, try S.theme.icon(cx, ui.icons.x, "fg_2", .{ .width = .{ .px = 14 }, .height = .{ .px = 14 } }));
        try header.appendChild(cx.allocator, close);
        _ = try @import("control_hint.zig").attach(cx, scope, close, "关闭命令历史", .{});
        try root.appendChild(cx.allocator, header);
        const summary = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 18 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 }, .{});
        summary.meta.ownership.meta.test_id = "terminal.command-history.summary";
        summary.setDisplay(.none);
        try summary.appendChild(cx.allocator, try ui.text(cx, "最近命令", S.text(11, 400, true)));
        try summary.appendChild(cx.allocator, try ui.spacer(cx));
        const count = try ui.text(cx, "", S.text(11, 400, true));
        try summary.appendChild(cx.allocator, count);
        try root.appendChild(cx.allocator, summary);
        const list = try ui.widgets.VirtualList(.{ .item_count = @as(usize, 0), .measure_items = true, .estimate_item_height = S.record_height + S.record_gap, .overscan = 2 }).mountWithContext(scope, cx, self, null, renderItem);
        const scroll: ui.widgets.ScrollAreaResult = .{ .container = list.container, .content = list.state.content_node, .state = list.state.scroll_state };
        scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0 });
        scroll.container.setDisplay(.none);
        scroll.content.setStyleInline(cx.allocator, .{ .width = .fill(), .padding = .{} });
        try root.appendChild(cx.allocator, scroll.container);
        const empty = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0, .overflow = .hidden, .direction = .column, .align_items = .center, .justify = .center, .gap = 8 }, .{});
        empty.meta.ownership.meta.test_id = "terminal.command-history.empty";
        try empty.appendChild(cx.allocator, try S.theme.icon(cx, ui.icons.get("square-terminal") orelse ui.icons.list_restart, "fg_2", .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .flex_shrink = 0 }));
        const empty_text = try ui.text(cx, "暂无命令记录", S.text(12, 400, true));
        try empty.appendChild(cx.allocator, empty_text);
        try root.appendChild(cx.allocator, empty);
        self.* = .{ .cx = cx, .scope = scope, .workspace = workspace, .root = root, .floating = undefined, .title = title, .count = count, .summary = summary, .scroll = scroll, .empty = empty, .empty_text = empty_text, .virtual = list.state, .buttons = undefined, .colors = S.theme.current(), .unavailable = try scope.createSignal(bool, true) };
        try scope.onCleanup(View, self, cleanup);
        self.buttons = .{ try self.button(ssh_bar, "status.command-history"), try self.button(local_bar, "local.status.command-history") };
        try parent.appendChild(cx.allocator, root);
        try cx.addAfterLayoutHook(self, tick);
        self.floating = try floating_surface.Surface.mount(cx, scope, root, .{ .close = cx.on(View, self, hide), .group = floating_surface.workspace_popup, .outside_click = true });
        return self;
    }
    fn button(self: *View, bar: *ui.Node, id: []const u8) !*ui.Node {
        const trigger = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .a11y_label = "命令历史", .disabled = self.unavailable, .base_style = @import("status_connection_styles.zig").metricTrigger(28), .hover_style = .{ .background = S.theme.states().hover }, .on_click = self.cx.on(View, self, toggle) }).mount(self.scope, self.cx);
        trigger.setStyleInline(self.cx.allocator, .{ .align_items = .center, .justify = .center, .padding = .{}, .gap = 0 });
        trigger.meta.ownership.meta.test_id = id;
        try trigger.appendChild(self.cx.allocator, try S.theme.icon(self.cx, ui.icons.list_restart, "fg_2", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 } }));
        try bar.appendChild(self.cx.allocator, trigger);
        // Return the hint shell: status-bar show/hide drives it, not the inner button.
        return try @import("control_hint.zig").attachOwned(self.cx, trigger, "命令历史", .{});
    }
    fn terminal(self: *View) ?*Terminal {
        const index = self.workspace.active_tab orelse return null;
        if (index >= self.workspace.tabs.items.len) return null;
        const tab = self.workspace.tabs.items[index];
        if (tab.terminal == null) return null;
        return &tab.terminal.?;
    }
    pub fn show(self: *View, enabled: bool) void {
        if (enabled) {
            const terminal_node = self.terminal() orelse return;
            if (self.mode == .closed) self.cx.dispatcher.cancelScrollGesture();
            terminal_node.refreshCommandHistory(true);
            self.force_refresh = true;
        } else {
            self.force_refresh = false;
        }
        self.mode = if (enabled) .pinned else .closed;
        self.root.setDisplay(if (enabled) .flex else .none);
        if (enabled) self.floating.setTrigger(if (self.buttons[0].isDisplayedInTree()) self.buttons[0] else self.buttons[1]);
        if (enabled) self.floating.activate() else self.floating.deactivate();
        self.suppressed = !enabled;
        self.leave_ns = null;
        self.cx.requestRedraw();
    }
    pub fn toggle(self: *View) void {
        self.show(self.mode != .pinned);
    }
    pub fn hide(self: *View) void {
        self.show(false);
    }
    fn contains(self: *View, node: *ui.Node) bool {
        if (!node.isDisplayedInTree()) return false;
        const r = node.globalRect();
        return r.w > 0 and r.h > 0 and self.cx.mouse_x >= r.x and self.cx.mouse_x <= r.x + r.w and self.cx.mouse_y >= r.y and self.cx.mouse_y <= r.y + r.h;
    }
    fn tick(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        self.update() catch |err| std.log.debug("command history: {s}", .{@errorName(err)});
        return .done;
    }
    fn update(self: *View) !void {
        const active = self.terminal();
        if (self.unavailable.peek() != (active == null)) self.unavailable.set(active == null);
        for (self.buttons, 0..) |button_node, index| button_node.setDisplay(if (active != null or (self.workspace_chrome and index == 0)) .flex else .none);
        if (active == null) self.mode = .closed;
        // The workspace task strip drives its preview and exit delay. Do not
        // let the old status-bar hook open another presentation on the same hover.
        const inside = !self.workspace_chrome and (self.contains(self.buttons[0]) or self.contains(self.buttons[1]));
        const popup_open = self.mode == .closed and self.cx.overlay_stack.hasGroup(floating_surface.workspace_popup);
        if (!inside or popup_open) self.suppressed = inside;
        if (active != null and inside and self.mode == .closed and !self.suppressed) {
            self.mode = .preview;
            self.force_refresh = true;
            active.?.refreshCommandHistory(true);
        }
        if (self.mode == .preview) {
            if (inside or self.contains(self.root)) {
                self.leave_ns = null;
            } else {
                const now = clock.monotonicNs();
                const grace_ns: i128 = 150 * std.time.ns_per_ms;
                if (self.leave_ns) |start| {
                    const elapsed = now - start;
                    if (elapsed >= grace_ns) {
                        self.mode = .closed;
                        self.leave_ns = null;
                    } else {
                        self.cx.scheduleRedrawAfterNs(@intCast(grace_ns - elapsed));
                    }
                } else {
                    self.leave_ns = now;
                    self.cx.scheduleRedrawAfterNs(@intCast(grace_ns));
                }
            }
        }
        if (self.mode != .closed and self.root.style.display == .none) self.cx.dispatcher.cancelScrollGesture();
        self.root.setDisplay(if (self.mode == .closed) .none else .flex);
        if (self.mode == .closed) return;
        const terminal_node = active.?;
        const tab = self.workspace.tabs.items[self.workspace.active_tab.?];
        const pane = tab.root.globalRect();
        const id = @as(u64, @intCast(tab.id));
        if (self.active_id != id) {
            terminal_node.refreshCommandHistory(true);
            self.force_refresh = true;
        }
        if (terminal_node.command_history_pending) {
            terminal_node.refreshCommandHistory(false);
            if (terminal_node.command_history_pending) self.cx.scheduleRedrawAfterNs(250 * std.time.ns_per_ms);
        }
        var hasher = std.hash.Wyhash.init(id);
        const commands = terminal_node.commandHistory();
        for (commands) |command| {
            std.hash.autoHash(&hasher, .{ command.id, command.state, command.exit_code, command.ai_execution_id, command.start_ms });
            if (command.command) |text| hasher.update(text);
            if (command.state != .running) {
                std.hash.autoHash(&hasher, command.elapsed_ms);
            }
        }
        hasher.update(std.mem.asBytes(&terminal_node.command_history_partial));
        hasher.update(std.mem.asBytes(&terminal_node.command_history_pending));
        if (self.force_refresh or self.signature != hasher.final() or self.active_id != id or !std.meta.eql(self.colors, S.theme.current())) {
            self.force_refresh = false;
            self.colors = S.theme.current();
            self.root.setStyleInline(self.cx.allocator, .{ .background = self.colors.overlay, .glass = S.theme.popoverGlass() });
            self.signature = hasher.final();
            self.active_id = id;
            try self.rebuild(terminal_node, commands, tab.titleSlice());
        }
        const size = S.panelSize(self.visible_count != 0, self.virtual.totalContentHeight(), pane.w - 24, pane.h - 24);
        const w = size.w;
        const h = size.h;
        const trigger = self.buttons[0].globalRect();
        const parent = self.root.parent.?.globalRect();
        const placement = @import("mascot_island.zig");
        const card: ui.ComputedRect = if (self.mascot) |mascot| blk: {
            const footprint = mascot.toolFootprint() orelse {
                self.hide();
                return;
            };
            break :blk placement.lateralPanelRect(parent, footprint.bounds, trigger, w, h, 250, 100) orelse {
                self.hide();
                return;
            };
        } else if (self.workspace_chrome)
            placement.panelRect(parent, trigger, w, h)
        else
            .{ .x = pane.x + pane.w - w - 12, .y = pane.y + pane.h - h - 12, .w = w, .h = h };
        const left = card.x - parent.x;
        const top = card.y - parent.y;
        const cur_inset = self.root.style.inset();
        const cur_w = self.root.style.width;
        const cur_h = self.root.style.height;
        if (cur_inset.left != .px or @abs(cur_inset.left.px - left) > 0.5 or
            cur_inset.top != .px or @abs(cur_inset.top.px - top) > 0.5 or
            cur_w != .px or @abs(cur_w.px - card.w) > 0.5 or
            cur_h != .px or @abs(cur_h.px - card.h) > 0.5)
        {
            self.root.setStyleInline(self.cx.allocator, .{ .inset = .{ .left = .{ .px = left }, .top = .{ .px = top } }, .width = .{ .px = card.w }, .height = .{ .px = card.h } });
        }
    }
    fn clearRecords(self: *View) void {
        for (self.records.items) |command| if (command.command) |text| self.cx.allocator.free(text);
        self.records.deinit(self.cx.allocator);
        self.records = .empty;
    }
    fn rebuild(self: *View, _: *Terminal, commands: []const Command, owner_name: []const u8) !void {
        self.clearRecords();
        try self.records.ensureTotalCapacity(self.cx.allocator, commands.len);
        for (commands) |command| {
            var copy = command;
            copy.command = if (command.command) |text| try self.cx.allocator.dupe(u8, text) else null;
            self.records.appendAssumeCapacity(copy);
        }
        std.mem.sort(Command, self.records.items, {}, struct {
            fn less(_: void, left: Command, right: Command) bool {
                return left.id > right.id;
            }
        }.less);
        self.visible_count = self.records.items.len;
        self.empty.setDisplay(if (self.visible_count == 0) .flex else .none);
        self.scroll.container.setDisplay(if (self.visible_count == 0) .none else .flex);
        self.summary.setDisplay(if (self.visible_count == 0) .none else .flex);
        try self.title.setTextContent(self.cx.allocator, owner_name);
        const terminal_node = self.terminal().?;
        try self.empty_text.setTextContent(self.cx.allocator, if (terminal_node.command_history_pending) "正在同步命令记录…" else if (terminal_node.command_history_partial) "暂无可用命令记录" else "暂无命令记录");

        var count: [80]u8 = undefined;
        try self.count.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&count, "{d} 条{s}", .{ self.visible_count, if (terminal_node.command_history_partial) " · 部分记录" else if (terminal_node.command_history_pending) " · 同步中" else "" }));
        ui.widgets.virtual_list.updateItemCount(self.virtual, self.visible_count);
        ui.widgets.virtual_list.refreshRange(self.virtual, 0, self.visible_count);
    }
    fn renderItem(node: *ui.Node, index: usize, _: *ui.Cx, raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        self.renderRecord(node, index) catch |err| std.log.debug("command history row: {s}", .{@errorName(err)});
    }
    fn renderRecord(self: *View, node: *ui.Node, index: usize) !void {
        if (index >= self.records.items.len) return;
        node.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .padding = .{ .bottom = if (index + 1 == self.records.items.len) 0 else S.record_gap }, .flex_shrink = 0 });
        var found: ?Row = null;
        for (self.rows.items) |row| if (row.root.parent == node) {
            found = row;
            break;
        };
        const row = found orelse try self.makeRow(node);
        const value = self.records.items[index];
        const terminal_node = self.terminal() orelse return;
        row.action.id = value.id;
        row.action.owner_id = self.active_id;
        row.root.setDisplay(.flex);
        row.card.setStyleInline(self.cx.allocator, S.row());
        row.command.setTextColor(self.colors.fg_1);
        row.state.setTextColor(switch (value.state) {
            .running => self.colors.accent_ink,
            .succeeded => self.colors.ok_ink,
            .failed => self.colors.danger_ink,
            .unknown => self.colors.fg_3,
        });
        try row.state.setTextContent(self.cx.allocator, annotations.glyph(value.state));
        row.meta.setTextColor(self.colors.fg_2);
        try row.command.setTextContent(self.cx.allocator, value.command orelse "命令文本未知");
        const location_available = terminal_node.commandLocationAvailable(value.id);
        row.locate.setDisplay(if (location_available) .flex else .none);
        if (location_available) try row.tip.setTextContent(self.cx.allocator, value.command orelse "命令文本未知") else {
            const tooltip = try std.fmt.allocPrint(self.cx.allocator, "{s}\n\n原输出位置不在当前保留范围中，可在会话记录中回看。", .{value.command orelse "命令文本未知"});
            defer self.cx.allocator.free(tooltip);
            try row.tip.setTextContent(self.cx.allocator, tooltip);
        }
        var date: [48]u8 = undefined;
        const date_text = if (value.start_ms > 0) @import("history_styles.zig").dateLabel(&date, value.start_ms) else "时间未知";
        var elapsed: [40]u8 = undefined;
        const elapsed_text = try annotations.duration(&elapsed, terminal_node.commandElapsed(value));
        var code: [30]u8 = undefined;
        const code_text = if (value.exit_code) |exit| try std.fmt.bufPrint(&code, "{d}", .{exit}) else "—";
        var meta: [180]u8 = undefined;
        try row.meta.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&meta, "{s}{s} · {s} · {s}{s}", .{ date_text, if (value.ai_execution_id != null) " · AI" else "", code_text, elapsed_text, if (location_available) "" else " · 定位不可用" }));
    }
    fn makeRow(self: *View, host_node: *ui.Node) !Row {
        const tip = try ui.widgets.Tooltip(.{ .text = "", .open_delay_ms = 450, .position = .left, .width = @as(f32, 400), .wrap = .char, .font_size = 12, .background = self.colors.overlay, .text_color = self.colors.fg_1 }).mount(self.scope, self.cx);
        tip.wrapper.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .flex_shrink = 0 });
        const row = tip.trigger;
        row.setStyleInline(self.cx.allocator, S.row());
        row.meta.ownership.meta.test_id = "terminal.command-history.record";
        tip.content.meta.ownership.meta.test_id = "terminal.command-history.tooltip";
        const headline = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .row, .align_items = .start, .gap = 7, .min_width = 0 }, .{});
        const state = try ui.text(self.cx, "", S.text(12, 500, false));
        state.setStyleInline(self.cx.allocator, .{ .width = .{ .px = 12 }, .flex_shrink = 0 });
        try headline.appendChild(self.cx.allocator, state);
        var command_style = S.text(12, 400, false);
        command_style.use_monospace_font = true;
        command_style.wrap = .char;
        const command = try ui.text(self.cx, "", command_style);
        command.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .max_height = 54, .min_width = 0, .flex = 1, .overflow = .hidden });
        command.meta.ownership.meta.test_id = "terminal.command-history.command";
        try headline.appendChild(self.cx.allocator, command);
        const locate = try S.theme.icon(self.cx, ui.icons.get("chevron-right") orelse ui.icons.list_restart, "fg_2", .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
        try headline.appendChild(self.cx.allocator, locate);
        const meta = try ui.text(self.cx, "", S.text(10.5, 400, true));
        meta.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 18 }, .padding = .{ .left = 19 } });
        try row.appendChild(self.cx.allocator, headline);
        try row.appendChild(self.cx.allocator, meta);
        const action = try self.scope.createState(Action, .{ .view = self });
        _ = ui.clickable(row, self.cx.on(Action, action, Action.invoke));
        try host_node.appendChild(self.cx.allocator, tip.wrapper);
        const result: Row = .{ .root = tip.wrapper, .card = row, .state = state, .command = command, .meta = meta, .locate = locate, .tip = tip.content.children.items[0], .tip_open = tip.open, .action = action };
        try self.rows.append(self.cx.allocator, result);
        return result;
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        self.clearRecords();
        self.rows.deinit(self.cx.allocator);
        self.cx.allocator.destroy(self);
    }
};
