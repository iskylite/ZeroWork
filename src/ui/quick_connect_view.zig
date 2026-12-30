//! Current V0.1.3 quick-connect projection. Opening/searching never starts IO;
//! only an explicit submit invokes a frozen saved owner or structured target.
const std = @import("std");
const ui = @import("ui");
const identity = @import("../host/identity.zig");
const hosts = @import("../config/hosts.zig");
const parser = @import("quick_connect.zig");
const session_icon = @import("session_icon.zig");
pub const styles = @import("quick_connect_styles.zig");
const S = styles;
pub const SavedAsset = struct {
    owner: identity.AssetOwner,
    name: []const u8,
    host: []const u8,
    user: []const u8,
    port: u16 = 22,
    endpoint: ?[]const u8 = null,
    icon: ?ui.SvgAsset = null,
    group: ?[]const u8 = null,
    hops: usize = 0,
    protocol: hosts.Protocol = .ssh,
    os: @import("session_icon.zig").Os = .unknown,
};
pub const Callbacks = struct {
    context: *anyopaque,
    saved: *const fn (*anyopaque, identity.AssetOwner) anyerror!void,
    temporary: *const fn (*anyopaque, parser.ParsedTarget) anyerror!void,
    new_profile: *const fn (*anyopaque, ?parser.ParsedTarget, []const u8) anyerror!void,
    local: ?*const fn (*anyopaque) anyerror!void = null,
    closed: ?*const fn (*anyopaque) void = null,
};
const Owned = struct {
    arena: std.heap.ArenaAllocator,
    revision: u64,
    assets: []SavedAsset,
    fn init(allocator: std.mem.Allocator, revision: u64, assets: []const SavedAsset) !Owned {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copied = try a.dupe(SavedAsset, assets);
        for (copied) |*asset| {
            asset.name = try a.dupe(u8, asset.name);
            asset.host = try a.dupe(u8, asset.host);
            asset.user = try a.dupe(u8, asset.user);
            if (asset.endpoint) |endpoint| asset.endpoint = try a.dupe(u8, endpoint);
            if (asset.group) |group| asset.group = try a.dupe(u8, group);
        }
        return .{ .arena = arena, .revision = revision, .assets = copied };
    }
};
const Parts = struct { user: []const u8 = "", host: []const u8 = "", port: []const u8 = "22" };
pub const Mode = enum { saved, temporary, invalid };
pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    callbacks: Callbacks,
    root: *ui.Node,
    chrome: *ui.Node,
    body: *ui.Node,
    footer: *ui.Node,
    input: ui.widgets.input.InputResult,
    clear: *ui.Node,
    query: *ui.Signal([]const u8),
    open: *ui.Signal(bool),
    title: *ui.Node,
    saved_area: *ui.Node,
    scroll: ui.widgets.ScrollAreaResult,
    empty_area: *ui.Node,
    empty_icon: *ui.Node = undefined,
    empty_search_icon: *ui.Node = undefined,
    empty_title: *ui.Node = undefined,
    leading_spacer: *ui.Node,
    middle_spacer: *ui.Node,
    temporary_area: *ui.Node,
    notice: *ui.Node,
    port_error: *ui.Node = undefined,
    secondary_icon: *ui.Node = undefined,
    host_input: ui.widgets.input.InputResult,
    user_input: ui.widgets.input.InputResult,
    port_input: ui.widgets.input.InputResult,
    host_value: *ui.Signal([]const u8),
    user_value: *ui.Signal([]const u8),
    port_value: *ui.Signal([]const u8),
    primary: *ui.Node,
    primary_hint: *ui.Signal([]const u8) = undefined,
    primary_hint_enabled: *ui.Signal(bool) = undefined,
    secondary: *ui.Node,
    primary_label: *ui.Signal([]const u8),
    secondary_label: *ui.Signal([]const u8),
    disabled: *ui.Signal(bool),
    failure: *ui.Node,
    source: ?Owned = null,
    matches: std.ArrayList(usize) = .empty,
    row_icons: std.ArrayList(*ui.Node) = .empty,
    row_scope: ?*ui.Scope = null,
    selected: ?identity.AssetOwner = null,
    local_matches: bool = false,
    local_selected: bool = false,
    focus_return: ?u32 = null,
    generation: u64 = 0,
    mode: Mode = .saved,
    dirty: bool = true,
    submitted: bool = false,
    closing: bool = false,
    paint_version: u32 = 0,
    colors: S.theme.Colors,
    last_problem: ?anyerror = null,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const query = try scope.createText("", .{});
        const open = try scope.createSignal(bool, false);
        const self = try cx.allocator.create(View);
        self.* = .{ .cx = cx, .scope = scope, .callbacks = callbacks, .root = undefined, .chrome = undefined, .body = undefined, .footer = undefined, .input = undefined, .clear = undefined, .query = query, .open = open, .title = undefined, .saved_area = undefined, .scroll = undefined, .empty_area = undefined, .leading_spacer = undefined, .middle_spacer = undefined, .temporary_area = undefined, .notice = undefined, .host_input = undefined, .user_input = undefined, .port_input = undefined, .host_value = try scope.createText("", .{}), .user_value = try scope.createText("", .{}), .port_value = try scope.createText("22", .{}), .primary = undefined, .secondary = undefined, .primary_label = try scope.createText("连接", .{}), .secondary_label = try scope.createText("新建主机配置", .{}), .disabled = try scope.createSignal(bool, true), .failure = undefined, .colors = S.theme.current() };
        try scope.onCleanup(View, self, cleanup);
        const popup = try ui.widgets.Popover(.{ .group = @import("floating_surface.zig").workspace_popup, .open = open, .trigger = .manual, .anchor = .{ .virtual = .{ .ctx = self, .getRect = anchor } }, .position = .bottom_start, .offset = .{ .static = 0 }, .width = S.width, .max_width = S.width, .viewport_padding = 8, .constrain_width_to_viewport = true, .shift_main_axis = true, .size_policy = .fit_content, .close_on_escape = false, .on_open_change = cx.on(View, self, openChanged) }).mount(scope, cx);
        self.scope = popup.scope;
        self.root = popup.wrapper;
        self.chrome = popup.content;
        self.chrome.setStyleInline(cx.allocator, S.panel());
        self.chrome.meta.ownership.meta.test_id = "quick.connect";
        self.chrome.behavior.events.on_event_capture = onEvent;
        self.chrome.behavior.events.capture_context = self;
        const header = try ui.box(cx, S.header(), .{});
        try self.chrome.appendChild(cx.allocator, header);
        try header.appendChild(cx.allocator, try ui.iconTint(cx, @import("quick_connect_icon.zig").asset, S.theme.current().accent, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 }));
        self.title = try label(cx, header, "快速连接", 13, 600, false);
        self.title.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0 });
        const close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = @as(f32, 16), .a11y_label = "关闭快速连接", .base_style = S.iconButton(), .on_click = cx.on(View, self, hide) }).mount(popup.scope, cx);
        close.meta.ownership.meta.test_id = "quick.close";
        const close_hint = try @import("control_hint.zig").mount(cx, popup.scope, close, "关闭快速连接（Esc）", .{ .id = "quick.close.tooltip", .layout = .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .flex_shrink = 0 }, .visible = open });
        try header.appendChild(cx.allocator, close_hint.wrapper);
        self.body = try ui.box(cx, S.body(), .{});
        try self.chrome.appendChild(cx.allocator, self.body);
        self.input = try ui.widgets.Input(.{ .value = query, .placeholder = "搜索本地终端、主机或输入 SSH 目标", .embedded = true, .leading_icon_asset = ui.icons.search, .on_change = cx.on(View, self, queryChanged), .on_submit = cx.on(View, self, inputSubmit) }).mountResult(popup.scope, cx);
        tune(cx, &self.input, 36, 14);
        self.input.node.meta.ownership.meta.test_id = "quick.query";
        @import("search_glass.zig").bindInput(self.input);
        const query_row = try ui.box(cx, S.queryRow(), .{});
        try query_row.appendChild(cx.allocator, self.input.node);
        try self.body.appendChild(cx.allocator, query_row);
        self.saved_area = try ui.box(cx, S.column(), .{});
        try self.body.appendChild(cx.allocator, self.saved_area);
        self.scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical, .rubber_band_y = false }).mount(popup.scope, cx);
        self.scroll.container.meta.ownership.meta.test_id = "quick.results";
        self.scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = S.row_height }, .flex_shrink = 0 });
        self.scroll.content.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = S.row_gap, .flex_shrink = 0 });
        try self.saved_area.appendChild(cx.allocator, self.scroll.container);
        self.empty_area = try ui.box(cx, S.column(), .{});
        try self.body.appendChild(cx.allocator, self.empty_area);
        const empty_card = try ui.box(cx, S.noMatch(), .{});
        try self.empty_area.appendChild(cx.allocator, empty_card);
        self.empty_icon = try ui.iconTint(cx, ui.icons.terminal, S.theme.current().accent_ink, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
        self.empty_search_icon = try ui.iconTint(cx, ui.icons.search_x, S.theme.current().fg_2, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
        try empty_card.appendChild(cx.allocator, self.empty_icon);
        try empty_card.appendChild(cx.allocator, self.empty_search_icon);
        const empty_title = try label(cx, empty_card, "未找到匹配的主机", 13, 550, false);
        self.empty_title = empty_title;
        empty_title.meta.ownership.meta.test_id = "quick.empty.title";
        empty_title.setStyleInline(cx.allocator, .{ .height = .{ .px = 21 }, .flex_shrink = 0 });
        var example_style = S.text(11, 400, true);
        example_style.use_monospace_font = true;
        try empty_card.appendChild(cx.allocator, try ui.text(cx, "user@host:22", example_style));
        const clear = try ui.widgets.Button(.{ .icon_only = true, .icon_asset = ui.icons.x, .icon_size = @as(f32, 16), .variant = .secondary, .a11y_label = "清空搜索", .base_style = S.clearButton(), .on_click = cx.on(View, self, clearSearch) }).mount(popup.scope, cx);
        clear.setStyleInline(cx.allocator, S.clearPlacement());
        clear.meta.ownership.meta.test_id = "quick.clear";
        self.clear = clear;
        // Overlay a sibling button on the full input well. Input's interaction
        // delegate redirects descendant clicks, so the button must stay outside it.
        try query_row.appendChild(cx.allocator, clear);
        self.temporary_area = try ui.box(cx, S.column(), .{});
        try self.body.appendChild(cx.allocator, self.temporary_area);
        self.temporary_area.setStyleInline(cx.allocator, .{ .gap = 12 });
        const field_row = try ui.box(cx, S.fieldRow(), .{});
        try self.temporary_area.appendChild(cx.allocator, field_row);
        self.host_input = try self.field(field_row, "目标地址", "quick.host", self.host_value, null);
        self.port_input = try self.field(field_row, "端口", "quick.port", self.port_value, 144);
        self.port_error = try label(cx, field_row, "请输入 1–65535 的整数", 11, 500, true);
        self.port_error.meta.ownership.meta.test_id = "quick.port.error";
        self.port_error.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .right = .{ .px = 0 }, .top = .{ .px = 58 } }, .width = .{ .px = 144 }, .height = .{ .px = 16 } });
        self.user_input = try self.field(self.temporary_area, "登录用户", "quick.user", self.user_value, null);
        self.notice = try label(cx, self.body, "", 11, 400, true);
        self.notice.setStyleInline(cx.allocator, S.line(14));
        const footer = try ui.box(cx, S.footer(), .{});
        self.footer = footer;
        footer.meta.ownership.meta.test_id = "quick.footer";
        try self.body.appendChild(cx.allocator, footer);
        self.leading_spacer = try ui.spacer(cx);
        self.leading_spacer.setDisplay(.none);
        try footer.appendChild(cx.allocator, self.leading_spacer);
        self.secondary = try ui.widgets.Button(.{ .label = self.secondary_label, .variant = .ghost, .base_style = S.button(false, 100), .on_click = cx.on(View, self, secondaryClicked) }).mount(popup.scope, cx);
        self.secondary.meta.ownership.meta.test_id = "quick.save";
        self.secondary_icon = try S.theme.icon(cx, ui.icons.plus, "accent_ink", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
        try self.secondary.insertChildBefore(cx.allocator, self.secondary_icon, self.secondary.children.items[0]);
        try footer.appendChild(cx.allocator, self.secondary);
        self.middle_spacer = try ui.spacer(cx);
        try footer.appendChild(cx.allocator, self.middle_spacer);
        self.primary = try ui.widgets.Button(.{ .label = self.primary_label, .variant = .primary, .disabled = self.disabled, .base_style = S.button(true, 72), .on_click = cx.on(View, self, primaryClicked) }).mount(popup.scope, cx);
        try @import("app_theme.zig").stylePrimary(cx, popup.scope, self.primary, self.disabled);
        self.primary.meta.ownership.meta.test_id = "quick.submit";
        self.primary_hint = try popup.scope.createText("连接所选主机（Enter）", .{});
        self.primary_hint_enabled = try popup.scope.createSignal(bool, true);
        const primary_hint = try @import("control_hint.zig").mount(cx, popup.scope, self.primary, self.primary_hint, .{ .id = "quick.submit.tooltip", .layout = .{ .width = .{ .fit = .{} }, .height = .{ .px = 28 }, .flex_shrink = 0 }, .width = 320, .visible = open, .enabled = self.primary_hint_enabled });
        try footer.appendChild(cx.allocator, primary_hint.wrapper);
        self.failure = try label(cx, self.body, "", 11, 400, true);
        self.failure.setTextColor(S.theme.current().danger_ink);
        self.failure.setDisplay(.none);
        self.failure.meta.ownership.meta.test_id = "quick.failure";
        self.temporary_area.setDisplay(.none);
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }
    fn field(self: *View, parent: *ui.Node, title: []const u8, id: []const u8, value: *ui.Signal([]const u8), width: ?f32) !ui.widgets.input.InputResult {
        const slot = try ui.box(self.cx, S.field(width), .{});
        try parent.appendChild(self.cx.allocator, slot);
        const name = try label(self.cx, slot, title, 11, 500, true);
        name.setStyleInline(self.cx.allocator, S.line(16));
        var input = try ui.widgets.Input(.{ .value = value, .embedded = true, .on_change = self.cx.on(View, self, fieldChanged), .on_submit = self.cx.on(View, self, inputSubmit) }).mountResult(self.scope, self.cx);
        tune(self.cx, &input, 32, 13);
        input.node.meta.ownership.meta.test_id = id;
        try slot.appendChild(self.cx.allocator, input.node);
        return input;
    }
    pub fn update(self: *View, revision: u64, assets: []const SavedAsset) !void {
        if (self.source) |source| if (source.revision == revision and source.assets.len == assets.len) {
            var unchanged = true;
            for (source.assets, assets) |before, after| if (!sameAsset(before, after)) {
                unchanged = false;
                break;
            };
            if (unchanged) return;
        };
        const owned = try Owned.init(self.cx.allocator, revision, assets);
        if (self.source) |*previous| previous.arena.deinit();
        self.source = owned;
        self.invalidate();
    }
    pub fn show(self: *View) !void {
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        self.generation += 1;
        if (self.cx.focused_node) |node| self.focus_return = node.id;
        self.query.set("");
        self.selected = null;
        self.local_selected = false;
        self.submitted = false;
        self.last_problem = null;
        self.failure.setDisplay(.none);
        self.open.set(true);
        self.invalidate();
        self.cx.setFocus(self.input.input_container);
    }
    pub fn hide(self: *View) void {
        self.dismiss(true);
    }
    fn dismiss(self: *View, restore: bool) void {
        if (!self.open.peek() or self.closing) return;
        self.closing = true;
        self.open.set(false);
        if (restore) self.restoreFocus();
        if (self.callbacks.closed) |closed| closed(self.callbacks.context);
        self.closing = false;
        self.cx.requestRedraw();
    }
    pub fn isOpen(self: *const View) bool {
        return self.open.peek();
    }
    pub fn setQuery(self: *View, query: []const u8) void {
        self.query.set(query);
        self.queryChanged(query);
    }
    fn queryChanged(self: *View, _: []const u8) void {
        self.selected = null;
        self.local_selected = false;
        self.last_problem = null;
        self.failure.setDisplay(.none);
        self.invalidate();
    }
    fn fieldChanged(self: *View, _: []const u8) void {
        const host = self.host_value.peek();
        const query = if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "["))
            std.fmt.allocPrint(self.cx.allocator, "{s}@[{s}]:{s}", .{ self.user_value.peek(), host, self.port_value.peek() })
        else
            std.fmt.allocPrint(self.cx.allocator, "{s}@{s}:{s}", .{ self.user_value.peek(), host, self.port_value.peek() });
        const value = query catch return;
        defer self.cx.allocator.free(value);
        self.setQuery(value);
    }
    fn inputSubmit(self: *View, _: []const u8) void {
        if (!self.composing()) self.activate();
    }
    fn composing(self: *const View) bool {
        return self.input.state.imeIsComposing() or self.host_input.state.imeIsComposing() or self.port_input.state.imeIsComposing() or self.user_input.state.imeIsComposing();
    }
    pub fn handleKey(self: *View, key: ui.events.KeyCode) ui.events.EventResult {
        if (!self.isOpen() or self.composing()) return .ignored;
        switch (key) {
            .escape => self.hide(),
            .up, .down => {
                if (self.dirty or self.mode != .saved or self.resultCount() == 0) return .stop;
                var current: ?usize = if (self.local_selected) 0 else null;
                for (self.matches.items, 0..) |index, rank| if (self.selected != null and std.meta.eql(self.source.?.assets[index].owner, self.selected.?)) {
                    current = rank + @intFromBool(self.local_matches);
                    break;
                };
                const rank = if (current) |rank|
                    if (key == .down) (rank + 1) % self.resultCount() else (rank + self.resultCount() - 1) % self.resultCount()
                else if (key == .down) 0 else self.resultCount() - 1;
                self.local_selected = self.local_matches and rank == 0;
                self.selected = if (self.local_selected) null else self.source.?.assets[self.matches.items[rank - @intFromBool(self.local_matches)]].owner;
                self.invalidate();
            },
            .@"return" => if (!self.dirty) self.activate(),
            else => return .ignored,
        }
        return .stop;
    }
    fn activate(self: *View) void {
        if (!self.isOpen() or self.submitted or self.dirty or self.composing()) return;
        if (self.mode == .invalid or (self.mode == .saved and self.selected == null and !self.local_selected)) return;
        self.submit() catch |err| {
            self.fail(err);
            return;
        };
        self.submitted = true;
        self.dismiss(false);
    }
    fn primaryClicked(self: *View) void {
        if (self.mode == .saved and self.resultCount() == 0) self.saveProfile() else self.activate();
    }
    fn secondaryClicked(self: *View) void {
        if (self.mode == .saved and self.resultCount() == 0) self.hide() else self.saveProfile();
    }
    fn clearSearch(self: *View) void {
        self.setQuery("");
        self.cx.setFocus(self.input.input_container);
    }
    fn submit(self: *View) !void {
        if (self.mode == .saved) {
            if (self.local_selected and self.local_matches) return self.callbacks.local.?(self.callbacks.context);
            const owner = self.selected orelse return error.NoSavedSelection;
            for (self.matches.items) |index| if (std.meta.eql(self.source.?.assets[index].owner, owner)) return self.callbacks.saved(self.callbacks.context, owner);
            return error.StaleAsset;
        }
        const target = parser.parseQuickTarget(self.query.peek()) orelse return error.InvalidTarget;
        try self.callbacks.temporary(self.callbacks.context, target);
    }
    fn saveProfile(self: *View) void {
        if (self.dirty or self.submitted) return;
        if (self.mode == .invalid) {
            self.cx.setFocus(self.input.input_container);
            return;
        }
        self.callbacks.new_profile(self.callbacks.context, if (self.mode == .temporary) parser.parseQuickTarget(self.query.peek()) else null, self.query.peek()) catch |err| {
            self.fail(err);
            return;
        };
        self.submitted = true;
        self.dismiss(false);
    }
    fn fail(self: *View, problem: anyerror) void {
        self.last_problem = problem;
        self.failure.setTextContent(self.cx.allocator, switch (problem) {
            error.StaleAsset, error.StaleGroup, error.RevisionConflict => "连接配置已变化，请重新搜索后再试。",
            error.InvalidTarget => "目标输入无效，请检查地址、用户名和端口。",
            else => "操作未能完成，已保留输入，请重试。",
        }) catch {};
        self.failure.setDisplay(.flex);
        self.cx.requestRedraw();
    }
    pub fn flush(self: *View) !void {
        if (!self.dirty or !self.isOpen()) return;
        self.matches.clearRetainingCapacity();
        const query = self.query.peek();
        const temporary = std.mem.startsWith(u8, query, "ssh ") or std.mem.indexOfScalar(u8, query, '@') != null;
        self.mode = if (temporary) if (parser.parseQuickTarget(query) != null) .temporary else .invalid else .saved;
        self.local_matches = self.callbacks.local != null and self.mode == .saved and
            (contains("本地终端", query) or contains("local terminal zsh macOS", query));
        if (!self.local_matches) self.local_selected = false;
        self.temporary_area.setDisplay(if (self.mode == .saved) .none else .flex);
        if (self.mode == .saved) {
            if (self.source) |source| for (source.assets, 0..) |asset, index| if (matchesAsset(asset, query)) try self.matches.append(self.cx.allocator, index);
            var found = false;
            for (self.matches.items) |index| if (self.selected != null and std.meta.eql(self.source.?.assets[index].owner, self.selected.?)) {
                found = true;
                break;
            };
            if (!found) self.selected = null;
            if (!self.local_selected and self.selected == null) {
                if (self.local_matches) {
                    self.local_selected = true;
                } else if (self.matches.items.len > 0) {
                    self.selected = self.source.?.assets[self.matches.items[0]].owner;
                }
            }
            self.primary_hint.set(if (self.local_selected) "打开本地终端（Enter）" else "连接所选主机（Enter）");
            self.primary_label.set(if (self.local_selected) "打开本地终端" else "连接");
            self.secondary_label.set("新建主机配置");
            self.disabled.set(self.selected == null and !self.local_selected);
            try self.rebuildRows();
        } else {
            const parts = splitTarget(query);
            self.host_value.set(parts.host);
            self.port_value.set(parts.port);
            self.user_value.set(parts.user);
            const invalid = self.mode == .invalid;
            const invalid_port = invalid and invalidPort(parts);
            self.port_error.setDisplay(if (invalid_port) .flex else .none);
            self.port_error.setTextColor(self.colors.danger_ink);
            self.port_input.node.setBorderWidth(if (invalid_port) 1 else 0);
            self.port_input.node.setBorderColor(if (invalid_port) self.colors.danger else ui.Color.TRANSPARENT);
            self.notice.setTextColor(if (invalid) self.colors.danger_ink else self.colors.fg_2);
            try self.notice.setTextContent(self.cx.allocator, if (invalid_port) "" else if (invalid) "请输入登录用户和有效的目标地址。" else "临时连接，不保存主机配置。");
            self.primary_hint.set("连接临时目标（Enter）。默认直连并先尝试 SSH Agent；需要凭据时继续认证。");
            self.primary_label.set("连接临时目标");
            self.secondary_label.set(if (invalid) "修改输入" else "保存为主机配置");
            self.disabled.set(invalid);
        }
        const no_match = self.mode == .saved and self.resultCount() == 0;
        self.primary_hint_enabled.set(!no_match);
        const searching = std.mem.trim(u8, query, " \t\r\n").len > 0;
        self.empty_icon.setDisplay(if (searching) .none else .flex);
        self.empty_search_icon.setDisplay(if (searching) .flex else .none);
        try self.empty_title.setTextContent(self.cx.allocator, if (searching) "未找到匹配的主机" else "输入 SSH 地址，直接连接");
        self.clear.setDisplay(if (searching) .flex else .none);
        self.input.input_container.setStyleInline(self.cx.allocator, S.inputContent(36, searching));
        self.saved_area.setDisplay(if (self.mode == .saved and !no_match) .flex else .none);
        self.empty_area.setDisplay(if (no_match) .flex else .none);
        self.notice.setDisplay(if (self.mode == .saved) .none else .flex);
        self.leading_spacer.setDisplay(if (no_match) .flex else .none);
        self.middle_spacer.setDisplay(if (no_match) .none else .flex);
        if (no_match) {
            self.primary_hint.set("新建主机配置");
            self.primary_label.set("新建主机配置");
            self.secondary_label.set("关闭");
            self.disabled.set(false);
        }
        var primary_style = S.button(true, if (no_match or self.local_selected) 104 else if (self.mode == .saved) 72 else 96);
        primary_style.opacity = if (self.disabled.peek()) 0.45 else 1;
        self.primary.setStyleInline(self.cx.allocator, primary_style);
        self.secondary_icon.setDisplay(if (self.mode == .saved) .flex else .none);
        self.secondary.setStyleInline(self.cx.allocator, S.button(false, if (self.mode == .invalid) 52 else if (self.mode == .temporary) 88 else 100));
        self.secondary.setDisplay(if (no_match) .none else .flex);
        self.dirty = false;
        self.chrome.markLayoutDirty();
    }
    fn resultCount(self: *const View) usize {
        return self.matches.items.len + @intFromBool(self.local_matches);
    }
    fn localClicked(self: *View) void {
        if (!self.isOpen() or self.dirty or !self.local_matches) return;
        self.local_selected = true;
        self.selected = null;
        self.activate();
    }
    fn rebuildRows(self: *View) !void {
        const restore_input = if (self.cx.focused_node) |node| find(self.scroll.content, node.id) != null else false;
        self.row_icons.clearRetainingCapacity();
        for (self.scroll.content.children.items) |node| self.cx.invalidateReferencesTo(node);
        if (self.row_scope) |scope| scope.dispose();
        self.row_scope = null;
        while (self.scroll.content.children.items.len > 0) {
            const node = self.scroll.content.children.items[self.scroll.content.children.items.len - 1];
            self.cx.detachChild(self.scroll.content, node);
            self.cx.destroyDetached(node);
        }
        const scope = try self.scope.childScope();
        self.row_scope = scope;
        if (self.local_matches) {
            const node = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = "本地终端", .base_style = S.row(self.local_selected), .hover_style = ui.BoxStyle{ .background = if (self.local_selected) S.selectedFill() else S.theme.popupAction() }, .on_click = self.cx.on(View, self, localClicked) }).mount(scope, self.cx);
            node.meta.ownership.meta.test_id = "quick.local";
            try self.scroll.content.appendChild(self.cx.allocator, node);
            const content = try ui.box(self.cx, S.rowContent(), .{});
            try node.appendChild(self.cx.allocator, content);
            const local_icon = try ui.iconTint(self.cx, session_icon.resolve(.local), ui.Color.WHITE, .{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .flex_shrink = 0 });
            local_icon.meta.ownership.meta.test_id = "quick.local.icon";
            session_icon.refreshHostTint(local_icon);
            try self.row_icons.append(self.cx.allocator, local_icon);
            try content.appendChild(self.cx.allocator, local_icon);
            const labels = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 34 }, .flex = 1, .direction = .column, .min_width = 0 }, .{});
            try content.appendChild(self.cx.allocator, labels);
            const name = try label(self.cx, labels, "本地终端", 13, 600, false);
            name.setStyleInline(self.cx.allocator, S.line(18));
            const detail = try label(self.cx, labels, "本机 · zsh", 11, 400, true);
            detail.setStyleInline(self.cx.allocator, S.line(16));
            if (self.local_selected) try self.appendCheck(content);
        }

        for (self.matches.items) |index| {
            const asset = self.source.?.assets[index];
            const selected = self.selected != null and std.meta.eql(self.selected.?, asset.owner);
            const cell = try scope.createState(Row, .{ .view = self, .owner = asset.owner, .generation = self.generation });
            const node = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = try scope.createText(asset.name, .{}), .base_style = S.row(selected), .hover_style = ui.BoxStyle{ .background = if (selected) S.selectedFill() else S.theme.popupAction() }, .on_click = self.cx.on(Row, cell, Row.select) }).mount(scope, self.cx);
            node.meta.ownership.meta.test_id = "quick.saved.row";
            try self.scroll.content.appendChild(self.cx.allocator, node);
            const content = try ui.box(self.cx, S.rowContent(), .{});
            try node.appendChild(self.cx.allocator, content);
            const icon = try ui.iconTint(self.cx, asset.icon orelse session_icon.forOs(asset.os) orelse (if (asset.protocol == .sftp) ui.icons.folder_open else ui.icons.server), S.theme.current().fg_2, .{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .flex_shrink = 0 });
            icon.meta.ownership.meta.test_id = "quick.saved.icon";
            session_icon.refreshHostTint(icon);
            try self.row_icons.append(self.cx.allocator, icon);
            try content.appendChild(self.cx.allocator, icon);
            const labels = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 34 }, .flex = 1, .direction = .column, .min_width = 0 }, .{});
            try content.appendChild(self.cx.allocator, labels);
            const name = try label(self.cx, labels, asset.name, 12.5, 600, false);
            name.meta.ownership.meta.test_id = "quick.saved.name";
            name.setStyleInline(self.cx.allocator, S.line(18));
            if (name.getText()) |old| {
                var next = old;
                next.line_height = 18.0 / 12.5;
                name.setText(next);
            }
            const legacy_endpoint = if (asset.endpoint == null) try std.fmt.allocPrint(self.cx.allocator, "{s}@{s}:{d}", .{ asset.user, asset.host, asset.port }) else null;
            defer if (legacy_endpoint) |text| self.cx.allocator.free(text);
            const endpoint = asset.endpoint orelse legacy_endpoint.?;
            const detail = try label(self.cx, labels, endpoint, 11, 400, true);
            detail.setTextColor(if (selected) ui.Color.lerp(S.theme.current().fg_2, S.theme.current().fg_1, 0.12) else S.theme.current().fg_2);
            detail.meta.ownership.meta.test_id = "quick.saved.endpoint";
            detail.setStyleInline(self.cx.allocator, S.line(16));
            if (detail.getText()) |old| {
                var next = old;
                next.use_monospace_font = true;
                next.line_height = 16.0 / 11.0;
                detail.setText(next);
            }
            if (asset.hops > 0) {
                const hops = try std.fmt.allocPrint(self.cx.allocator, "{d} 跳", .{asset.hops});
                defer self.cx.allocator.free(hops);
                const chip = try ui.box(self.cx, S.route(), .{});
                try content.appendChild(self.cx.allocator, chip);
                const route = try label(self.cx, chip, hops, 10.5, 500, true);
                route.setStyleInline(self.cx.allocator, .{ .width = .{ .px = 28 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
            }
            if (selected) try self.appendCheck(content);
        }
        const count = @max(@as(usize, 1), @min(@as(usize, 3), self.resultCount()));
        const height = @as(f32, @floatFromInt(count)) * S.row_height + @as(f32, @floatFromInt(count - 1)) * S.row_gap;
        self.scroll.container.setStyleInline(self.cx.allocator, .{ .height = .{ .px = height } });
        if (self.local_selected) ui.widgets.setScrollY(self.scroll.state, self.scroll.content, 0);
        if (self.selected) |owner| for (self.matches.items, 0..) |index, rank| if (std.meta.eql(owner, self.source.?.assets[index].owner)) {
            const top = @as(f32, @floatFromInt(rank + @intFromBool(self.local_matches))) * (S.row_height + S.row_gap);
            var scroll_y = self.scroll.state.scroll_y;
            if (top < scroll_y) scroll_y = top;
            if (top + S.row_height > scroll_y + height) scroll_y = top + S.row_height - height;
            ui.widgets.setScrollY(self.scroll.state, self.scroll.content, scroll_y);
            break;
        };
        if (restore_input) self.cx.setFocus(self.input.input_container);
    }
    fn appendCheck(self: *View, content: *ui.Node) !void {
        try content.appendChild(self.cx.allocator, try S.theme.icon(self.cx, ui.icons.check, "accent_ink", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
    }
    fn invalidate(self: *View) void {
        self.dirty = true;
        self.cx.requestRedraw();
    }
    fn retheme(self: *View) void {
        S.repaint(self.chrome, self.colors);
        self.colors = S.theme.current();
        self.chrome.setStyleInline(self.cx.allocator, S.panel());
        self.footer.setStyleInline(self.cx.allocator, S.footer());
        inline for (.{ "input", "host_input", "port_input", "user_input" }) |field_name| {
            const input = &@field(self, field_name);
            input.node.setStyleInline(self.cx.allocator, S.input(if (std.mem.eql(u8, field_name, "input")) 36 else 32));
            input.state.tokens = self.cx.tokens;
            input.state.dirty = true;
        }
        self.failure.setTextColor(self.colors.danger_ink);
        self.paint_version = self.cx.theme_version;
        self.invalidate();
    }
    fn paintInputFocus(self: *View) void {
        @import("search_glass.zig").paint(self.input.node, self.cx.allocator, self.input.state.focused);
        inline for (.{ "host_input", "port_input", "user_input" }) |field_name| {
            const input = &@field(self, field_name);
            const background = if (input.node == self.port_input.node and self.port_error.style.display != .none) self.colors.danger.withAlpha(18) else if (input.state.focused) S.theme.states().focus else S.theme.popupInset();
            if (!ui.Color.eql(input.node.getBackground(), background)) input.node.setBackground(background);
        }
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.isOpen()) return .done;
        if (self.paint_version != self.cx.theme_version) self.retheme();
        self.paintInputFocus();
        if (!self.dirty) return .done;
        self.flush() catch |err| {
            self.fail(err);
            self.dirty = false;
            return .done;
        };
        return .needs_layout;
    }
    fn openChanged(self: *View, open: bool) void {
        if (!open and !self.closing) {
            self.restoreFocus();
            if (self.callbacks.closed) |closed| closed(self.callbacks.context);
        }
    }
    fn restoreFocus(self: *View) void {
        if (self.focus_return) |id| if (find(self.cx.root orelse return, id)) |node| self.cx.setFocus(node);
    }
    fn anchor(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *View = @ptrCast(@alignCast(raw));
        const width = @min(S.width, self.cx.viewport.width - 16);
        return .{ .x = @max(@as(f32, 8), (self.cx.viewport.width - width) / 2), .y = @min(@as(f32, 90), @max(@as(f32, 8), self.cx.viewport.height - 374)), .w = width, .h = 0 };
    }
    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw orelse return .ignored));
        return if (event == .key_down) self.handleKey(event.key_down.key) else .ignored;
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        if (self.source) |*source| source.arena.deinit();
        self.matches.deinit(self.cx.allocator);
        self.row_icons.deinit(self.cx.allocator);
        self.cx.allocator.destroy(self);
    }
};
const Row = struct {
    view: *View,
    owner: identity.AssetOwner,
    generation: u64,
    fn select(self: *Row) void {
        if (!self.view.isOpen() or self.view.dirty or self.view.generation != self.generation) return;
        for (self.view.matches.items) |index| if (std.meta.eql(self.owner, self.view.source.?.assets[index].owner)) {
            self.view.local_selected = false;
            self.view.selected = self.owner;
            self.view.activate();
            return;
        };
    }
};
fn label(cx: *ui.Cx, parent: *ui.Node, content: []const u8, size: f32, weight: u16, secondary: bool) !*ui.Node {
    const node = try ui.text(cx, "", S.text(size, weight, secondary));
    try node.setTextContent(cx.allocator, content);
    try parent.appendChild(cx.allocator, node);
    return node;
}
fn tune(cx: *ui.Cx, input: *ui.widgets.input.InputResult, height: f32, size: f32) void {
    input.input_container.setStyleInline(cx.allocator, S.inputContent(height, false));
    input.node.setStyleInline(cx.allocator, S.input(height));
    input.state.font_size = size;
    input.state.line_height = if (height == 36) 20 else 18;
    input.state.char_width = size * 0.6;
    input.state.dirty = true;
}
fn contains(text: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(query, text[i..][0..query.len])) return true;
    return false;
}
fn matchesAsset(asset: SavedAsset, query: []const u8) bool {
    return contains(asset.name, query) or contains(asset.host, query) or contains(asset.user, query) or contains(asset.group orelse "", query) or contains(asset.endpoint orelse "", query);
}
fn splitTarget(query: []const u8) Parts {
    const value = if (std.mem.startsWith(u8, query, "ssh ")) query[4..] else query;
    const at = std.mem.indexOfScalar(u8, value, '@') orelse return .{ .host = value };
    var parts: Parts = .{ .user = value[0..at], .host = value[at + 1 ..] };
    if (std.mem.startsWith(u8, parts.host, "[")) {
        const close = std.mem.indexOfScalar(u8, parts.host, ']') orelse return parts;
        const suffix = parts.host[close + 1 ..];
        parts.host = parts.host[1..close];
        if (std.mem.startsWith(u8, suffix, ":")) parts.port = suffix[1..];
    } else if (std.mem.indexOfScalar(u8, parts.host, ':')) |colon| {
        parts.port = parts.host[colon + 1 ..];
        parts.host = parts.host[0..colon];
    }
    return parts;
}
fn invalidPort(parts: Parts) bool {
    const port = std.fmt.parseInt(u16, parts.port, 10) catch return true;
    return port == 0;
}
fn iconId(asset: ?ui.SvgAsset) ?u16 {
    return if (asset) |value| value.icon_id else null;
}
fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}
fn sameAsset(a: SavedAsset, b: SavedAsset) bool {
    return std.meta.eql(a.owner, b.owner) and
        a.os == b.os and
        a.protocol == b.protocol and
        a.port == b.port and
        a.hops == b.hops and
        iconId(a.icon) == iconId(b.icon) and
        std.mem.eql(u8, a.name, b.name) and
        std.mem.eql(u8, a.host, b.host) and
        std.mem.eql(u8, a.user, b.user) and
        optionalEql(a.endpoint, b.endpoint) and
        optionalEql(a.group, b.group);
}
fn find(node: *ui.Node, id: u32) ?*ui.Node {
    if (node.id == id) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}
