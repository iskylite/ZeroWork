//! Stable rows keep their child identity while a popover is being operated.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const projection = @import("../ai/child_projection.zig");
const Logo = @import("ai_child_logo.zig");
const S = @import("ai_children_styles.zig");
const Segmented = @import("segmented_control.zig");
/// V0.7 §14.2: Board filter actions (cx.on needs a named outer type).
const BoardFilterPick = struct {
    view: *View,
    fn toggleAsk(self: *BoardFilterPick) void {
        self.view.setBoardFilters(self.view.board_filter_member, !self.view.board_filter_ask_only);
    }
    fn resetMember(self: *BoardFilterPick) void {
        self.view.setBoardFilters(null, self.view.board_filter_ask_only);
    }
};
const BoardExpandPick = struct {
    view: *View,
    index: usize,
    fn toggle(self: *BoardExpandPick) void {
        self.view.toggleBoardExpand(self.index);
    }
};

/// V0.7 §14: page tab click handler (cx.on needs a named outer type).
const TabPick = struct {
    view: *View,
    page: Page,
    fn choose(self: *TabPick) void {
        self.view.selectPage(self.page);
    }
};
const Header = @import("ai_assistant_header.zig");
const id = @import("../host/identity.zig");
/// V0.9.8: panel pages converged to members + parent-child dynamic stream.
pub const Page = enum { members, board };

pub const Hooks = struct {
    context: *anyopaque,
    select: *const fn (*anyopaque, id.AgentId, u64) void,
    open_approval: ?*const fn (*anyopaque, id.AgentId) void = null,
    /// V0.7 §12.2: level-2 stall banner actions. urge_parent injects a
    /// user-attributed steer through the existing channel; stop_all stops
    /// every unsettled child of this parent.
    urge_parent: ?*const fn (*anyopaque, id.TaskId) void = null,
    stop_all: ?*const fn (*anyopaque, id.TaskId) void = null,
};
pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    hooks: Hooks,
    open: *ui.Signal(bool),
    root: *ui.Node,
    content: *ui.Node,
    scroll: ui.widgets.scroll_area.ScrollAreaResult,
    tabs: *ui.Node,
    viewport: ui.Size,
    board_scope: ?*ui.Scope = null,
    chrome: *ui.Node,
    painted_colors: theme.Colors,
    button: *ui.Node,
    badge: *ui.Node,
    running_badge: *ui.Node,
    heading_count: *ui.Node,
    heading_title: *ui.Node,
    stall_stop: *ui.Node = undefined,
    /// Level-2 stall banner node (hidden unless escalated).
    stall_banner: ?*ui.Node = null,
    stall_task: ?id.TaskId = null,
    /// Panel page tabs: members and dynamic stream appear with children or posts.
    page: Page = .members,
    tab_members: ?*ui.Node = null,
    tab_board: ?*ui.Node = null,
    tab_group: ?*Segmented.Group = null,
    board_list: ?*ui.Node = null,
    board_fingerprint: u64 = 0,
    empty_list: bool = true,
    /// V0.7 §14.2 Board filters: member (#seq), category, ask-only.
    board_filter_member: ?u32 = null,
    board_filter_ask_only: bool = false,
    board_expanded_index: ?usize = null,
    rows: std.ArrayList(*Row) = .empty,
    fingerprint: u64 = 0,
    a11y_label: [128]u8 = undefined,
    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, button: *ui.Node, hooks: Hooks) !*View {
        const open = try scope.createSignal(bool, false);
        const popup = try ui.widgets.Popover(.{ .open = open, .trigger = .manual, .anchor = .{ .node = button }, .position = .bottom_start, .offset = .{ .static = 6 }, .max_height = 440, .close_on_escape = true, .close_on_outside_click = true, .flip = true, .shift_main_axis = true, .viewport_padding = 8 }).mount(scope, cx);
        popup.wrapper.setStyleInline(cx.allocator, .{ .position = .absolute, .width = .{ .px = 0 }, .height = .{ .px = 0 } });
        popup.chrome.setStyleInline(cx.allocator, S.panelSized(cx.tokens, cx.viewport, true));
        popup.chrome.meta.ownership.meta.test_id = "ai.children.panel";
        const heading = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 32 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 4, .right = 4 }, .flex_shrink = 0 }, .{});
        heading.meta.ownership.meta.test_id = "ai.children.heading";
        const title = try ui.textStyled(cx, S.name, "子智能体");
        title.meta.ownership.meta.test_id = "ai.children.title";
        try heading.appendChild(cx.allocator, title);
        const heading_spacer = try ui.spacer(cx);
        try heading.appendChild(cx.allocator, heading_spacer);
        const heading_count = try ui.textStyled(cx, S.secondary, "");
        try heading.appendChild(cx.allocator, heading_count);
        try popup.content.appendChild(cx.allocator, heading);
        const banner_placeholder = try ui.box(cx, .{}, .{});
        banner_placeholder.setDisplay(.none);
        banner_placeholder.meta.ownership.meta.test_id = "ai.children.stall";
        try popup.content.appendChild(cx.allocator, banner_placeholder);
        const tab_row = try ui.box(cx, .{ .width = .{ .fit = .{} }, .height = .{ .px = 32 }, .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 }, .{});
        tab_row.meta.ownership.meta.test_id = "ai.children.tabs";
        try heading.insertChildBefore(cx.allocator, tab_row, heading_spacer);

        const scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical }).mount(popup.scope, cx);
        @import("ai_card_scroll.zig").containVertical(scroll);
        scroll.container.setStyleInline(cx.allocator, S.panelBody(cx.viewport, false, false));
        scroll.container.meta.ownership.meta.test_id = "ai.children.viewport";
        scroll.content.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column });
        try popup.content.appendChild(cx.allocator, scroll.container);

        const members = try ui.box(cx, S.page(4), .{});
        members.meta.ownership.meta.test_id = "ai.children.list";
        try scroll.content.appendChild(cx.allocator, members);
        const board = try ui.box(cx, S.page(6), .{});
        board.meta.ownership.meta.test_id = "ai.children.board";
        try scroll.content.appendChild(cx.allocator, board);

        const running_badge = try Header.mountDotBadge(cx, button, "ai.children.running");
        const badge = try Header.mountCountBadge(cx, button, "ai.children.count");
        badge.setTextColor(theme.current().danger_ink);
        const self = try scope.createState(View, .{ .cx = cx, .scope = popup.scope, .hooks = hooks, .open = open, .root = popup.wrapper, .content = members, .scroll = scroll, .tabs = tab_row, .viewport = cx.viewport, .chrome = popup.chrome, .painted_colors = theme.current(), .button = button, .badge = badge, .running_badge = running_badge, .heading_count = heading_count, .heading_title = title, .stall_banner = banner_placeholder, .board_list = board });
        // V0.7 §12.2/§14.4: level-2 stall banner. Hidden until the host
        // escalates; carries the 催父/停全部 one-click actions.
        const warning = try ui.iconTint(cx, ui.icons.get("timer").?, theme.current().warn, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
        try banner_placeholder.appendChild(cx.allocator, warning);
        try banner_placeholder.appendChild(cx.allocator, try ui.textStyled(cx, S.secondary, "进度停滞"));
        try banner_placeholder.appendChild(cx.allocator, try ui.spacer(cx));
        const urge = try ui.widgets.Button(.{ .label = "提醒", .a11y_label = "提醒协调者", .variant = .secondary, .on_click = cx.on(View, self, urgeParent) }).mount(popup.scope, cx);
        urge.meta.ownership.meta.test_id = "ai.children.stall.urge";
        try banner_placeholder.appendChild(cx.allocator, urge);
        const stop = try ui.widgets.Button(.{ .label = "停止子任务", .a11y_label = "停止本任务的子任务", .variant = .ghost, .on_click = cx.on(View, self, stopAll) }).mount(popup.scope, cx);
        stop.meta.ownership.meta.test_id = "ai.children.stall.stop";
        self.stall_stop = stop;
        try banner_placeholder.appendChild(cx.allocator, stop);
        banner_placeholder.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = 34 }, .direction = .row, .align_items = .center, .gap = 6, .padding = .{ .left = 8, .right = 4 }, .background = theme.popupAction(), .border = .{ .radius = 8 }, .flex_shrink = 0 });
        // V0.9.8: page tabs (members + dynamic stream appear with children or posts).
        const tab_group = try Segmented.mount(cx, popup.scope, .{ .height = 28, .inset = 2, .gap = 2, .radius = 8, .font_size = 12, .padding_x = 10, .role = .tab }, &.{ "成员", "动态" }, &.{ "ai.children.tab.members", "ai.children.tab.board" }, &.{ cx.on(TabPick, try View.tabState(popup.scope, self, .members), TabPick.choose), cx.on(TabPick, try View.tabState(popup.scope, self, .board), TabPick.choose) });
        self.tab_group = tab_group;
        self.tab_members = tab_group.segments[0].node;
        self.tab_board = tab_group.segments[1].node;
        try tab_row.appendChild(cx.allocator, tab_group.groove);
        self.setPagesAvailable(0, false);
        self.applyPageVisibility();
        try scope.onCleanup(View, self, cleanup);
        _ = ui.clickable(button, cx.on(View, self, toggle));
        return self;
    }
    fn cleanup(self: *View) void {
        self.rows.deinit(self.cx.allocator);
    }
    fn toggle(self: *View) void {
        self.open.set(!self.open.peek());
        self.fingerprint = 0;
        self.cx.requestRedraw();
    }
    fn applyPanelWidth(self: *View) void {
        const compact = self.empty_list and self.tabs.style.display == .none and self.stall_task == null and self.page == .members;
        self.chrome.setStyleInline(self.cx.allocator, S.panelSized(self.cx.tokens, self.viewport, compact));
    }
    /// V0.7 §12.2/§14.4: show or clear the level-2 stall banner.
    pub fn setStallTask(self: *View, task: ?id.TaskId) void {
        const banner = self.stall_banner orelse return;
        const previous = self.stall_task;
        self.stall_task = task;
        if ((previous == null) == (task == null)) return;
        banner.setDisplay(if (task != null) .flex else .none);
        self.scroll.container.setStyleInline(self.cx.allocator, S.panelBody(self.viewport, task != null, false));
        self.applyPanelWidth();
    }
    fn tabState(tab_scope: *ui.Scope, view: *View, page: Page) !*TabPick {
        return tab_scope.createState(TabPick, .{ .view = view, .page = page });
    }

    fn selectPage(self: *View, page: Page) void {
        if (self.page == page) return;
        self.page = page;
        self.applyPageVisibility();
        ui.widgets.scroll_area.setScrollY(self.scroll.state, self.scroll.content, 0);
        self.cx.requestRedraw();
    }

    pub fn setPagesAvailable(self: *View, children: usize, has_posts: bool) void {
        const board = children != 0 or has_posts;
        self.tabs.setDisplay(if (board) .flex else .none);
        self.heading_title.setDisplay(if (board) .none else .flex);
        if (self.tab_board) |tab| tab.setDisplay(if (board) .flex else .none);
        if (self.page == .board and !board) self.selectPage(.members);
        self.applyPanelWidth();
    }

    fn applyPageVisibility(self: *View) void {
        self.content.setDisplay(if (self.page == .members) .flex else .none);
        if (self.board_list) |node| node.setDisplay(if (self.page == .board) .flex else .none);
        self.scroll.container.setStyleInline(self.cx.allocator, S.panelBody(self.viewport, self.stall_task != null, false));
        if (self.tab_group) |group| group.paint(@backingInt(self.page));
    }

    /// V0.9.8 Board: render the parent-child dynamic stream (from/#to +
    /// category + folded text). Read-only; delivery watermarks stay owned by
    /// the model/panel levels separately.
    pub fn updateBoard(self: *View, rows: []const projection.BoardRow) !void {
        const list = self.board_list orelse return;
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, rows.len != 0);
        std.hash.autoHash(&hash, self.board_filter_member);
        std.hash.autoHash(&hash, self.board_filter_ask_only);
        std.hash.autoHash(&hash, self.board_expanded_index);
        for (rows) |row| {
            // §14.2 filters: by member, by category, ask-only.
            if (self.board_filter_member) |member| if (member != row.origin) continue;
            if (self.board_filter_ask_only and std.mem.eql(u8, row.category, "ask") == false and !std.mem.eql(u8, row.category, "answer")) continue;
            std.hash.autoHash(&hash, row.origin);
            hash.update(row.kind);
            hash.update(row.category);
            hash.update(row.to);
            hash.update(row.text);
        }
        const stamp = hash.final();
        if (stamp == self.board_fingerprint) return;
        self.board_fingerprint = stamp;
        if (self.board_scope) |old| old.dispose();
        self.board_scope = try self.scope.childScope();
        var index = list.children.items.len;
        while (index != 0) {
            index -= 1;
            const child = list.children.items[index];
            self.cx.detachChild(list, child);
            self.cx.destroyDetached(child);
        }
        var shown: usize = 0;
        for (rows, 0..) |row, row_index| {
            if (self.board_filter_member) |member| if (member != row.origin) continue;
            if (self.board_filter_ask_only and !std.mem.eql(u8, row.category, "ask") and !std.mem.eql(u8, row.category, "answer")) continue;
            shown += 1;
            var label: [96]u8 = undefined;
            const head = try std.fmt.bufPrint(&label, "从 #{d} → {s} · {s}", .{ row.origin, row.to, row.category });
            const wrap = try ui.box(self.cx, .{ .width = .fill(), .direction = .column, .gap = 2, .flex_shrink = 0 }, .{});
            try wrap.appendChild(self.cx.allocator, try ui.textStyled(self.cx, S.secondary, head));
            const expanded = self.board_expanded_index == row_index;
            if (!expanded and row.text.len > 160) {
                const cut = utf8PrefixLen(row.text, 160);
                var preview: [168]u8 = undefined;
                const body = try std.fmt.bufPrint(&preview, "{s}…", .{row.text[0..cut]});
                try wrap.appendChild(self.cx.allocator, try ui.textStyled(self.cx, S.name, body));
                const pick = try self.board_scope.?.createState(BoardExpandPick, .{ .view = self, .index = row_index });
                const more = try ui.widgets.Button(.{ .label = "展开全文", .variant = .ghost, .on_click = self.cx.on(BoardExpandPick, pick, BoardExpandPick.toggle) }).mount(self.board_scope.?, self.cx);
                try wrap.appendChild(self.cx.allocator, more);
            } else {
                try wrap.appendChild(self.cx.allocator, try ui.textStyled(self.cx, S.name, row.text));
                if (expanded and row.text.len > 160) {
                    const pick = try self.board_scope.?.createState(BoardExpandPick, .{ .view = self, .index = row_index });
                    const less = try ui.widgets.Button(.{ .label = "收起", .variant = .ghost, .on_click = self.cx.on(BoardExpandPick, pick, BoardExpandPick.toggle) }).mount(self.board_scope.?, self.cx);
                    try wrap.appendChild(self.cx.allocator, less);
                }
            }
            try list.appendChild(self.cx.allocator, wrap);
        }
        if (shown == 0) try list.appendChild(self.cx.allocator, try ui.textStyled(self.cx, S.secondary, if (rows.len == 0) "暂无留言" else "暂无匹配留言"));
        if (rows.len != 0) try self.mountBoardFilter(list);
    }
    /// §14.2: the filter row (仅看 ask toggle + member reset) rides the top
    /// of the Board page. Mounted dynamically after each rebuild.
    fn mountBoardFilter(self: *View, list: *ui.Node) !void {
        const scope = self.board_scope.?;
        const state = try scope.createState(BoardFilterPick, .{ .view = self });
        const row = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .top = 4, .bottom = 4 }, .flex_shrink = 0 }, .{});
        row.meta.ownership.meta.test_id = "ai.children.board.filters";
        const ask = try ui.widgets.Button(.{ .label = if (self.board_filter_ask_only) "✓ 仅看提问与回复" else "仅看提问与回复", .variant = .ghost, .on_click = self.cx.on(BoardFilterPick, state, BoardFilterPick.toggleAsk) }).mount(scope, self.cx);
        ask.meta.ownership.meta.test_id = "ai.children.board.filter.ask";
        try row.appendChild(self.cx.allocator, ask);
        if (self.board_filter_member != null) {
            const reset = try ui.widgets.Button(.{ .label = "清除成员筛选", .variant = .ghost, .on_click = self.cx.on(BoardFilterPick, state, BoardFilterPick.resetMember) }).mount(scope, self.cx);
            reset.meta.ownership.meta.test_id = "ai.children.board.filter.reset";
            try row.appendChild(self.cx.allocator, reset);
        }
        if (list.children.items.len != 0) try list.insertChildBefore(self.cx.allocator, row, list.children.items[0]) else try list.appendChild(self.cx.allocator, row);
    }
    /// §14.2: set Board filters (member #seq or null for all; ask-only).
    pub fn setBoardFilters(self: *View, member: ?u32, ask_only: bool) void {
        self.board_filter_member = member;
        self.board_filter_ask_only = ask_only;
        self.board_fingerprint = 0;
        self.cx.requestRedraw();
    }
    fn toggleBoardExpand(self: *View, index: usize) void {
        self.board_expanded_index = if (self.board_expanded_index == index) null else index;
        self.board_fingerprint = 0;
        self.cx.requestRedraw();
    }
    fn utf8PrefixLen(text: []const u8, limit: usize) usize {
        var cut = @min(text.len, limit);
        while (cut > 0 and cut < text.len and (text[cut] & 0xc0) == 0x80) cut -= 1;
        return cut;
    }
    fn formatTokens(buf: []u8, count: u64) []const u8 {
        if (count >= 1_000_000) return std.fmt.bufPrint(buf, "{d:.1}M", .{@as(f64, @floatFromInt(count)) / 1_000_000.0}) catch "1M+";
        if (count >= 1_000) return std.fmt.bufPrint(buf, "{d:.1}K", .{@as(f64, @floatFromInt(count)) / 1_000.0}) catch "1K+";
        return std.fmt.bufPrint(buf, "{d}", .{count}) catch "0";
    }
    fn urgeParent(self: *View) void {
        if (self.hooks.urge_parent) |urge| urge(self.hooks.context, self.stall_task orelse return);
    }
    fn stopAll(self: *View) void {
        if (self.hooks.stop_all) |stop| stop(self.hooks.context, self.stall_task orelse return);
    }
    pub fn update(self: *View, entries: []const projection.Entry) !void {
        return self.updateWithCount(entries, null);
    }
    /// Historical lists may show another parent's children. The header badge
    /// continues to describe only the currently displayed main conversation.
    pub fn updateWithCount(self: *View, entries: []const projection.Entry, running_count: ?usize) !void {
        const viewport_changed = !std.meta.eql(self.viewport, self.cx.viewport);
        const theme_changed = !std.meta.eql(self.painted_colors, theme.current());
        const empty_changed = (entries.len == 0) != self.empty_list;
        self.empty_list = entries.len == 0;
        if (viewport_changed) {
            self.viewport = self.cx.viewport;
            self.scroll.container.setStyleInline(self.cx.allocator, S.panelBody(self.viewport, self.stall_task != null, false));
        }
        if (theme_changed) {
            self.painted_colors = theme.current();
            self.applyPageVisibility();
            Header.repaintCountBadge(self.cx, self.badge);
            self.badge.setTextColor(theme.current().danger_ink);
            for (self.rows.items) |row| row.repaint();
        }
        if (viewport_changed or theme_changed or empty_changed) self.applyPanelWidth();
        var count: usize = 0;
        var active_count: usize = 0;
        var hash = std.hash.Wyhash.init(0);
        for (entries) |entry| {
            count += @intFromBool(entry.running or entry.waiting_user);
            active_count += @intFromBool(entry.active or entry.waiting_user);
            std.hash.autoHash(&hash, .{ entry.agent, entry.revision, entry.group, entry.running, entry.awaiting_approval, entry.reusable, entry.changed_at_ms });
            hash.update(entry.name);
            hash.update(entry.status);
            hash.update(entry.summary);
        }
        var waiting_approval: usize = 0;
        for (entries) |entry| waiting_approval += @intFromBool(entry.awaiting_approval);
        count = running_count orelse count;
        var count_buffer: [64]u8 = undefined;
        const count_label = if (waiting_approval != 0)
            try std.fmt.bufPrint(&count_buffer, "{d} 待审批", .{waiting_approval})
        else if (count != 0)
            try std.fmt.bufPrint(&count_buffer, "{d} 运行中", .{count})
        else
            "";
        self.heading_count.setDisplay(if (count_label.len == 0) .none else .flex);
        const stoppable = for (entries) |entry| {
            if (entry.active or entry.running) break true;
        } else false;
        self.stall_stop.setDisplay(if (stoppable) .flex else .none);
        if (!sameText(self.heading_count, count_label)) try self.heading_count.setTextContent(self.cx.allocator, count_label);
        const label = try std.fmt.bufPrint(&self.a11y_label, "子智能体，{d} 个运行中，{d} 个待审批", .{ count, waiting_approval });
        if (self.button.behavior.interaction.a11y) |*a11y| a11y.label = label;
        try Header.updateCountBadge(self.cx, self.badge, waiting_approval);
        // The approval number keeps priority over the ambient running dot.
        Header.updateDotBadge(self.cx, self.running_badge, waiting_approval == 0 and active_count != 0);
        if (!self.open.peek()) {
            self.fingerprint = 0;
            var index = self.rows.items.len;
            while (index != 0) {
                index -= 1;
                const row = self.rows.items[index];
                if (row.node.style.display != .none) continue;
                self.cx.detachChild(self.content, row.node);
                self.cx.destroyDetached(row.node);
                _ = self.rows.orderedRemove(index);
                row.scope.dispose();
            }
            return;
        }
        const stamp = hash.final();
        if (stamp == self.fingerprint) return;
        if (self.cx.pressed_node) |pressed| {
            if (pressed.isDescendantOf(self.content)) {
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                return;
            }
        }
        var same_order = self.fingerprint != 0;
        var index: usize = 0;
        if (same_order) for (self.content.children.items) |node| {
            if (node.style.display == .none) continue;
            const row = for (self.rows.items) |row| {
                if (row.node == node) break row;
            } else continue;
            if (index >= entries.len or !row.agent.eql(entries[index].agent) or row.group != entries[index].group) {
                same_order = false;
                break;
            }
            index += 1;
        };
        if (same_order and index == entries.len) {
            for (entries) |entry| try self.rowFor(entry.agent).?.update(entry);
            self.fingerprint = stamp;
            return;
        }
        for (self.rows.items) |row| {
            if (row.node.parent != null) self.cx.detachChild(self.content, row.node);
            row.node.setDisplay(.none);
        }
        while (self.content.children.items.len != 0) {
            const node = self.content.children.items[0];
            self.cx.detachChild(self.content, node);
            self.cx.destroyDetached(node);
        }
        if (entries.len == 0) {
            const empty_note = try ui.textStyled(self.cx, S.secondary, "暂无子智能体");
            empty_note.setStyleInline(self.cx.allocator, .{ .padding = .{ .left = 4, .right = 4 } });
            try self.content.appendChild(self.cx.allocator, empty_note);
        }
        const grouped = entries.len > 1 and entries[0].group != entries[entries.len - 1].group;
        var group: ?projection.Group = null;
        for (entries) |entry| {
            if (grouped and group != entry.group and entry.group != .approval) {
                const header = try ui.textStyled(self.cx, S.secondary, switch (entry.group) {
                    .approval => "待审批",
                    .attention => "待处理",
                    .active => "进行中",
                    .recent => "最近结束",
                });
                header.setStyleInline(self.cx.allocator, .{ .padding = .{ .left = 52, .right = 8, .top = 8, .bottom = 4 }, .flex_shrink = 0 });
                try self.content.appendChild(self.cx.allocator, header);
                group = entry.group;
            }
            if (self.rowFor(entry.agent)) |row| {
                row.group = entry.group;
                row.node.setDisplay(.flex);
                try self.content.appendChild(self.cx.allocator, row.node);
                try row.update(entry);
                continue;
            }
            const scope = try self.scope.childScope();
            errdefer scope.dispose();
            const row = try scope.createState(Row, .{ .view = self, .agent = entry.agent, .revision = entry.revision, .group = entry.group, .scope = scope, .node = undefined, .name = undefined, .detail = undefined, .status = undefined, .spinner = undefined, .spinner_color = try scope.createSignal(?ui.Color, theme.current().accent) });
            row.style = try scope.createSignal(ui.BoxStyle, S.childRow(false));
            row.hover = try scope.createSignal(?ui.BoxStyle, .{ .background = theme.states().hover });
            const node = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = entry.name, .base_style = row.style, .hover_style = row.hover, .on_click = self.cx.on(Row, row, Row.select) }).mount(scope, self.cx);
            for (node.children.items) |slot| slot.setDisplay(.none);
            row.node = node;
            node.meta.ownership.meta.test_id = try std.fmt.bufPrint(&row.test_id, "ai.child.{s}", .{std.fmt.bytesToHex(entry.agent.bytes, .lower)});
            row.logo = try Logo.mount(self.cx, entry.agent);
            try node.appendChild(self.cx.allocator, row.logo);
            const copy = try ui.box(self.cx, .{ .width = .fill(), .flex = 1, .min_width = 0, .direction = .column, .gap = 3 }, .{});
            row.name = try ui.textStyled(self.cx, S.name, "");
            row.name.meta.ownership.meta.test_id = "ai.child.row.name";
            row.name.setStyleInline(self.cx.allocator, .{ .width = .fill(), .min_width = 0, .overflow_hidden = true });
            row.detail = try ui.textStyled(self.cx, S.secondary, "");
            row.detail.meta.ownership.meta.test_id = "ai.child.row.detail";
            row.detail.setStyleInline(self.cx.allocator, .{ .width = .fill(), .min_width = 0, .overflow_hidden = true });
            row.status_text = try scope.createText(entry.status, .{});
            const status_tip = try ui.widgets.Tooltip(.{ .text = row.status_text, .width = 132 }).mount(scope, self.cx);
            status_tip.wrapper.meta.ownership.meta.test_id = "ai.child.row.status";
            status_tip.wrapper.setStyleInline(self.cx.allocator, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .flex_shrink = 0 });
            status_tip.trigger.setStyleInline(self.cx.allocator, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .align_items = .center, .justify = .center, .flex_shrink = 0 });
            row.status = try ui.iconTint(self.cx, ui.icons.circle, theme.current().fg_2, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
            row.status.meta.ownership.meta.test_id = "ai.child.status.icon";
            try status_tip.trigger.appendChild(self.cx.allocator, row.status);
            row.spinner = try ui.widgets.Spinner(.{ .size = 16, .stroke_width = 1.5, .color = row.spinner_color }).mount(scope, self.cx);
            row.spinner.meta.ownership.meta.test_id = "ai.child.status.spinner";
            row.spinner.behavior.interaction.a11y = .{ .hidden = true };
            try status_tip.trigger.appendChild(self.cx.allocator, row.spinner);
            try copy.appendChild(self.cx.allocator, row.name);
            try copy.appendChild(self.cx.allocator, row.detail);
            try node.appendChild(self.cx.allocator, copy);
            try node.appendChild(self.cx.allocator, status_tip.wrapper);
            try self.content.appendChild(self.cx.allocator, node);
            try row.update(entry);
            try self.rows.append(self.cx.allocator, row);
        }
        // Keep retired rows until the popover closes so a retained pointer
        // cannot turn into a different member during the current interaction.
        for (self.rows.items) |row| if (row.node.parent == null) try self.content.appendChild(self.cx.allocator, row.node);
        self.fingerprint = stamp;
    }
    fn rowFor(self: *View, agent: id.AgentId) ?*Row {
        for (self.rows.items) |row| if (row.agent.eql(agent)) return row;
        return null;
    }
    fn sameText(node: *ui.Node, value: []const u8) bool {
        return if (node.getText()) |text| std.mem.eql(u8, text.content, value) else false;
    }
    const Row = struct {
        view: *View,
        agent: id.AgentId,
        revision: u64,
        group: projection.Group,
        scope: *ui.Scope,
        approval: bool = false,
        test_id: [48]u8 = undefined,
        a11y_label: [384]u8 = undefined,
        display_name: [64]u8 = undefined,
        node: *ui.Node,
        style: *ui.Signal(ui.BoxStyle) = undefined,
        hover: *ui.Signal(?ui.BoxStyle) = undefined,
        logo: *ui.Node = undefined,
        status_text: *ui.Signal([]const u8) = undefined,
        visual: Visual = .complete,
        name: *ui.Node,
        detail: *ui.Node,
        status: *ui.Node,
        spinner: *ui.Node,
        spinner_color: *ui.Signal(?ui.Color),
        fn update(self: *Row, entry: projection.Entry) !void {
            self.revision = entry.revision;
            self.approval = entry.awaiting_approval;
            const status = if (self.approval) "在主对话审批" else entry.status;
            // V0.7 §2.1: rows show the host display name "#N label".
            const display = if (entry.seq != 0)
                if (entry.name.len != 0)
                    try std.fmt.bufPrint(&self.display_name, "#{d} {s}", .{ entry.seq, entry.name })
                else
                    try std.fmt.bufPrint(&self.display_name, "#{d}", .{entry.seq})
            else
                entry.name;
            if (!View.sameText(self.name, display)) try self.name.setTextContent(self.view.cx.allocator, display);
            if (self.node.behavior.interaction.a11y) |*a11y| a11y.label = try std.fmt.bufPrint(&self.a11y_label, "{s}，{s}", .{ display, status });
            self.status_text.set(status);
            self.visual = if (self.approval) .approval else if (entry.running) .running else if (std.mem.eql(u8, entry.status, "失败")) .failed else if (entry.group == .attention) .attention else if (entry.group == .active) .waiting else if (std.mem.eql(u8, entry.status, "已停止")) .stopped else .complete;
            self.repaint();
            var buf: [256]u8 = undefined;
            const seconds: i64 = if (entry.changed_at_ms > 0) @max(0, @divTrunc(@import("../platform/realtime.zig").milliseconds(undefined) - entry.changed_at_ms, 1000)) else 0;
            var summary_len = @min(entry.summary.len, 100);
            while (summary_len != 0 and summary_len < entry.summary.len and entry.summary[summary_len] & 0xc0 == 0x80) summary_len -= 1;
            var tok_buf: [24]u8 = undefined;
            const tok_text = View.formatTokens(&tok_buf, entry.tokens);
            // V0.7 §3.8: usage facts as established facts (no ledger).
            const detail = if (self.approval) status else if (entry.requests != 0)
                try std.fmt.bufPrint(&buf, "{s}{s} · {d} 次请求 · {s} tokens · {d} 秒前", .{ if (entry.summary.len != 0) entry.summary[0..summary_len] else entry.status, if (entry.reusable) " · 可复用" else "", entry.requests, tok_text, seconds })
            else
                try std.fmt.bufPrint(&buf, "{s}{s} · {d} 秒前", .{ if (entry.summary.len != 0) entry.summary[0..summary_len] else entry.status, if (entry.reusable) " · 可复用" else "", seconds });
            if (!View.sameText(self.detail, detail)) try self.detail.setTextContent(self.view.cx.allocator, detail);
        }
        const Visual = enum { running, waiting, approval, attention, failed, stopped, complete };
        fn repaint(self: *Row) void {
            Logo.repaint(self.logo, self.agent);
            self.style.set(S.childRow(self.approval));
            const colors = theme.current();
            const running = self.visual == .running;
            self.spinner.setDisplay(if (running) .flex else .none);
            self.status.setDisplay(if (running) .none else .flex);
            if (running) {
                self.spinner_color.set(colors.accent);
                return;
            }
            const asset = ui.icons.get(switch (self.visual) {
                .running => unreachable,
                .waiting => "clock-3",
                .approval => "shield",
                .attention => "circle-help",
                .failed => "circle-alert",
                .stopped => "circle-stop",
                .complete => "circle-check",
            }).?;
            const tint = switch (self.visual) {
                .running => unreachable,
                .waiting => colors.accent,
                .approval, .attention => colors.warn,
                .failed => colors.danger,
                .stopped => colors.fg_2,
                .complete => colors.ok,
            };
            self.status.setIcon(.{ .icon_id = asset.icon_id.?, .rep = asset.pickRep(16).?, .tint = tint });
        }
        fn select(self: *Row) void {
            self.view.open.set(false);
            if (self.approval) {
                if (self.view.hooks.open_approval) |open_approval| open_approval(self.view.hooks.context, self.agent);
            } else self.view.hooks.select(self.view.hooks.context, self.agent, self.revision);
        }
    };
};
