//! Session list and one frozen-identity close confirmation. Host applies actions next frame.
const ui = @import("ui");
const std = @import("std");
const S = @import("ai_sessions_styles.zig");
const T = @import("app_theme.zig");
const RowView = @import("ai_session_row.zig");
const Header = @import("ai_assistant_header.zig");
const SessionTime = @import("ai_session_time.zig");
pub const Action = RowView.Action;
pub const Entry = RowView.Entry;
pub const Hooks = RowView.Hooks;
pub const Filter = enum { all, bound, unbound };
const FilterChoice = struct {
    view: *View,
    filter: Filter,
    fn select(self: *FilterChoice) void {
        if (self.view.filter == self.filter) return;
        self.view.filter = self.filter;
        self.view.updateFilterStyles();
        self.view.rebuildList() catch {};
        self.view.cx.requestRedraw();
    }
};
pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    hooks: Hooks,
    overlay_owner: ?*ui.Node,
    open: *ui.Signal(bool),
    confirmation: *ui.Signal(bool),
    highlighted: *ui.Signal(u64),
    header_chrome: *ui.Node,
    count_text: *ui.Node,
    count_buf: [24]u8 = undefined,
    query: *ui.Signal([]const u8),
    search_input: ?ui.widgets.input.InputResult = null,
    filter: Filter = .all,
    filter_buttons: [3]?*ui.Node = .{ null, null, null },
    entries_arena: ?std.heap.ArenaAllocator = null,
    all_entries: []const Entry = &.{},
    content: *ui.Node,
    root: *ui.Node,
    surface: *ui.Node,
    chrome: *ui.Node,
    painted_colors: T.Colors,
    button: *ui.Node,
    badge: *ui.Node,
    a11y_label: [96]u8 = undefined,
    scroll: ui.widgets.ScrollAreaResult,
    rows: ?*ui.Scope = null,
    pending: ?u64 = null,
    desired_height: f32 = 0,
    detail: *ui.Node,
    dialog: *ui.Node,
    title_icon: *ui.Node = undefined,
    control_styles: [2]*ui.Signal(ui.BoxStyle),
    confirmation_title: *ui.Node = undefined,
    accept_label: *ui.Signal([]const u8) = undefined,
    accept_disabled: *ui.Signal(bool) = undefined,
    confirmation_operation: ?u64 = null,
    history_open: *ui.Signal(bool) = undefined,
    history_dialog: *ui.Node = undefined,
    history_title: *ui.Node = undefined,
    history_status: *ui.Node = undefined,
    history_body: *ui.Node = undefined,
    history_scroll: *ui.Node = undefined,
    history_actions: *ui.Node = undefined,
    history_scope: ?*ui.Scope = null,
    history_entry: ?u64 = null,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, anchor: *ui.Node, hooks: Hooks) !*View {
        return mountAt(cx, scope, anchor, null, hooks);
    }

    pub fn mountOwned(cx: *ui.Cx, scope: *ui.Scope, anchor: *ui.Node, owner: *ui.Node, hooks: Hooks) !*View {
        return mountAt(cx, scope, anchor, owner, hooks);
    }

    fn mountAt(cx: *ui.Cx, scope: *ui.Scope, anchor: *ui.Node, overlay_owner: ?*ui.Node, hooks: Hooks) !*View {
        const open = try scope.createSignal(bool, false);
        const confirmation = try scope.createSignal(bool, false);
        const query = try scope.createText("", .{});
        const max_popup_height: f32 = if (hooks.act != null) 420 else 220;
        const popup = try ui.widgets.Popover(.{ .open = open, .trigger = .manual, .anchor = .{ .node = anchor }, .position = .bottom_start, .offset = .{ .static = 6 }, .width = 440, .max_height = max_popup_height, .close_on_escape = true, .close_on_outside_click = true, .constrain_width_to_viewport = true, .flip = true, .shift_main_axis = true, .viewport_padding = 8 }).mount(scope, cx);
        popup.wrapper.setStyleInline(cx.allocator, .{ .position = .absolute, .width = .{ .px = 0 }, .height = .{ .px = 0 }, .flex_shrink = 0 });
        popup.chrome.setStyleInline(cx.allocator, S.popover());
        popup.content.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column, .padding = .{}, .gap = 0 });
        const header_chrome = try ui.box(cx, S.headerChrome(), .{});
        const heading = try ui.box(cx, S.heading(), .{});
        heading.meta.ownership.meta.test_id = "ai.sessions.heading";
        try heading.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.get("messages-square").?, T.current().fg_2, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
        var heading_style = S.text(true);
        heading_style.font_weight = 600;
        heading_style.font_size = 11.5;
        heading_style.line_height = 16.0 / 11.5;
        try heading.appendChild(cx.allocator, try ui.text(cx, "会话", heading_style));
        const count_text = try ui.text(cx, "", .{ .font_size = 10.5, .line_height = 14.0 / 10.5, .color = T.current().fg_3 });
        count_text.meta.ownership.meta.test_id = "ai.sessions.total";
        try heading.appendChild(cx.allocator, count_text);
        try heading.appendChild(cx.allocator, try ui.spacer(cx));
        try header_chrome.appendChild(cx.allocator, heading);
        try popup.content.appendChild(cx.allocator, header_chrome);
        const scroll_height: f32 = if (hooks.act != null) 300 else 160;
        const scroll = try ui.widgets.ScrollArea(.{ .height = scroll_height, .direction = .vertical, .rubber_band_y = false }).mount(popup.scope, cx);
        scroll.container.setStyleInline(cx.allocator, S.listSurface());
        scroll.content.setStyleInline(cx.allocator, S.menu());
        scroll.container.meta.ownership.meta.test_id = "ai.sessions.menu";
        try popup.content.appendChild(cx.allocator, scroll.container);
        const badge = try Header.mountCountBadge(cx, anchor, "ai.sessions.count");
        const self = try scope.createState(View, .{ .cx = cx, .scope = popup.scope, .hooks = hooks, .overlay_owner = overlay_owner, .open = open, .confirmation = confirmation, .highlighted = try scope.createSignal(u64, 0), .header_chrome = header_chrome, .count_text = count_text, .query = query, .content = scroll.content, .root = popup.wrapper, .surface = scroll.container, .chrome = popup.chrome, .painted_colors = T.current(), .button = anchor, .badge = badge, .scroll = scroll, .detail = undefined, .dialog = undefined, .control_styles = .{ try scope.createSignal(ui.BoxStyle, S.control(false)), try scope.createSignal(ui.BoxStyle, S.control(true)) } });
        const close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = 14, .a11y_label = "关闭 AI 会话列表", .base_style = @as(ui.BoxStyle, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .padding = .{} }), .on_click = cx.on(View, self, closeMenu) }).mount(popup.scope, cx);
        close.meta.ownership.meta.test_id = "ai.sessions.close";
        try heading.appendChild(cx.allocator, close);
        _ = try @import("control_hint.zig").attach(cx, popup.scope, close, "关闭 AI 会话列表（Esc）", .{});
        if (hooks.act != null) {
            const search = try ui.widgets.Input(.{ .value = query, .leading_icon_asset = ui.icons.search, .placeholder = "搜索会话或环境…", .on_change = cx.on(View, self, queryChanged) }).mountResult(popup.scope, cx);
            search.node.setStyleInline(cx.allocator, S.searchBox());
            search.input_container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = 28 }, .border = .{ .radius = 8, .width = 1, .color = T.current().border }, .background = T.current().surface_1 });
            search.state.tokens = cx.tokens;
            search.state.dirty = true;
            search.node.meta.ownership.meta.test_id = "ai.sessions.search";
            self.search_input = search;
            try header_chrome.appendChild(cx.allocator, search.node);

            const filter_row = try ui.box(cx, S.filterRow(), .{});
            const specs = [_]struct { filter: Filter, label: []const u8, id: []const u8 }{
                .{ .filter = .all, .label = "全部", .id = "ai.sessions.filter.all" },
                .{ .filter = .bound, .label = "已绑定", .id = "ai.sessions.filter.bound" },
                .{ .filter = .unbound, .label = "未绑定", .id = "ai.sessions.filter.unbound" },
            };
            for (specs, 0..) |spec, i| {
                const choice = try popup.scope.createState(FilterChoice, .{ .view = self, .filter = spec.filter });
                const pill = try ui.widgets.Button(.{ .label = spec.label, .variant = .ghost, .base_style = S.filterPill(spec.filter == .all), .on_click = cx.on(FilterChoice, choice, FilterChoice.select) }).mount(popup.scope, cx);
                pill.meta.ownership.meta.test_id = spec.id;
                self.filter_buttons[i] = pill;
                try filter_row.appendChild(cx.allocator, pill);
            }
            try filter_row.appendChild(cx.allocator, try ui.spacer(cx));
            try filter_row.appendChild(cx.allocator, try ui.text(cx, "按最后活跃排序", .{ .font_size = 10, .line_height = 14.0 / 10.0, .color = T.current().fg_3 }));
            try header_chrome.appendChild(cx.allocator, filter_row);
        }
        try scope.createEffect(.{ .view = self, .query = query }, struct {
            fn apply(ctx: anytype) void {
                _ = ctx.query.get();
                if (!ctx.view.open.peek()) return;
                ctx.view.rebuildList() catch {};
                ctx.view.cx.requestRedraw();
            }
        }.apply);
        const modal = try ui.widgets.Modal(.{ .managed_focus = overlay_owner == null, .open = confirmation, .width = 320, .max_height = 220, .background = T.current().overlay }).mount(scope, cx);
        if (overlay_owner) |owner| {
            _ = try @import("scoped_modal.zig").bind(cx, scope, modal, .{ .owner = .{ .node = owner } });
        } else if (!modal.portaled) if (cx.root) |root| try root.appendChild(cx.allocator, modal.overlay);
        self.dialog = modal.dialog;
        modal.dialog.setStyleInline(cx.allocator, S.dialog());
        modal.dialog.meta.ownership.meta.test_id = "ai.session.close.confirmation";
        modal.body.setStyleInline(cx.allocator, S.body());
        const confirm_heading = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .row, .align_items = .center, .gap = 8 }, .{});
        const heading_icon = try ui.iconTint(cx, ui.icons.circle_alert, T.current().warn_ink, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
        self.title_icon = heading_icon;
        heading_icon.meta.ownership.meta.test_id = "ai.session.close.icon";
        try confirm_heading.appendChild(cx.allocator, heading_icon);
        self.confirmation_title = try ui.textStyled(cx, titleStyle, "删除此 AI 会话？");
        try confirm_heading.appendChild(cx.allocator, self.confirmation_title);
        try modal.body.appendChild(cx.allocator, confirm_heading);
        self.detail = try ui.textStyled(cx, detailStyle, "将停止关联的任务、工具和请求。");
        try modal.body.appendChild(cx.allocator, self.detail);
        const actions = try ui.box(cx, S.actions(), .{});
        const cancel = try ui.widgets.Button(.{ .label = "取消", .variant = .secondary, .base_style = self.control_styles[0], .on_click = cx.on(View, self, cancelClose) }).mount(scope, cx);
        cancel.meta.ownership.meta.test_id = "ai.session.close.cancel";
        try actions.appendChild(cx.allocator, cancel);
        self.accept_label = try scope.createText("删除会话", .{});
        self.accept_disabled = try scope.createSignal(bool, false);
        const accept = try ui.widgets.Button(.{ .label = self.accept_label, .disabled = self.accept_disabled, .variant = .danger, .base_style = self.control_styles[1], .on_click = cx.on(View, self, acceptClose) }).mount(scope, cx);
        accept.meta.ownership.meta.test_id = "ai.session.close.accept";
        try actions.appendChild(cx.allocator, accept);
        try modal.body.appendChild(cx.allocator, actions);
        self.history_open = try scope.createSignal(bool, false);
        const history_modal = try ui.widgets.Modal(.{ .managed_focus = overlay_owner == null, .open = self.history_open, .width = 600, .max_height = 480, .background = T.current().overlay }).mount(scope, cx);
        history_modal.dialog.setFocusable(true);
        if (overlay_owner) |owner| {
            _ = try @import("scoped_modal.zig").bind(cx, scope, history_modal, .{ .owner = .{ .node = owner }, .initial_focus = history_modal.dialog });
        } else if (!history_modal.portaled) if (cx.root) |root| try root.appendChild(cx.allocator, history_modal.overlay);
        self.history_dialog = history_modal.dialog;
        history_modal.dialog.meta.ownership.meta.test_id = "ai.history";
        history_modal.dialog.setStyleInline(cx.allocator, .{ .width = .{ .px = 600 }, .max_width = 600, .background = T.current().overlay, .border = .{ .radius = 12 } });
        history_modal.body.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column, .padding = ui.Padding.all(16), .gap = 12 });
        const history_heading = try ui.box(cx, S.actions(), .{});
        self.history_title = try ui.textStyled(cx, titleStyle, "AI 会话");
        self.history_title.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try history_heading.appendChild(cx.allocator, self.history_title);
        const history_close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = 14, .a11y_label = "关闭会话历史", .base_style = S.rowAction(), .on_click = cx.on(View, self, closeHistory) }).mount(scope, cx);
        history_close.meta.ownership.meta.test_id = "ai.history.close";
        const history_close_hint = try @import("control_hint.zig").mount(cx, scope, history_close, "关闭会话历史（Esc）", .{ .id = "ai.history.close.tooltip", .visible = self.history_open });
        try history_heading.appendChild(cx.allocator, history_close_hint.wrapper);
        try history_modal.body.appendChild(cx.allocator, history_heading);
        self.history_status = try ui.textStyled(cx, detailStyle, "只读查看");
        self.history_status.meta.ownership.meta.test_id = "ai.history.status";
        try history_modal.body.appendChild(cx.allocator, self.history_status);
        const history_scroll = try ui.widgets.ScrollArea(.{ .height = 220, .direction = .vertical }).mount(scope, cx);
        history_scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = 220 }, .min_height = 0, .flex_shrink = 0 });
        self.history_scroll = history_scroll.container;
        self.history_body = try ui.textStyled(cx, detailStyle, "");
        self.history_body.meta.ownership.meta.test_id = "ai.history.body";
        self.history_body.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .flex_shrink = 0 });
        try history_scroll.content.appendChild(cx.allocator, self.history_body);
        try history_modal.body.appendChild(cx.allocator, history_scroll.container);
        self.history_actions = try ui.box(cx, S.actions(), .{});
        self.history_actions.setStyleInline(cx.allocator, .{ .align_items = .center, .flex_shrink = 0 });
        try history_modal.body.appendChild(cx.allocator, self.history_actions);
        try scope.createEffect(.{ .view = self, .open = confirmation }, struct {
            fn apply(ctx: anytype) void {
                if (!ctx.open.get()) if (ctx.view.confirmation_operation) |operation| {
                    ctx.view.confirmation_operation = null;
                    if (ctx.view.hooks.confirmed) |callback| callback(ctx.view.hooks.context, operation, false);
                };
            }
        }.apply);

        try scope.createEffect(.{ .view = self, .publication = try cx.themeSignal(scope) }, struct {
            fn apply(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.view.retheme();
            }
        }.apply);
        try cx.addAfterLayoutHook(self, historyLayout);
        errdefer cx.removeAfterLayoutHook(self);
        try scope.onCleanup(View, self, releaseLayout);
        self.reflow();
        return self;
    }
    fn releaseLayout(self: *View) void {
        if (self.entries_arena) |*arena| {
            arena.deinit();
            self.entries_arena = null;
            self.all_entries = &.{};
        }
        self.cx.removeAfterLayoutHook(self);
    }
    fn queryChanged(self: *View, _: []const u8) void {
        if (!self.open.peek()) return;
        self.rebuildList() catch {};
        self.cx.requestRedraw();
    }
    fn updateFilterStyles(self: *View) void {
        const filters = [_]Filter{ .all, .bound, .unbound };
        for (self.filter_buttons, filters) |maybe_btn, f| {
            if (maybe_btn) |btn| {
                const selected = self.filter == f;
                btn.setStyleInline(self.cx.allocator, S.filterPill(selected));
                for (btn.children.items) |child| {
                    if (child.getText() != null) child.setTextColor(if (selected) T.current().accent_ink else T.current().fg_2);
                }
            }
        }
    }
    fn historyLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.history_open.peek()) return .done;
        return if (self.fitDialog()) .needs_layout else .done;
    }
    /// Native Modal is fixed-width by default; constrain our surfaces and give
    /// the scrollable body only the space left by the real footer and heading.
    pub fn reflow(self: *View) void {
        _ = self.fitDialog();
    }
    fn fitDialog(self: *View) bool {
        const owner = if (self.overlay_owner) |node| node.globalRect() else ui.ComputedRect.init(0, 0, 0, 0);
        const width = @max(0, (if (owner.w > 0) owner.w else self.cx.viewport.width) - 32);
        const height = if (owner.h > 0) owner.h else self.cx.viewport.height;
        const dialog_width = @min(600, width);
        var changed = self.setPixels(self.dialog, true, @min(320, width));
        changed = self.setPixels(self.history_dialog, true, dialog_width) or changed;
        // History can arrive after the loading dialog was already painted. Size the footer
        // from the actual labels, not a zero/stale intrinsic size of that previous frame.
        const row_width = @max(0, dialog_width - 32);
        var line_width: f32 = 0;
        var lines: usize = 0;
        for (self.history_actions.children.items) |button| {
            const w = button.style.width.px;
            const next = if (lines == 0 or line_width == 0) w else line_width + 8 + w;
            if (lines == 0 or next > row_width) {
                lines += 1;
                line_width = w;
            } else line_width = next;
        }
        const wrap: ui.FlexWrap = if (lines > 1) .wrap else .no_wrap;
        if (self.history_actions.style.flex_wrap() != wrap) {
            self.history_actions.setStyleInline(self.cx.allocator, .{ .flex_wrap = wrap });
            changed = true;
        }
        const footer_height = if (lines == 0) 0 else @as(f32, @floatFromInt(lines * 28 + (lines - 1) * 8));
        const display: @TypeOf(self.history_actions.style.display) = if (lines == 0) .none else .flex;
        if (self.history_actions.style.display != display) {
            self.history_actions.setDisplay(display);
            changed = true;
        }
        changed = self.setPixels(self.history_actions, false, footer_height) or changed;
        const gaps: f32 = if (lines == 0) 24 else 36;
        const fixed = 32 + gaps + 28 + @max(16, self.history_status.globalRect().h) + footer_height;
        const body_height = @min(220, @max(0, height - 32 - fixed));
        changed = self.setPixels(self.history_scroll, false, body_height) or changed;
        return self.setPixels(self.history_dialog, false, fixed + body_height) or changed;
    }
    fn setPixels(self: *View, node: *ui.Node, horizontal: bool, value: f32) bool {
        const old = if (horizontal) node.style.width else node.style.height;
        if (old == .px and @abs(old.px - value) < 0.1) return false;
        node.setStyleInline(self.cx.allocator, if (horizontal) .{ .width = .{ .px = value } } else .{ .height = .{ .px = value } });
        return true;
    }
    fn retheme(self: *View) void {
        const next = T.current();
        if (@import("std").meta.eql(self.painted_colors, next)) return;
        repaint(self.header_chrome, self.painted_colors);
        if (self.search_input) |*search| {
            search.input_container.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 28 }, .border = .{ .radius = 8, .width = 1, .color = next.border }, .background = next.surface_1 });
            search.state.tokens = self.cx.tokens;
            search.state.dirty = true;
            if (search.state.text_display_node) |node| node.setTextColor(next.fg_1);
        }
        self.updateFilterStyles();
        repaint(self.content, self.painted_colors);
        repaint(self.dialog, self.painted_colors);
        repaint(self.history_dialog, self.painted_colors);
        self.chrome.setStyleInline(self.cx.allocator, S.popover());
        Header.repaintCountBadge(self.cx, self.badge);
        self.dialog.setStyleInline(self.cx.allocator, S.dialog());
        _ = self.title_icon.setTint(next.warn_ink);
        self.control_styles[0].set(S.control(false));
        self.control_styles[1].set(S.control(true));
        self.reflow();
        self.painted_colors = next;
        self.cx.requestRedraw();
    }
    pub fn updateBoundCount(self: *View, count: usize) !void {
        try Header.updateCountBadge(self.cx, self.badge, count);
        const label = try @import("std").fmt.bufPrint(&self.a11y_label, "AI 会话列表，{d} 个已绑定", .{count});
        if (self.button.behavior.interaction.a11y) |*a11y| a11y.label = label;
    }
    fn repaint(node: *ui.Node, previous: T.Colors) void {
        node.setBackground(remap(node.getBackground(), previous));
        if (node.getText()) |text| node.setTextColor(T.remapUiInk(text.color, previous));
        if (node.getIcon()) |icon| {
            var tint = T.remapUiInk(icon.tint, previous);
            if (node.meta.ownership.meta.test_id) |id| {
                inline for ([_]@import("../ai/assistant_store.zig").Phase{ .idle, .running, .approval, .done, .failed, .stopped }) |phase| {
                    if (@import("std").mem.eql(u8, id, phaseTestId(phase))) tint = phaseColor(phase);
                }
            }
            _ = node.setTint(tint);
        }
        for (node.children.items) |child| repaint(child, previous);
    }
    fn remap(color: ui.Color, previous: T.Colors) ui.Color {
        if (T.remapUiSurface(color, previous)) |next| return next;
        if (ui.Color.eql(color, previous.accent.withAlpha(24))) return T.current().accent.withAlpha(24);
        inline for (@typeInfo(T.Colors).@"struct".field_names) |field| {
            if (ui.Color.eql(color, @field(previous, field).withAlpha(24))) return @field(T.current(), field).withAlpha(24);
            if (ui.Color.eql(color, @field(previous, field))) return @field(T.current(), field);
        }
        return color;
    }
    fn titleStyle(_: *const ui.ThemeTokens) ui.TextStyle {
        var s = S.text(true);
        s.font_weight = 600;
        s.font_size = 13;
        s.line_height = 20.0 / 13.0;
        return s;
    }
    fn detailStyle(_: *const ui.ThemeTokens) ui.TextStyle {
        return S.dialogDetail();
    }
    fn closeMenu(self: *View) void {
        self.open.set(false);
    }
    fn cancelClose(self: *View) void {
        if (self.confirmation_operation) |operation| {
            self.confirmation_operation = null;
            if (self.hooks.confirmed) |callback| callback(self.hooks.context, operation, false);
        }
        self.pending = null;
        self.confirmation.set(false);
    }
    fn acceptClose(self: *View) void {
        if (self.accept_disabled.peek()) return;
        if (self.confirmation_operation) |operation| {
            self.confirmation_operation = null;
            self.confirmation.set(false);
            if (self.hooks.confirmed) |callback| callback(self.hooks.context, operation, true);
            return;
        }
        const id = self.pending orelse return;
        self.pending = null;
        self.confirmation.set(false);
        self.open.set(false);
        self.hooks.remove(self.hooks.context, id);
    }
    pub fn confirm(self: *View, id: u64) void {
        self.confirmation_operation = null;
        self.confirmation_title.setTextContent(self.cx.allocator, "删除此 AI 会话？") catch return;
        self.detail.setTextContent(self.cx.allocator, "将删除此会话及其历史。已绑定的会话须先结束并解绑。") catch return;
        self.accept_label.set("删除会话");
        self.accept_disabled.set(false);
        self.pending = id;
        _ = self.title_icon.setTint(T.current().warn_ink);
        self.dialog.setStyleInline(self.cx.allocator, S.dialog());
        self.control_styles[0].set(S.control(false));
        self.control_styles[1].set(S.control(true));
        self.reflow();
        self.confirmation.set(true);
    }
    pub fn confirmOperation(self: *View, operation: u64, title: []const u8, label: []const u8) !void {
        self.pending = null;
        self.open.set(false);
        self.history_open.set(false);
        try self.confirmation_title.setTextContent(self.cx.allocator, title);
        try self.detail.setTextContent(self.cx.allocator, "当前任务将停止，待处理消息暂停。历史和草稿保留，连接保持打开。");
        self.accept_label.set(label);
        self.accept_disabled.set(false);
        self.dialog.setStyleInline(self.cx.allocator, .{ .height = .{ .fit = .{} } });
        self.confirmation_operation = operation;
        self.reflow();
        self.confirmation.set(true);
        self.cx.requestRedraw();
    }
    pub fn confirmTextCopy(self: *View, operation: u64, replaces_current: bool) !void {
        try self.confirmOperation(operation, "仅复制对话文本？", "复制为新会话");
        try self.detail.setTextContent(self.cx.allocator, if (replaces_current)
            "当前会话将先结束，历史保留。新会话只保留文字，不带原工作区、权限、连接、附件或待处理任务，也不会自动发送。"
        else
            "新会话只保留文字，不带原工作区、权限、连接、附件或待处理任务，也不会自动发送。");
        self.reflow();
    }
    pub fn showProgress(self: *View, operation: u64) !void {
        try self.confirmation_title.setTextContent(self.cx.allocator, "已绑定 · 正在停止当前任务");
        try self.detail.setTextContent(self.cx.allocator, "正在等待资源释放。取消只取消后续恢复或使用副本，已受理的结束仍会完成；历史和草稿会保留。");
        self.accept_label.set("等待释放…");
        self.accept_disabled.set(true);
        self.confirmation_operation = operation;
        self.reflow();
        self.confirmation.set(true);
    }
    fn closeHistory(self: *View) void {
        self.history_open.set(false);
    }
    pub fn showHistory(self: *View, entry: Entry, text: []const u8) !void {
        self.open.set(false);
        try self.history_title.setTextContent(self.cx.allocator, entry.title);
        try self.history_status.setTextContent(self.cx.allocator, if (entry.ending) "已绑定 · 正在停止任务 · 只读查看" else if (entry.bound) "已绑定 · 只读查看" else if (entry.text_only_copy) "原环境无法核实 · 只读查看" else "未绑定 · 历史环境 · 只读查看");
        try self.history_body.setTextContent(self.cx.allocator, if (text.len == 0) "此会话尚无已保存消息，草稿与待处理记录仍保留。" else text);
        if (self.cx.pressed_node) |node| if (node.isDescendantOf(self.history_actions)) self.cx.cancelPointerInteractions(.explicit);
        while (self.history_actions.children.items.len != 0) {
            const child = self.history_actions.children.items[0];
            self.cx.detachChild(self.history_actions, child);
            self.cx.destroyDetached(child);
        }
        if (self.history_scope) |old| old.dispose();
        const scope = try self.scope.childScope();
        self.history_scope = scope;
        self.history_entry = entry.id;
        if (entry.can_copy) {
            try self.historyButton(scope, entry.id, .copy, "复制，不使用", "ai.history.copy");
            try self.historyButton(scope, entry.id, .copy_use, if (entry.text_only_copy) "仅复制对话文本" else "使用会话副本", "ai.history.copy_use");
        }
        if (entry.bound) {
            try self.historyButton(scope, entry.id, .locate, "定位", "ai.history.locate");
            if (entry.active and !entry.ending) try self.historyButton(scope, entry.id, .end, "结束并解绑", "ai.history.end");
        } else if (entry.can_restore) try self.historyButton(scope, entry.id, .restore, "恢复到原环境", "ai.history.restore");
        if (entry.has_children) try self.historyButton(scope, entry.id, .children, "查看子智能体", "ai.history.children");
        self.reflow();
        self.history_open.set(true);
        self.cx.requestRedraw();
    }
    const HistoryAction = struct {
        view: *View,
        id: u64,
        action: Action,
        fn run(self: *HistoryAction) void {
            if (self.action == .end or self.action == .children) self.view.history_open.set(false);
            if (self.view.hooks.act) |act| act(self.view.hooks.context, self.id, self.action);
        }
    };
    fn historyButton(self: *View, scope: *ui.Scope, id: u64, action: Action, label: []const u8, test_id: []const u8) !void {
        const state = try scope.createState(HistoryAction, .{ .view = self, .id = id, .action = action });
        const icon_only = action == .children;
        var button_style = @import("ai_close_confirmation_styles.zig").button(false);
        button_style.width = .{ .px = if (icon_only) 28 else @ceil(self.cx.text.measureTextWidth(label, 12, 500, false)) + 24 };
        if (icon_only) button_style.padding = .{};
        const button = try ui.widgets.Button(.{ .label = if (icon_only) "" else label, .a11y_label = label, .icon_only = icon_only, .icon_asset = if (icon_only) ui.icons.bot else null, .variant = .secondary, .base_style = button_style, .on_click = self.cx.on(HistoryAction, state, HistoryAction.run) }).mount(scope, self.cx);
        button.meta.ownership.meta.test_id = test_id;
        try self.history_actions.appendChild(self.cx.allocator, button);
    }
    pub fn show(self: *View, entries: []const Entry) !void {
        if (!self.open.peek()) {
            self.filter = .all;
            self.updateFilterStyles();
            self.query.set("");
        }
        var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copy = try a.alloc(Entry, entries.len);
        for (entries, copy) |src, *dst| {
            dst.* = src;
            dst.title = try a.dupe(u8, src.title);
            dst.owner = try a.dupe(u8, src.owner);
            dst.detail = try a.dupe(u8, src.detail);
        }
        if (self.entries_arena) |*old| old.deinit();
        self.entries_arena = arena;
        self.all_entries = copy;
        try self.rebuildList();
        self.open.set(true);
    }

    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn rebuildList(self: *View) !void {
        if (self.rows) |old| old.dispose();
        while (self.content.children.items.len > 0) {
            const child = self.content.children.items[0];
            self.content.removeChild(child);
            self.cx.destroyDetached(child);
        }
        const scope = try self.scope.childScope();
        self.rows = scope;
        self.content.setStyleInline(self.cx.allocator, S.menu());

        const raw_query = std.mem.trim(u8, self.query.peek(), " \t\r\n");
        var filtered: std.ArrayList(Entry) = .empty;
        defer filtered.deinit(self.cx.allocator);
        var has_timestamps = false;
        for (self.all_entries) |entry| {
            switch (self.filter) {
                .all => {},
                .bound => if (!entry.bound) continue,
                .unbound => if (entry.bound) continue,
            }
            if (raw_query.len > 0 and !containsIgnoreCase(entry.title, raw_query) and !containsIgnoreCase(entry.owner, raw_query)) continue;
            if (entry.last_active_ms > 0) has_timestamps = true;
            try filtered.append(self.cx.allocator, entry);
        }
        const count_label = std.fmt.bufPrint(&self.count_buf, "{d}", .{filtered.items.len}) catch "";
        try self.count_text.setTextContent(self.cx.allocator, if (self.all_entries.len == 0) "" else count_label);

        var group_headers: usize = 0;
        if (filtered.items.len == 0) {
            const empty_row = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 33 }, .padding = .{ .left = 8, .right = 8 }, .flex_shrink = 0 }, .{});
            const empty_copy = if (self.all_entries.len == 0) "暂无已保存对话。新建会话时，当前对话和草稿会保留在这里。" else "未找到匹配的会话";
            const empty = try ui.text(self.cx, empty_copy, .{ .font_size = 10, .line_height = 1.65, .color = T.current().fg_2, .wrap = .word });
            empty.meta.ownership.meta.test_id = "ai.sessions.empty";
            empty.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 33 } });
            try empty_row.appendChild(self.cx.allocator, empty);
            try self.content.appendChild(self.cx.allocator, empty_row);
        }
        self.highlighted.set(0);
        for (filtered.items) |entry| if (entry.active) {
            self.highlighted.set(entry.id);
            break;
        };
        const now_ms = if (has_timestamps) SessionTime.nowMs() else 0;
        var current_group: ?SessionTime.Group = null;
        for (filtered.items) |entry| {
            if (has_timestamps) {
                const raw_group = SessionTime.groupFor(entry.last_active_ms, now_ms);
                const group: SessionTime.Group = if (raw_group == .unknown) .earlier else raw_group;
                if (current_group == null or current_group.? != group) {
                    current_group = group;
                    const group_node = try ui.box(self.cx, S.groupHeader(), .{});
                    group_node.meta.ownership.meta.test_id = group.testId();
                    try group_node.appendChild(self.cx.allocator, try ui.text(self.cx, group.label(), S.groupText()));
                    try self.content.appendChild(self.cx.allocator, group_node);
                    group_headers += 1;
                }
            }
            try self.content.appendChild(self.cx.allocator, try RowView.mount(self.cx, scope, entry, self.hooks, self.highlighted, self.open));
        }
        const has_more = self.hooks.act != null and self.all_entries.len >= 50;
        if (has_more) {
            const more = try scope.createState(HistoryAction, .{ .view = self, .id = 0, .action = .more });
            const button = try ui.widgets.Button(.{ .label = "显示更多", .variant = .ghost, .on_click = self.cx.on(HistoryAction, more, HistoryAction.run) }).mount(scope, self.cx);
            button.meta.ownership.meta.test_id = "ai.sessions.more";
            try self.content.appendChild(self.cx.allocator, button);
        }
        const body_height: f32 = if (filtered.items.len == 0)
            33
        else
            @as(f32, @floatFromInt(filtered.items.len)) * 56 +
                @as(f32, @floatFromInt(filtered.items.len - 1)) * 2 +
                @as(f32, @floatFromInt(group_headers)) * 22 +
                (if (has_more) @as(f32, 32) else 0);
        const cap: f32 = if (self.hooks.act != null) 300 else 160;
        self.desired_height = @min(cap, 12 + body_height);
        self.surface.setStyleInline(self.cx.allocator, .{ .height = .{ .px = self.desired_height }, .display = .flex });
        ui.widgets.setScrollY(self.scroll.state, self.scroll.content, 0);
    }
    pub fn updatePhase(self: *View, id: u64, phase: @import("../ai/assistant_store.zig").Phase) void {
        if (!self.open.peek()) return;
        var buf: [64]u8 = undefined;
        const expected = @import("std").fmt.bufPrint(&buf, "ai.session.row.{d}", .{id}) catch return;
        for (self.content.children.items) |row| {
            const test_id = row.meta.ownership.meta.test_id orelse continue;
            if (@import("std").mem.eql(u8, test_id, expected) and row.children.items.len > 0) {
                RowView.updatePhase(self.cx, row, phase);
                break;
            }
        }
    }
    const phaseTestId = RowView.phaseTestId;
    const phaseIcon = RowView.phaseIcon;
    const phaseColor = RowView.phaseColor;
    const phaseLabel = RowView.phaseLabel;
};
