//! The tab + menu opens local, recent saved sessions, Quick Connect and creation wizards.
const std = @import("std");
const ui = @import("ui");
const S = @import("session_menu_styles.zig");
const session_icon = @import("session_icon.zig");
const quick_connect_icon = @import("quick_connect_icon.zig");
const identity = @import("../host/identity.zig");
pub const Saved = struct { owner: identity.AssetOwner, name: []const u8, icon: ui.SvgAsset };

/// Projects saved entries onto connection recency: only owners present in
/// `recency` (most recent first) are emitted, newest first. Hosts that were
/// never opened are NOT padded in — the menu lists real recent connections
/// only. An owner appears at most once even if `recency` repeats it, and a
/// recency id that no longer resolves to a saved entry is skipped.
pub fn recentEntries(allocator: std.mem.Allocator, entries: []const Saved, recency: []const identity.AssetOwner) ![]Saved {
    var ordered: std.ArrayList(Saved) = .empty;
    errdefer ordered.deinit(allocator);
    try ordered.ensureTotalCapacity(allocator, @min(entries.len, recency.len));
    for (recency) |owner| {
        for (entries) |entry| {
            if (entry.owner.id != owner.id) continue;
            if (!hasOwner(ordered.items, entry.owner.id)) ordered.appendAssumeCapacity(entry);
            break;
        }
    }
    return ordered.toOwnedSlice(allocator);
}

fn hasOwner(items: []const Saved, id: identity.ConnectionId) bool {
    for (items) |item| if (item.owner.id == id) return true;
    return false;
}

pub const Callbacks = struct {
    context: *anyopaque,
    new_profile: *const fn (*anyopaque) void,
    quick: *const fn (*anyopaque) void,
    local: ?*const fn (*anyopaque) void = null,
    new_sftp: ?*const fn (*anyopaque) void = null,
    new_kvm: ?*const fn (*anyopaque) void = null,
    notes: ?*const fn (*anyopaque) void = null,
    new_web: *const fn (*anyopaque) void,
    saved: ?*const fn (*anyopaque, identity.AssetOwner) void = null,
};
const Action = enum(usize) { local, quick, new_profile, new_sftp, new_kvm, new_web, notes };
const labels = [_][]const u8{ "本地终端", "快速连接…", "新建主机", "新建 SFTP", "新建 KVM", "新建浏览器", "我的笔记" };
const ids = [_][]const u8{ "session.menu.local", "session.menu.quick", "session.menu.new_profile", "session.menu.new_sftp", "session.menu.new_kvm", "session.menu.new_web", "session.menu.notes" };

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    callbacks: Callbacks,
    root: *ui.Node = undefined,
    chrome: *ui.Node = undefined,
    open: *ui.Signal(bool),
    hover_style: *ui.Signal(?ui.BoxStyle),
    anchor_id: ?u32 = null,
    selected: Action = .local,
    chosen: bool = false,
    paint_revision: u32 = 0,
    buttons: [labels.len]*ui.Node = undefined,
    highlights: [labels.len]*ui.Node = undefined,
    labels: [labels.len]*ui.Node = undefined,
    icons: [labels.len]*ui.Node = undefined,
    quick_shortcut: *ui.Node = undefined,
    separator: *ui.Node = undefined,
    saved_area: *ui.Node = undefined,
    saved_content: *ui.Node = undefined,
    saved_scroll: *ui.widgets.scroll_area.ScrollState = undefined,
    saved_scope: ?*ui.Scope = null,
    saved_rows: std.ArrayList(SavedRow) = .empty,
    selected_saved: ?usize = null,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const self = try cx.allocator.create(View);
        var adopted = false;
        errdefer if (!adopted) cx.allocator.destroy(self);
        self.* = .{ .cx = cx, .scope = scope, .callbacks = callbacks, .open = try scope.createSignal(bool, false), .hover_style = try scope.createSignal(?ui.BoxStyle, .{ .background = S.theme.states().hover }) };
        try scope.onCleanup(View, self, cleanup);
        adopted = true;
        const popup = try ui.widgets.Popover(.{ .open = self.open, .group = @import("floating_surface.zig").workspace_popup, .trigger = .manual, .anchor = .{ .virtual = .{ .ctx = self, .getRect = anchorRect } }, .position = .bottom_start, .width = S.width, .max_width = S.width, .offset = .{ .static = 0 }, .viewport_padding = 8, .constrain_width_to_viewport = true, .shift_main_axis = true, .size_policy = .fit_content, .close_on_escape = true, .on_open_change = cx.on(View, self, openChanged) }).mount(scope, cx);
        self.scope = popup.scope;
        self.root = popup.wrapper;
        self.chrome = popup.chrome;
        self.chrome.setStyleInline(cx.allocator, S.menuPanel(false));
        self.chrome.meta.ownership.meta.test_id = "session.menu";
        self.chrome.behavior.interaction.a11y = .{ .role = .menu, .label = "新建会话" };
        self.chrome.behavior.events.capture_context = self;
        self.chrome.behavior.events.on_event_capture = onEvent;
        const icons = [_]ui.SvgAsset{ session_icon.resolve(.local), quick_connect_icon.asset, ui.icons.server, ui.icons.folder, ui.icons.monitor, ui.icons.globe, session_icon.notes() };
        for (labels, 0..) |label, index| {
            if (index == @backingInt(Action.quick)) {
                const area = try ui.widgets.ScrollArea(.{}).mount(self.scope, cx);
                area.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = S.row_height }, .max_height = 3 * S.row_height, .flex_shrink = 0 });
                area.content.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column });
                self.saved_scroll = area.state;
                self.saved_area = area.container;
                self.saved_content = area.content;
                try popup.content.appendChild(cx.allocator, area.container);
            }
            if (index == @backingInt(Action.new_profile)) {
                self.separator = try ui.box(cx, S.separator(false), .{});
                try popup.content.appendChild(cx.allocator, self.separator);
            }
            const action = try self.scope.createState(Row, .{ .view = self, .action = @fromBackingInt(@intCast(index)) });
            const node = try ui.widgets.Button(.{ .a11y_label = label, .variant = .ghost, .disabled = index == 0 and callbacks.local == null, .base_style = S.actionRow(index == 0), .hover_style = self.hover_style, .on_click = cx.on(Row, action, Row.choose) }).mount(self.scope, cx);
            for (node.children.items) |child| child.setDisplay(.none);
            node.setStyleInline(cx.allocator, S.actionRow(index == 0));
            if (action.action == .notes and callbacks.notes == null) node.setDisplay(.none);
            @import("sidebar_view.zig").setFocusRing(node);
            node.meta.ownership.meta.test_id = ids[index];
            if (node.behavior.interaction.a11y) |*a| a.role = .menuitem;
            self.buttons[index] = node;
            const highlight = try ui.box(cx, S.highlight(), .{});
            highlight.meta.ownership.meta.component_name = "GlassHighlight";
            try node.appendChild(cx.allocator, highlight);
            self.highlights[index] = highlight;
            const content = try ui.box(cx, S.rowContent(), .{});
            const initial_tint = if (action.action == .quick) S.theme.current().accent else session_icon.glyphInk(icons[index]);
            self.icons[index] = try ui.iconTint(cx, icons[index], initial_tint, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
            if (action.action != .quick) session_icon.refreshHostTint(self.icons[index]);
            try content.appendChild(cx.allocator, self.icons[index]);
            self.labels[index] = try ui.text(cx, label, S.label());
            self.labels[index].setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0, .flex = 1 });
            try content.appendChild(cx.allocator, self.labels[index]);
            if (action.action == .quick) {
                self.quick_shortcut = try ui.text(cx, "⌘T", S.shortcut());
                self.quick_shortcut.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
                self.quick_shortcut.meta.ownership.meta.test_id = "session.menu.quick.shortcut";
                try content.appendChild(cx.allocator, self.quick_shortcut);
            }
            try node.appendChild(cx.allocator, content);
            try popup.content.appendChild(cx.allocator, node);
        }
        try self.setSaved(&.{});
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }
    pub fn setQuickShortcut(self: *View, text: []const u8) !void {
        try self.quick_shortcut.setTextContent(self.cx.allocator, text);
        self.quick_shortcut.setDisplay(if (text.len == 0) .none else .flex);
    }
    pub fn show(self: *View, anchor: *ui.Node) !void {
        self.anchor_id = anchor.id;
        self.chosen = false;
        if (self.callbacks.local != null) {
            self.selected = .local;
            self.selected_saved = null;
        } else if (self.saved_rows.items.len > 0) {
            self.selected = .quick;
            self.selected_saved = 0;
        } else {
            self.selected = .quick;
            self.selected_saved = null;
        }
        self.retheme();
        self.open.set(true);
        if (self.selected_saved) |i| {
            self.cx.setFocus(self.saved_rows.items[i].button);
        } else {
            self.cx.setFocus(self.buttons[@backingInt(self.selected)]);
        }
        self.cx.requestRedraw();
    }
    pub fn hide(self: *View) void {
        self.open.set(false);
        self.restoreFocus();
        self.cx.requestRedraw();
    }
    pub fn isOpen(self: *const View) bool {
        return self.open.peek();
    }
    pub fn handleKey(self: *View, key: ui.events.KeyCode) ui.events.EventResult {
        if (!self.isOpen()) return .ignored;
        switch (key) {
            .escape => self.hide(),
            .up, .down => {
                const extras = self.saved_rows.items.len;
                const total = extras + labels.len - @as(usize, @intFromBool(self.callbacks.notes == null));
                const current = if (self.selected_saved) |i| i + 1 else if (self.selected == .local) 0 else extras + @backingInt(self.selected);
                var next = if (key == .down) (current + 1) % total else (current + total - 1) % total;
                if (next == 0 and self.callbacks.local == null) next = if (key == .down) 1 else total - 1;
                self.selected_saved = if (next > 0 and next <= extras) next - 1 else null;
                if (self.selected_saved) |i| {
                    self.cx.setFocus(self.saved_rows.items[i].button);
                } else {
                    self.selected = if (next == 0) .local else @fromBackingInt(next - extras);
                    self.cx.setFocus(self.buttons[@backingInt(self.selected)]);
                }
                self.paintSelection();
            },
            .@"return", .space => if (self.selected_saved) |i| self.activateSaved(self.saved_rows.items[i].owner) else self.activate(self.selected),
            else => return .ignored,
        }
        return .stop;
    }
    fn activate(self: *View, action: Action) void {
        if (!self.isOpen() or self.chosen or (action == .local and self.callbacks.local == null) or (action == .notes and self.callbacks.notes == null)) return;
        self.chosen = true;
        self.hide();
        switch (action) {
            .local => self.callbacks.local.?(self.callbacks.context),
            .quick => self.callbacks.quick(self.callbacks.context),
            .new_profile => self.callbacks.new_profile(self.callbacks.context),
            .new_sftp => if (self.callbacks.new_sftp) |create| create(self.callbacks.context),
            .new_kvm => if (self.callbacks.new_kvm) |create| create(self.callbacks.context),
            .notes => self.callbacks.notes.?(self.callbacks.context),
            .new_web => self.callbacks.new_web(self.callbacks.context),
        }
    }
    fn paintSelection(self: *View) void {
        for (self.saved_rows.items, 0..) |row, index| {
            const selected = self.selected_saved == index;
            if (row.style) |style| style.set(S.rowSelected(selected));
            if (row.hover) |hover| hover.set(S.rowHover(selected));
            if (row.button.behavior.interaction.a11y) |*a11y| a11y.selected = selected;
        }
        for (self.highlights, 0..) |highlight, index| {
            highlight.setStyleInline(self.cx.allocator, S.highlight());
            highlight.setDisplay(if (self.selected_saved == null and index == @backingInt(self.selected)) .flex else .none);
        }
    }
    pub fn setSaved(self: *View, entries: []const Saved) !void {
        // Called before opening, never from one of the rows being replaced.
        self.selected_saved = null;
        while (self.saved_content.children.items.len > 0) {
            const child = self.saved_content.children.items[self.saved_content.children.items.len - 1];
            self.cx.detachChild(self.saved_content, child);
            self.cx.freeNode(child);
        }
        if (self.saved_scope) |scope| scope.dispose();
        self.saved_scope = try self.scope.childScope();
        const scope = self.saved_scope.?;
        self.saved_rows.clearRetainingCapacity();
        self.saved_scroll.scroll_y = 0;
        self.saved_content.setStyle(self.cx.allocator, .translate_y, 0);
        for (entries[0..@min(entries.len, 3)]) |entry| {
            const action = try scope.createState(SavedAction, .{ .view = self, .owner = entry.owner });
            const style = try scope.createSignal(ui.BoxStyle, S.rowSelected(false));
            const hover = try scope.createSignal(?ui.BoxStyle, S.rowHover(false));
            // The signal carries the full row style: an inline layer here would sit above
            // the element layer and erase the selected face again.
            const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = entry.name, .base_style = style, .hover_style = hover, .on_click = self.cx.on(SavedAction, action, SavedAction.choose) }).mount(scope, self.cx);
            @import("sidebar_view.zig").setFocusRing(button);
            for (button.children.items) |child| child.setDisplay(.none);
            button.meta.ownership.meta.test_id = "session.menu.saved";
            if (button.behavior.interaction.a11y) |*a| a.role = .menuitem;
            const content = try ui.box(self.cx, S.rowContent(), .{});
            const icon = try ui.iconTint(self.cx, entry.icon, session_icon.glyphInk(entry.icon), .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
            session_icon.refreshHostTint(icon);
            const label = try ui.text(self.cx, entry.name, S.label());
            try label.setTextContent(self.cx.allocator, entry.name);
            label.setStyleInline(self.cx.allocator, .{ .width = .fill(), .min_width = 0, .flex = 1 });
            try content.appendChild(self.cx.allocator, icon);
            try content.appendChild(self.cx.allocator, label);
            try button.appendChild(self.cx.allocator, content);
            try self.saved_content.appendChild(self.cx.allocator, button);
            try self.saved_rows.append(self.cx.allocator, .{ .owner = entry.owner, .button = button, .label = label, .icon = icon, .style = style, .hover = hover });
        }
        self.saved_area.setDisplay(if (entries.len == 0) .none else .flex);
        self.saved_area.setStyle(self.cx.allocator, .height, .{ .px = @as(f32, @floatFromInt(self.saved_rows.items.len)) * S.row_height });
    }
    fn activateSaved(self: *View, owner: identity.AssetOwner) void {
        if (!self.isOpen() or self.chosen) return;
        const callback = self.callbacks.saved orelse return;
        self.chosen = true;
        self.hide();
        callback(self.callbacks.context, owner);
    }
    fn retheme(self: *View) void {
        const colors = S.theme.current();
        self.chrome.setStyleInline(self.cx.allocator, S.menuPanel(false));
        self.hover_style.set(.{ .background = S.theme.states().hover });
        self.separator.setBackground(colors.border);
        self.quick_shortcut.setTextColor(colors.fg_2);
        for (self.labels, self.icons, 0..) |label, icon, index| {
            label.setTextColor(colors.fg_1);
            if (index == @backingInt(Action.quick)) {
                _ = icon.setTint(colors.accent);
            } else {
                session_icon.refreshHostTint(icon);
            }
        }
        for (self.saved_rows.items) |row| {
            row.label.setTextColor(colors.fg_1);
            session_icon.refreshHostTint(row.icon);
        }
        self.paintSelection();
        self.paint_revision = self.cx.theme_version;
    }
    fn openChanged(self: *View, open: bool) void {
        if (!open) self.restoreFocus();
    }
    fn restoreFocus(self: *View) void {
        if (self.anchorNode()) |node| self.cx.setFocus(node);
    }
    fn anchorNode(self: *View) ?*ui.Node {
        return find(self.cx.root orelse return null, self.anchor_id orelse return null);
    }
    fn anchorRect(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *View = @ptrCast(@alignCast(raw));
        const r = (self.anchorNode() orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 }).globalRect();
        const shell = @import("shell_styles.zig");
        const metrics = shell.layoutMetrics();
        return .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(r.h, metrics.outer + shell.title_height + metrics.title_gap - r.y) };
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.isOpen()) return .done;
        if (self.anchorNode() == null) self.hide() else if (self.paint_revision != self.cx.theme_version) self.retheme();
        return .done;
    }
    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw orelse return .ignored));
        return if (event == .key_down) self.handleKey(event.key_down.key) else .ignored;
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        self.saved_rows.deinit(self.cx.allocator);
        self.cx.allocator.destroy(self);
    }
};
/// Selection paint travels through these signals: the ghost recipe resolves
/// hover above `base`, so an imperative setBackground is erased on leave.
const SavedRow = struct { owner: identity.AssetOwner, button: *ui.Node, label: *ui.Node, icon: *ui.Node, style: ?*ui.Signal(ui.BoxStyle) = null, hover: ?*ui.Signal(?ui.BoxStyle) = null };
const SavedAction = struct {
    view: *View,
    owner: identity.AssetOwner,
    fn choose(self: *SavedAction) void {
        self.view.activateSaved(self.owner);
    }
};
const Row = struct {
    view: *View,
    action: Action,
    fn choose(self: *Row) void {
        self.view.activate(self.action);
    }
};
fn find(node: *ui.Node, id: u32) ?*ui.Node {
    if (node.id == id) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}

const Probe = struct {
    local: usize = 0,
    quick: usize = 0,
    saved: usize = 0,
    kvm: usize = 0,
    web: usize = 0,
    notes: usize = 0,
    fn onNotes(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.notes += 1;
    }
    fn onWeb(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.web += 1;
    }
    fn onKvm(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.kvm += 1;
    }
    fn onLocal(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.local += 1;
    }
    fn onQuick(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.quick += 1;
    }
    fn onSaved(raw: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.saved += 1;
    }
};
test "new session menu maps each creation command once and restores focus" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const anchor = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } }, .{});
    anchor.behavior.interaction.focusable = true;
    try cx.root.?.appendChild(cx.allocator, anchor);
    var probe: Probe = .{};
    const view = try View.mount(cx, scope, .{ .context = &probe, .local = Probe.onLocal, .quick = Probe.onQuick, .new_profile = Probe.onSaved, .new_kvm = Probe.onKvm, .new_web = Probe.onWeb });
    try cx.root.?.appendChild(cx.allocator, view.root);
    try std.testing.expectEqual(session_icon.resolve(.local).icon_id.?, view.icons[@backingInt(Action.local)].getIcon().?.icon_id);
    try std.testing.expectEqual(quick_connect_icon.asset.icon_id.?, view.icons[@backingInt(Action.quick)].getIcon().?.icon_id);
    for ([_]Action{ .local, .quick, .new_profile, .new_sftp, .new_kvm, .new_web }) |action| {
        try view.show(anchor);
        view.selected = action;
        _ = view.handleKey(.@"return");
        _ = view.handleKey(.@"return");
        try std.testing.expect(!view.isOpen());
        try std.testing.expect(cx.focused_node == anchor);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.local);
    try std.testing.expectEqual(@as(usize, 1), probe.quick);
    try std.testing.expectEqual(@as(usize, 1), probe.kvm);
    try std.testing.expectEqual(@as(usize, 1), probe.saved);
    try view.show(anchor);
    _ = view.handleKey(.up);
    try std.testing.expectEqual(Action.new_web, view.selected);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.local, view.selected);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.quick, view.selected);
    _ = view.handleKey(.up);
    _ = view.handleKey(.up);
    _ = view.handleKey(.@"return");
    try std.testing.expectEqual(@as(usize, 2), probe.web);
    try view.show(anchor);
    _ = view.handleKey(.escape);
    try std.testing.expectEqual(@as(usize, 1), probe.local);
    const old_theme = S.theme.currentName();
    defer S.theme.select(old_theme);
    try view.show(anchor);
    const retained_id = view.chrome.id;
    S.theme.select(if (old_theme == .dark) .light else .dark);
    cx.setTheme(S.theme.widgetTheme(S.theme.currentName()));
    view.retheme();
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqual(retained_id, view.chrome.id);
    try std.testing.expect(view.isOpen());
    try std.testing.expectEqual(S.theme.states().hover, view.hover_style.get().?.background.?);
    try std.testing.expectEqual(@as(usize, 1), probe.local);
    for ([_]S.theme.Name{ .light, .dark }) |target| {
        S.theme.select(target);
        cx.setTheme(S.theme.widgetTheme(target));
        view.retheme();
        cx.layout();
        _ = cx.render();
        for (view.labels) |label| try std.testing.expectEqual(S.theme.current().fg_1, label.getText().?.color);
        try std.testing.expectEqual(S.theme.current().accent, view.icons[@backingInt(Action.quick)].getIcon().?.tint);
        try std.testing.expectEqual(ui.Color.WHITE, view.icons[@backingInt(Action.local)].getIcon().?.tint);
        try std.testing.expectEqual(ui.Color.WHITE, view.icons[@backingInt(Action.notes)].getIcon().?.tint);
        try std.testing.expectEqual(S.theme.states().hover, view.hover_style.get().?.background.?);
    }
    view.hide();
    view.callbacks.notes = Probe.onNotes;
    view.buttons[@backingInt(Action.notes)].setDisplay(.flex);
    try view.show(anchor);
    _ = view.handleKey(.up);
    try std.testing.expectEqual(Action.notes, view.selected);
    _ = view.handleKey(.@"return");
    try std.testing.expectEqual(@as(usize, 1), probe.notes);
    try std.testing.expect(cx.focused_node == anchor);
}
test "new session menu skips unavailable local command and clamps compact menu" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .justify = .end, .direction = .row }, .{});
    const anchor = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } }, .{});
    try cx.root.?.appendChild(cx.allocator, anchor);
    var probe: Probe = .{};
    const view = try View.mount(cx, scope, .{ .context = &probe, .quick = Probe.onQuick, .new_profile = Probe.onSaved, .new_kvm = Probe.onKvm, .new_web = Probe.onWeb });
    try cx.root.?.appendChild(cx.allocator, view.root);
    try view.show(anchor);
    try std.testing.expectEqual(Action.quick, view.selected);
    _ = view.handleKey(.up);
    try std.testing.expectEqual(Action.new_web, view.selected);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.quick, view.selected);
    view.activate(.local);
    try std.testing.expect(view.isOpen());
    try cx.setTestFrameStep(100);
    for (0..8) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    const r = view.chrome.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 240), r.w, 0.5);
    try std.testing.expect(r.h > 150 and r.h < 300);
    try std.testing.expect(r.x >= 8 and r.x + r.w <= 852.5);
}

test "saved session menu refreshes rows, exposes Quick Connect shortcut and captures stable owner" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const anchor = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } }, .{});
    try cx.root.?.appendChild(cx.allocator, anchor);
    const Capture = struct {
        owner: ?identity.AssetOwner = null,
        quick_count: usize = 0,
        fn connect(raw: *anyopaque, owner: identity.AssetOwner) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.owner = owner;
        }
        fn quick(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.quick_count += 1;
        }
        fn noop(_: *anyopaque) void {}
    };
    var capture: Capture = .{};
    const view = try View.mount(cx, scope, .{ .context = &capture, .local = Capture.noop, .quick = Capture.quick, .new_profile = Capture.noop, .new_web = Capture.noop, .saved = Capture.connect });
    try cx.root.?.appendChild(cx.allocator, view.root);
    try view.setQuickShortcut("⌘T");
    try std.testing.expectEqualStrings("⌘T", view.quick_shortcut.getText().?.content);
    try std.testing.expect(view.quick_shortcut.style.display == .flex);
    try view.setQuickShortcut("");
    try std.testing.expect(view.quick_shortcut.style.display == .none);
    try view.setQuickShortcut("⌘T");

    const owner: identity.AssetOwner = .{ .id = @fromBackingInt(42), .revision = 7 };
    try view.setSaved(&.{.{ .owner = owner, .name = "Saved SSH", .icon = ui.icons.terminal }});
    try view.show(anchor);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(@as(?usize, 0), view.selected_saved);
    _ = view.handleKey(.@"return");
    try std.testing.expectEqualDeep(owner, capture.owner.?);
    try std.testing.expect(!view.isOpen());
    try view.setSaved(&.{.{ .owner = .{ .id = @fromBackingInt(99), .revision = 2 }, .name = "Changed config", .icon = ui.icons.folder }});
    try std.testing.expectEqualStrings("Changed config", view.saved_rows.items[0].label.getText().?.content);
    var many: [12]Saved = undefined;
    for (&many, 0..) |*entry, index| entry.* = .{ .owner = owner, .name = if (index % 2 == 0) "Saved row" else "Long saved host label", .icon = ui.icons.terminal };
    try view.setSaved(&many);
    try view.show(anchor);
    try cx.setTestFrameStep(100);
    for (0..8) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectApproxEqAbs(@as(f32, 96), view.saved_area.globalRect().h, 0.5);
    const kvm_label = view.labels[@backingInt(Action.new_kvm)].globalRect();
    try std.testing.expectApproxEqAbs(view.chrome.globalRect().x + 42, kvm_label.x, 0.5);
    try std.testing.expect(kvm_label.w >= 150);
    try std.testing.expect(view.chrome.globalRect().y + view.chrome.globalRect().h <= 472.5);
    for (0..4) |_| _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.quick, view.selected);
    try std.testing.expect(view.selected_saved == null);
    _ = view.handleKey(.@"return");
    try std.testing.expectEqual(@as(usize, 1), capture.quick_count);
    try std.testing.expect(!view.isOpen());
    try view.setSaved(&.{});
    try std.testing.expectEqual(@as(usize, 0), view.saved_rows.items.len);
    try view.show(anchor);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.quick, view.selected);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.new_profile, view.selected);
    try std.testing.expect(view.saved_area.style.display == .none);
}

test "session menu lists only recently connected hosts, newest first" {
    const owner_a: identity.AssetOwner = .{ .id = @fromBackingInt(1), .revision = 1 };
    const owner_b: identity.AssetOwner = .{ .id = @fromBackingInt(2), .revision = 1 };
    const owner_c: identity.AssetOwner = .{ .id = @fromBackingInt(3), .revision = 1 };
    const owner_d: identity.AssetOwner = .{ .id = @fromBackingInt(4), .revision = 1 };
    const entries = [_]Saved{
        .{ .owner = owner_a, .name = "A", .icon = ui.icons.terminal },
        .{ .owner = owner_b, .name = "B", .icon = ui.icons.terminal },
        .{ .owner = owner_c, .name = "C", .icon = ui.icons.terminal },
        .{ .owner = owner_d, .name = "D", .icon = ui.icons.terminal },
    };
    // C connected most recently, then B; the repeated C must not duplicate a
    // row, a deleted host (id 9) is skipped, and never-opened A/D stay out.
    const deleted: identity.AssetOwner = .{ .id = @fromBackingInt(9), .revision = 1 };
    const recency = [_]identity.AssetOwner{ owner_c, deleted, owner_b, owner_c };
    const ordered = try recentEntries(std.testing.allocator, &entries, &recency);
    defer std.testing.allocator.free(ordered);
    try std.testing.expectEqual(@as(usize, 2), ordered.len);
    try std.testing.expectEqual(owner_c.id, ordered[0].owner.id);
    try std.testing.expectEqual(owner_b.id, ordered[1].owner.id);
    const none = try recentEntries(std.testing.allocator, &entries, &.{});
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
