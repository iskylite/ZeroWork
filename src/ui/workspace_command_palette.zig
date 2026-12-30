//! Window-local command selection. The workspace owns item data, preview
//! publication and all actions. This view holds a snapshot only while browsing.
const std = @import("std");
const ui = @import("ui");
const S = @import("command_palette_styles.zig");
const matches = @import("../config/settings_search.zig").matches;
const virtual = ui.widgets.virtual_list;

pub const Kind = enum { host, tab, command, theme, settings };
pub const Item = struct {
    kind: Kind,
    id: []const u8,
    title: []const u8,
    detail: []const u8 = "",
    keywords: []const u8 = "",
    shortcut: []const u8 = "",
    icon: ?ui.SvgAsset = null,
};

pub const Collector = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Item) = .empty,

    /// The item strings may borrow a caller buffer until add returns.
    pub fn add(self: *Collector, item: Item) !void {
        const a = self.arena.allocator();
        var owned = item;
        inline for (.{ "id", "title", "detail", "keywords", "shortcut" }) |field| {
            @field(owned, field) = try a.dupe(u8, @field(item, field));
        }
        try self.items.append(a, owned);
    }

    fn deinit(self: *Collector) void {
        self.arena.deinit();
    }
};

pub const Hooks = struct {
    context: *anyopaque,
    collect: *const fn (*anyopaque, *Collector) anyerror!void,
    activate: *const fn (*anyopaque, Item) void,
    /// A null id restores the previously published appearance.
    preview_theme: *const fn (*anyopaque, ?[]const u8) void,
    /// Builds the compact colour card shown for a theme result, so the list
    /// previews the palette instead of a generic glyph.
    theme_card: ?*const fn (*anyopaque, *ui.Cx, theme_id: []const u8) anyerror!*ui.Node = null,
};

pub const Mode = enum {
    all,
    host,
    tab,
    command,
    theme,
    settings,

    fn includes(self: Mode, kind: Kind) bool {
        return self == .all or std.mem.eql(u8, @tagName(self), @tagName(kind));
    }

    fn label(self: Mode) []const u8 {
        return switch (self) {
            .all => "全部",
            .host => "主机",
            .tab => "页签",
            .command => "指令",
            .theme => "主题",
            .settings => "设置与操作",
        };
    }
};
const modes = std.enums.values(Mode);

const Match = struct {
    source: usize,
    score: u8,

    fn lessThan(_: void, lhs: Match, rhs: Match) bool {
        return if (lhs.score == rhs.score) lhs.source < rhs.source else lhs.score < rhs.score;
    }
};

fn prefix(value: []const u8, query: []const u8) bool {
    return query.len <= value.len and std.ascii.eqlIgnoreCase(value[0..query.len], query);
}

fn rank(item: Item, query: []const u8) ?u8 {
    if (query.len == 0) return 0;
    if (query[0] == '@') {
        const sub = query[1..];
        if (item.kind == .command) {
            if (sub.len == 0) return 0;
            if (std.ascii.eqlIgnoreCase(item.title, query)) return 0;
            if (prefix(item.title, query) or prefix(item.id, query)) return 1;
            if (matches(sub, item.title) or matches(sub, item.id)) return 2;
            if (matches(sub, item.detail) or matches(sub, item.keywords)) return 3;
            return null;
        }
        if (matches(query, item.title) or matches(query, item.id)) return 6;
        if (matches(query, item.detail) or matches(query, item.keywords)) return 7;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(item.title, query)) return 0;
    if (std.ascii.eqlIgnoreCase(item.id, query)) return 1;
    if (prefix(item.title, query) or prefix(item.id, query)) return 2;
    if (matches(query, item.title) or matches(query, item.id)) return 3;
    if (matches(query, item.detail)) return 4;
    if (matches(query, item.keywords)) return 5;

    // Allow terms to cross fields, e.g. the host name plus its protocol.
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (words.next()) |word| {
        if (!matches(word, item.title) and !matches(word, item.id) and
            !matches(word, item.detail) and !matches(word, item.keywords)) return null;
    }
    return 6;
}

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    hooks: Hooks,
    root: *ui.Node = undefined,
    dialog: *ui.Node = undefined,
    tray: *ui.Node = undefined,
    empty: *ui.Node = undefined,
    input: ui.widgets.input.InputResult = undefined,
    list_node: *ui.Node = undefined,
    list_state: *ui.widgets.VirtualListState = undefined,
    open: *ui.Signal(bool),
    query: *ui.Signal([]const u8),
    mode_buttons: [modes.len]*ui.Node = undefined,
    mode_styles: [modes.len]*ui.Signal(S.ButtonStyle) = undefined,
    source: ?Collector = null,
    results: std.ArrayList(Match) = .empty,
    selection: usize = 0,
    mode: Mode = .all,
    revision: u64 = 0,
    painted_revision: ?u64 = null,
    dirty: bool = true,
    preview_requested: bool = false,
    previewed: ?[]const u8 = null,
    prior_focus: ?ui.hit.NodeHandle = null,
    painted_theme: ?u32 = null,
    panel_size: [2]f32 = .{ 0, 0 },

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, hooks: Hooks) !*View {
        const self = try scope.createState(View, .{
            .cx = cx,
            .scope = scope,
            .hooks = hooks,
            .open = try scope.createSignal(bool, false),
            .query = try scope.createText("", .{}),
        });
        try scope.onCleanup(View, self, cleanup);
        const modal = try ui.widgets.Modal(.{
            .open = ui.split(self.open, cx.on(View, self, openChanged)),
            .width = S.width,
            .max_height = 480.0,
            .overlay_color = S.theme.modal_barrier,
            .close_on_escape = false,
            .enter_transition = .scale_fade,
            .exit_transition = .scale_fade,
        }).mount(scope, cx);
        // Native Modal drives the focus trap. Return to the actual opener of
        // each presentation, rather than the node present at component mount.
        if (cx.overlay_stack.findLayerForNode(modal.overlay)) |found| {
            if (cx.overlay_stack.findLayer(found.handle)) |layer| {
                layer.config.focus.restore = false;
                layer.config.retained_panel = true;
                layer.previous_focus = null;
            }
        }
        self.root = if (modal.portaled)
            try ui.box(cx, .{ .position = .absolute, .width = .{ .px = 0 }, .height = .{ .px = 0 }, .hit_behavior = .pass_through }, .{})
        else
            modal.overlay;
        self.dialog = modal.dialog;
        self.dialog.meta.ownership.meta.test_id = "command.palette";
        if (self.dialog.behavior.interaction.a11y) |*attributes| attributes.label = "命令面板";
        self.dialog.behavior.events.capture_context = self;
        self.dialog.behavior.events.on_event_capture = capture;
        modal.body.setStyleInline(cx.allocator, S.body());

        self.input = try ui.widgets.Input(.{
            .value = self.query,
            .placeholder = "搜索主机、页签、@指令、主题或设置",
            .leading_icon_asset = ui.icons.search,
            .embedded = true,
            .on_change = cx.on(View, self, queryChanged),
        }).mountResult(scope, cx);
        self.input.input_container.setStyleInline(cx.allocator, S.search());
        self.input.node.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = S.search_height }, .flex_shrink = 0 });
        self.input.input_container.meta.ownership.meta.test_id = "command.palette.search";
        self.input.state.font_size = 17;
        self.input.state.line_height = 24;
        @import("search_glass.zig").bindInput(self.input);
        try modal.body.appendChild(cx.allocator, self.input.node);

        self.tray = try ui.box(cx, S.modeTray(), .{});
        try modal.body.appendChild(cx.allocator, self.tray);
        inline for (modes, 0..) |mode, index| {
            const choice = try scope.createState(ModeChoice, .{ .view = self, .mode = mode });
            const paint = try scope.createSignal(S.ButtonStyle, S.modeButton(mode == .all));
            const button = try ui.widgets.Button(.{
                .label = mode.label(),
                .variant = .ghost,
                .base_style = paint,
                .hover_style = S.hover(),
                .on_click = cx.on(ModeChoice, choice, ModeChoice.choose),
            }).mount(scope, cx);
            button.meta.ownership.meta.test_id = "command.palette.mode." ++ @tagName(mode);
            self.mode_buttons[index] = button;
            self.mode_styles[index] = paint;
            try self.tray.appendChild(cx.allocator, button);
        }

        const list = try ui.widgets.VirtualList(.{
            .item_count = @as(usize, 0),
            .item_height = S.row_height,
            .height = S.row_height * @as(f32, @floatFromInt(S.visible_rows)),
            .overscan = 1,
            .item_label_fn = rowLabel,
            .item_label_context = self,
        }).mountWithContext(scope, cx, self, null, renderItem);
        self.list_node = list.container;
        self.list_state = list.state;
        self.list_node.setStyleInline(cx.allocator, S.list());
        self.list_node.meta.ownership.meta.test_id = "command.palette.results";
        try modal.body.appendChild(cx.allocator, self.list_node);

        self.empty = try ui.text(cx, "没有匹配结果", S.text(true));
        self.empty.setStyleInline(cx.allocator, .{ .padding = .{ .left = 8, .top = 10 } });
        self.empty.meta.ownership.meta.test_id = "command.palette.empty";
        self.empty.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
        try modal.body.appendChild(cx.allocator, self.empty);
        return self;
    }

    pub fn show(self: *View) !void {
        if (self.isOpen()) return;
        var source: Collector = .{ .arena = std.heap.ArenaAllocator.init(self.cx.allocator) };
        errdefer source.deinit();
        try self.hooks.collect(self.hooks.context, &source);
        try self.results.ensureTotalCapacity(self.cx.allocator, source.items.items.len);
        self.prior_focus = if (self.cx.focus_manager.getFocused()) |node| self.cx.node_registry.handleFor(node) else null;
        if (self.source) |*previous| previous.deinit();
        self.source = source;
        self.query.set("");
        self.mode = .all;
        self.refilter("");
        self.open.set(true);
        self.cx.setFocus(self.input.input_container);
        self.cx.requestRedraw();
    }

    pub fn isOpen(self: *const View) bool {
        return self.open.peek();
    }

    pub fn hide(self: *View) void {
        if (!self.isOpen()) return;
        self.open.set(false);
        self.changePreview(null);
        self.preview_requested = false;
        const prior = self.prior_focus;
        self.prior_focus = null;
        if (prior) |handle| if (self.cx.node_registry.resolve(handle, null)) |node| {
            if (node.isDisplayedInTree()) self.cx.setFocus(node);
        };
        self.cx.requestRedraw();
    }

    pub fn handleKey(self: *View, key: ui.events.KeyCode, modifiers: ui.events.Modifiers) ui.events.EventResult {
        if (!self.isOpen() or self.input.state.imeIsComposing()) return .ignored;
        if (modifiers.ctrl or modifiers.alt or modifiers.super or modifiers.shift) return .ignored;
        switch (key) {
            .escape => self.hide(),
            .up, .down => {
                if (self.results.items.len > 0) {
                    const count = self.results.items.len;
                    self.selection = if (key == .up) (if (self.selection == 0) count - 1 else self.selection - 1) else (self.selection + 1) % count;
                    self.preview_requested = true;
                    self.dirty = true;
                    self.cx.setFocus(self.input.input_container);
                    self.cx.requestRedraw();
                }
            },
            .@"return" => {
                if (!self.cx.isFocused(self.input.input_container)) return .ignored;
                self.activate(self.selection);
            },
            else => return .ignored,
        }
        return .stop;
    }

    /// Invoked from the workspace's safe frame hook. Row scopes are rebound
    /// after event dispatch, keeping the query input and its IME client stable.
    pub fn flush(self: *View) !void {
        if (!self.isOpen()) return;
        const selected = self.itemAt(self.selection);
        self.changePreview(if (self.preview_requested and selected != null and selected.?.kind == .theme) selected.?.id else null);
        const changed_theme = self.painted_theme != self.cx.theme_version;
        const changed_results = self.painted_revision != self.revision;
        self.painted_theme = self.cx.theme_version;
        self.painted_revision = self.revision;
        const count = self.results.items.len;
        const w = @min(S.width, @max(1, self.cx.viewport.width - 2 * S.margin));
        const body_height = 124.0 + if (w < 300) @as(f32, 33) else 0;
        const size = [2]f32{ w, @min(@max(1, self.cx.viewport.height - 2 * S.margin), body_height + S.row_height * @as(f32, @floatFromInt(@min(S.visible_rows, @max(count, 1))))) };
        if (changed_theme or !std.meta.eql(self.panel_size, size)) {
            self.panel_size = size;
            self.dialog.setStyleInline(self.cx.allocator, S.panel(size[0], size[1]));
            self.tray.setStyleInline(self.cx.allocator, S.modeTray().merge(.{ .max_width = @max(1, w - 24) }));
            self.empty.setTextColor(S.theme.current().fg_2);
        }
        if (!self.dirty and !changed_theme) return;
        self.dirty = false;
        for (self.mode_buttons, self.mode_styles, modes) |button, paint, mode| {
            const active = self.mode == mode;
            paint.set(S.modeButton(active));
            if (button.behavior.interaction.a11y) |*attributes| {
                attributes.selected = active;
                attributes.pressed = active;
            }
        }
        self.empty.setDisplay(if (count == 0) .flex else .none);
        self.list_node.setDisplay(if (count == 0) .none else .flex);
        if (changed_results) {
            virtual.updateItemCount(self.list_state, count);
            virtual.scrollToIndex(self.list_state, 0);
        }
        if (count != 0) {
            virtual.refreshRange(self.list_state, 0, count);
            virtual.ensureVisible(self.list_state, self.selection);
        }
    }

    fn refilter(self: *View, raw: []const u8) void {
        self.results.clearRetainingCapacity();
        const query = std.mem.trim(u8, raw, " \t\r\n");
        for (self.source.?.items.items, 0..) |item, index| {
            if (!self.mode.includes(item.kind)) continue;
            const score = rank(item, query) orelse continue;
            self.results.appendAssumeCapacity(.{ .source = index, .score = score });
        }
        std.mem.sort(Match, self.results.items, {}, Match.lessThan);
        self.revision +%= 1;
        self.selection = 0;
        self.preview_requested = false;
        self.dirty = true;
        self.cx.requestRedraw();
    }

    fn itemAt(self: *const View, index: usize) ?Item {
        if (index >= self.results.items.len) return null;
        return self.source.?.items.items[self.results.items[index].source];
    }

    fn queryChanged(self: *View, value: []const u8) void {
        if (self.isOpen()) self.refilter(value);
    }

    fn changePreview(self: *View, id: ?[]const u8) void {
        if (id == null and self.previewed == null) return;
        if (id != null and self.previewed != null and std.mem.eql(u8, id.?, self.previewed.?)) return;
        self.previewed = id;
        self.hooks.preview_theme(self.hooks.context, id);
    }

    fn activate(self: *View, index: usize) void {
        const item = self.itemAt(index) orelse return;
        self.hide();
        self.hooks.activate(self.hooks.context, item);
    }

    fn openChanged(self: *View, value: bool) void {
        if (!value) self.hide();
    }

    fn capture(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw orelse return .ignored));
        return if (event == .key_down) self.handleKey(event.key_down.key, event.key_down.modifiers) else .ignored;
    }

    fn rowLabel(index: usize, buffer: []u8, raw: ?*anyopaque) []const u8 {
        const self: *View = @ptrCast(@alignCast(raw orelse return ""));
        const item = self.itemAt(index) orelse return "";
        return std.fmt.bufPrint(buffer, "{s}", .{item.title}) catch "";
    }

    fn renderItem(node: *ui.Node, index: usize, cx: *ui.Cx, raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        ui.view.renderInto(self.scope, cx, node, renderRow, self, .{index}, "command palette row") catch {
            _ = virtual.markPoolNodeRenderIncomplete(node);
        };
    }

    fn renderRow(self: *View, index: usize, scope: *ui.Scope, cx: *ui.Cx) !*ui.Node {
        const item = self.itemAt(index) orelse return error.StaleCommandRow;
        const selected = index == self.selection;
        const row = try scope.createState(Row, .{ .view = self, .index = index, .revision = self.revision });
        const label = try scope.createText(item.title, .{});
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .a11y_label = label,
            .base_style = S.row(selected),
            .hover_style = S.hover(),
            .on_click = cx.on(Row, row, Row.choose),
        }).mount(scope, cx);
        for (button.children.items) |child| child.setDisplay(.none);
        const id = try std.fmt.allocPrint(cx.allocator, "command.palette.item.{s}.{s}", .{ @tagName(item.kind), item.id });
        defer cx.allocator.free(id);
        button.meta.ownership.meta.test_id = (try scope.createText(id, .{})).peek();
        if (button.behavior.interaction.a11y) |*attributes| attributes.selected = selected;
        const icon = item.icon orelse switch (item.kind) {
            .host => ui.icons.server,
            .tab => ui.icons.terminal,
            .command => ui.icons.command,
            .theme => ui.icons.palette,
            .settings => ui.icons.settings,
        };
        // Theme results show their real colours instead of a generic palette
        // glyph, so the list previews the theme you are about to switch to.
        if (item.kind == .theme) if (self.hooks.theme_card) |card| {
            try button.appendChild(cx.allocator, try card(self.hooks.context, cx, item.id));
        } else {
            try button.appendChild(cx.allocator, try ui.iconTint(cx, icon, S.theme.current().fg_2, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
        } else {
            const tint = if (std.mem.eql(u8, item.id, "quick-connect")) S.theme.current().accent else S.theme.current().fg_2;
            const icon_node = try ui.iconTint(cx, icon, tint, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
            if (item.kind == .host or std.mem.eql(u8, item.id, "local-terminal")) {
                @import("session_icon.zig").refreshHostTint(icon_node);
                icon_node.meta.ownership.meta.test_id = "command.palette.host.icon";
            }
            try button.appendChild(cx.allocator, icon_node);
        }
        const content = try ui.box(cx, .{ .width = .fill(), .flex = 1, .direction = .column, .gap = 2, .min_width = 0, .overflow = .hidden }, .{});
        var title_style = S.text(false);
        if (item.kind == .command) title_style.use_monospace_font = true;
        try content.appendChild(cx.allocator, try ui.text(cx, item.title, title_style));
        if (item.detail.len != 0) try content.appendChild(cx.allocator, try ui.text(cx, item.detail, S.text(true)));
        try button.appendChild(cx.allocator, content);
        if (item.shortcut.len != 0) {
            const hint = try ui.box(cx, S.shortcut(), .{try ui.text(cx, item.shortcut, S.text(true))});
            try button.appendChild(cx.allocator, hint);
        }
        return button;
    }

    fn cleanup(self: *View) void {
        if (self.source) |*source| source.deinit();
        self.results.deinit(self.cx.allocator);
    }
};

const ModeChoice = struct {
    view: *View,
    mode: Mode,

    fn choose(self: *ModeChoice) void {
        if (!self.view.isOpen() or self.view.mode == self.mode) return;
        self.view.mode = self.mode;
        self.view.refilter(self.view.query.peek());
        self.view.cx.setFocus(self.view.input.input_container);
    }
};

const Row = struct {
    view: *View,
    index: usize,
    revision: u64,

    fn choose(self: *Row) void {
        if (self.view.isOpen() and self.revision == self.view.revision) self.view.activate(self.index);
    }
};

test "command palette ranks names, stable identities and cross-field search" {
    const item: Item = .{ .kind = .host, .id = "prod-01", .title = "Production", .detail = "ssh.example", .keywords = "SSH 生产" };
    try std.testing.expectEqual(@as(?u8, 0), rank(item, "pRODUCTION"));
    try std.testing.expectEqual(@as(?u8, 1), rank(item, "PROD-01"));
    try std.testing.expectEqual(@as(?u8, 2), rank(item, "prod"));
    try std.testing.expectEqual(@as(?u8, 3), rank(item, "duction"));
    try std.testing.expectEqual(@as(?u8, 4), rank(item, "example"));
    try std.testing.expectEqual(@as(?u8, 5), rank(item, "生产"));
    try std.testing.expectEqual(@as(?u8, 6), rank(item, "production example"));
    try std.testing.expectEqual(@as(?u8, null), rank(item, "production missing"));
    try std.testing.expect(Mode.all.includes(.theme));
    try std.testing.expect(Mode.all.includes(.command));
    try std.testing.expect(Mode.command.includes(.command));
    try std.testing.expect(!Mode.command.includes(.host));
    try std.testing.expect(Mode.host.includes(.host));
    try std.testing.expect(!Mode.host.includes(.tab));
    const cmd_item: Item = .{ .kind = .command, .id = "@export", .title = "@export", .detail = "导出终端输出", .keywords = "export md txt cast 导出" };
    try std.testing.expectEqual(@as(?u8, 0), rank(cmd_item, "@"));
    try std.testing.expectEqual(@as(?u8, 1), rank(cmd_item, "@exp"));
    try std.testing.expectEqual(@as(?u8, 3), rank(cmd_item, "@导出"));
    try std.testing.expectEqual(@as(?u8, null), rank(item, "@exp"));
    try std.testing.expect(Match.lessThan({}, .{ .source = 2, .score = 3 }, .{ .source = 4, .score = 3 }));
}

const TestHost = struct {
    const Signal = enum { preview, restore, activate };
    changes: [8]Signal = undefined,
    count: usize = 0,
    last_preview: ?[]const u8 = null,
    last_item: ?Item = null,

    fn collect(_: *anyopaque, out: *Collector) !void {
        var host_id = [_]u8{ '3', '2' };
        try out.add(.{ .kind = .host, .id = &host_id, .title = "Production", .keywords = "SSH" });
        host_id[0] = '9';
        try out.add(.{ .kind = .tab, .id = "12", .title = "Local Terminal", .detail = "Local" });
        try out.add(.{ .kind = .theme, .id = "merino-dark", .title = "Merino Dark" });
        try out.add(.{ .kind = .theme, .id = "merino-light", .title = "Merino Light" });
        try out.add(.{ .kind = .settings, .id = "1", .title = "终端配置", .keywords = "font_size 字号" });
    }

    fn append(self: *TestHost, value: Signal) void {
        self.changes[self.count] = value;
        self.count += 1;
    }

    fn preview(raw: *anyopaque, id: ?[]const u8) void {
        const self: *TestHost = @ptrCast(@alignCast(raw));
        self.last_preview = id;
        self.append(if (id != null) .preview else .restore);
    }

    fn activate(raw: *anyopaque, item: Item) void {
        const self: *TestHost = @ptrCast(@alignCast(raw));
        self.last_item = item;
        self.append(.activate);
    }
};

fn frame(cx: *ui.Cx) void {
    for (0..15) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
}

test "command palette keeps keyboard focus, restores theme previews and activates current results" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 640);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const prior = try ui.widgets.Button(.{ .label = "工作区" }).mount(scope, cx);
    try root.appendChild(a, prior);
    var host: TestHost = .{};
    const view = try View.mount(cx, scope, .{ .context = &host, .collect = TestHost.collect, .activate = TestHost.activate, .preview_theme = TestHost.preview });
    try root.appendChild(a, view.root);
    frame(cx);
    cx.setFocus(prior);

    try view.show();
    try view.flush();
    frame(cx);
    try std.testing.expect(cx.isFocused(view.input.input_container));
    try std.testing.expectEqualStrings("32", view.itemAt(0).?.id);
    try std.testing.expectEqual(@as(usize, 5), view.results.items.len);
    try std.testing.expectApproxEqAbs(S.width, view.dialog.globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs((900 - S.width) / 2, view.dialog.globalRect().x, 0.1);
    try std.testing.expect(!view.dialog.style.getExt().glass.?.capture_current_target);

    const theme_button = view.mode_buttons[@backingInt(Mode.theme)];
    const filter = theme_button.globalRect();
    cx.handleMouseDown(filter.x + filter.w / 2, filter.y + filter.h / 2, .{});
    cx.handleMouseUp(filter.x + filter.w / 2, filter.y + filter.h / 2);
    try view.flush();
    frame(cx);
    try std.testing.expectEqual(Mode.theme, view.mode);
    try std.testing.expectEqual(@as(usize, 2), view.results.items.len);
    try std.testing.expect(cx.isFocused(view.input.input_container));

    // With composition open, navigation and dismissal remain with the input.
    cx.handleImePreedit("me", 2);
    try std.testing.expect(view.input.state.imeIsComposing());
    try std.testing.expectEqual(ui.events.EventResult.ignored, view.handleKey(.down, .{}));
    try std.testing.expectEqual(ui.events.EventResult.ignored, view.handleKey(.escape, .{}));
    try std.testing.expectEqual(ui.events.EventResult.ignored, view.handleKey(.@"return", .{}));
    try std.testing.expect(view.isOpen());
    cx.handleImePreedit("", 0);

    cx.handleTextInput("meRInO");
    try view.flush();
    try std.testing.expectEqualStrings("merino-dark", view.itemAt(0).?.id);
    try std.testing.expectEqual(ui.events.EventResult.ignored, view.handleKey(.down, .{ .super = true }));
    cx.handleKeyDown(.down, .{});
    try view.flush();
    try std.testing.expectEqualStrings("merino-light", host.last_preview.?);
    cx.handleKeyDown(.escape, .{});
    frame(cx);
    try std.testing.expect(!view.isOpen());
    try std.testing.expect(cx.isFocused(prior));
    try std.testing.expectEqualSlices(TestHost.Signal, &.{ .preview, .restore }, host.changes[0..host.count]);

    // Narrow windows keep the same modal within the viewport.
    cx.setViewport(340, 250);
    try view.show();
    try view.flush();
    frame(cx);
    const dialog = view.dialog.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 308), dialog.w, 0.1);
    try std.testing.expect(dialog.x >= 15 and dialog.y >= 15);
    try std.testing.expect(dialog.x + dialog.w <= 325 and dialog.y + dialog.h <= 235);
    cx.handleTextInput("merino");
    try view.flush();
    cx.handleKeyDown(.down, .{});
    try view.flush();
    cx.handleKeyDown(.@"return", .{});
    frame(cx);
    try std.testing.expect(!view.isOpen());
    try std.testing.expect(cx.isFocused(prior));
    try std.testing.expectEqualStrings("merino-light", host.last_item.?.id);
    try std.testing.expectEqualSlices(TestHost.Signal, &.{ .preview, .restore, .preview, .restore, .activate }, host.changes[0..host.count]);
}

test "command palette empty search does not dispatch an action" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var host: TestHost = .{};
    const view = try View.mount(cx, scope, .{ .context = &host, .collect = TestHost.collect, .activate = TestHost.activate, .preview_theme = TestHost.preview });
    try root.appendChild(a, view.root);
    try view.show();
    try view.flush();
    frame(cx);
    cx.handleTextInput("no match here");
    try view.flush();
    try std.testing.expectEqual(@as(usize, 0), view.results.items.len);
    try std.testing.expectEqual(.flex, view.empty.style.display);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(view.isOpen());
    try std.testing.expectEqual(@as(usize, 0), host.count);
    view.hide();
}
