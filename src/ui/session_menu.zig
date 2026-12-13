//! The tab + menu opens local and saved sessions directly.
const std = @import("std");
const ui = @import("ui");
const S = @import("session_menu_styles.zig");
const session_icon = @import("session_icon.zig");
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
const Action = enum(usize) { local, new_profile, new_sftp, new_kvm, new_web, notes };
const labels = [_][]const u8{ "本地终端", "新建主机", "新建 SFTP", "新建 KVM", "新建浏览器", "我的笔记" };
const ids = [_][]const u8{ "session.menu.local", "session.menu.new_profile", "session.menu.new_sftp", "session.menu.new_kvm", "session.menu.new_web", "session.menu.notes" };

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
    separator: *ui.Node = undefined,
    saved_area: *ui.Node = undefined,
    saved_content: *ui.Node = undefined,
    saved_scroll: *ui.widgets.scroll_area.ScrollState = undefined,
    saved_scope: ?*ui.Scope = null,
    saved_rows: std.ArrayList(SavedRow) = .empty,
    selected_saved: ?usize = null,
    more_button: *ui.Node = undefined,
    more_highlight: *ui.Node = undefined,
    more_popup: ui.widgets.popover.PopoverResult = undefined,
    more_content: *ui.Node = undefined,
    more_area: *ui.Node = undefined,
    more_scroll: *ui.widgets.scroll_area.ScrollState = undefined,
    more_scope: ?*ui.Scope = null,
    more_rows: std.ArrayList(SavedRow) = .empty,
    selected_more: usize = 0,
    selected_more_trigger: bool = false,
    more_hovered: bool = false,
    more_trigger_hover: *ui.Signal(bool) = undefined,
    more_panel_hover: *ui.Signal(bool) = undefined,
    more_suppressed: bool = false,
    more_close_at: i64 = 0,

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
        const icons = [_]ui.SvgAsset{ ui.icons.terminal, ui.icons.server, ui.icons.folder, ui.icons.monitor, ui.icons.globe, ui.icons.notebook };
        for (labels, 0..) |label, index| {
            if (index == 1) {
                const area = try ui.widgets.ScrollArea(.{}).mount(self.scope, cx);
                area.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = S.row_height }, .max_height = 3 * S.row_height, .flex_shrink = 0 });
                area.content.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column });
                self.saved_scroll = area.state;
                self.saved_area = area.container;
                self.saved_content = area.content;
                try popup.content.appendChild(cx.allocator, area.container);
                try self.mountMore(popup.content);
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
            self.icons[index] = try ui.iconTint(cx, icons[index], session_icon.glyphInk(icons[index]), .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
            try content.appendChild(cx.allocator, self.icons[index]);
            self.labels[index] = try ui.text(cx, label, S.label());
            self.labels[index].setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0, .flex = 1 });
            try content.appendChild(cx.allocator, self.labels[index]);
            try node.appendChild(cx.allocator, content);
            try popup.content.appendChild(cx.allocator, node);
        }
        try self.setSaved(&.{});
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }
    pub fn show(self: *View, anchor: *ui.Node) !void {
        self.anchor_id = anchor.id;
        self.selected = if (self.callbacks.local != null) .local else .new_profile;
        self.chosen = false;
        self.selected_saved = null;
        self.selected_more_trigger = false;
        self.more_suppressed = false;
        self.more_trigger_hover.set(false);
        self.more_panel_hover.set(false);
        self.more_hovered = false;
        self.more_popup.close.invoke();
        self.more_close_at = 0;
        self.retheme();
        self.open.set(true);
        self.cx.setFocus(self.buttons[@backingInt(self.selected)]);
        self.cx.requestRedraw();
    }
    pub fn hide(self: *View) void {
        if (self.more_popup.open) |open| open.set(false);
        self.open.set(false);
        self.restoreFocus();
        self.cx.requestRedraw();
    }
    pub fn isOpen(self: *const View) bool {
        return self.open.peek();
    }
    pub fn handleKey(self: *View, key: ui.events.KeyCode) ui.events.EventResult {
        if (!self.isOpen()) return .ignored;
        const in_more = if (self.cx.focused_node) |focused| within(self.more_popup.chrome, focused) else false;
        if (in_more) {
            switch (key) {
                .up, .down => {
                    const len = self.more_rows.items.len;
                    if (len > 0) {
                        self.selected_more = if (key == .down) (self.selected_more + 1) % len else (self.selected_more + len - 1) % len;
                        const row = self.more_rows.items[self.selected_more];
                        self.cx.setFocus(row.button);
                        self.paintSelection();
                        ui.widgets.scroll_area.scrollIntoView(self.more_scroll, self.more_content, row.button, .nearest);
                    }
                },
                .left, .right, .escape => {
                    self.more_suppressed = true;
                    self.more_popup.close.invoke();
                    self.cx.setFocus(self.more_button);
                },
                .@"return", .space => if (self.more_rows.items.len > 0) self.activateSaved(self.more_rows.items[self.selected_more].owner),
                else => return .ignored,
            }
            return .stop;
        }
        if (self.more_rows.items.len > 0 and (self.cx.focused_node == self.more_button or self.selected_more_trigger) and (key == .left or key == .right or key == .@"return" or key == .space)) {
            self.openMore();
            return .stop;
        }
        switch (key) {
            .escape => self.hide(),
            .up, .down => {
                const more_index = self.saved_rows.items.len + 1;
                const extras = self.saved_rows.items.len + @as(usize, @intFromBool(self.more_rows.items.len > 0));
                const total = extras + labels.len - @as(usize, @intFromBool(self.callbacks.notes == null));
                const current = if (self.selected_saved) |i| i + 1 else if (self.selected_more_trigger) more_index else if (self.selected == .local) 0 else extras + @backingInt(self.selected);
                var next = if (key == .down) (current + 1) % total else (current + total - 1) % total;
                if (next == 0 and self.callbacks.local == null) next = if (key == .down) 1 else total - 1;
                self.selected_saved = if (next > 0 and next <= self.saved_rows.items.len) next - 1 else null;
                self.selected_more_trigger = self.more_rows.items.len > 0 and next == more_index;
                if (self.selected_saved) |i| {
                    self.cx.setFocus(self.saved_rows.items[i].button);
                } else if (self.selected_more_trigger) {
                    self.cx.setFocus(self.more_button);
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
            .new_profile => self.callbacks.new_profile(self.callbacks.context),
            .new_sftp => if (self.callbacks.new_sftp) |create| create(self.callbacks.context),
            .new_kvm => if (self.callbacks.new_kvm) |create| create(self.callbacks.context),
            .notes => self.callbacks.notes.?(self.callbacks.context),
            .new_web => self.callbacks.new_web(self.callbacks.context),
        }
    }
    fn paintSelection(self: *View) void {
        const in_more = if (self.more_popup.open) |open| open.peek() else false;
        self.more_highlight.setStyleInline(self.cx.allocator, S.highlight());
        self.more_highlight.setDisplay(if (in_more or self.selected_more_trigger) .flex else .none);
        for (self.saved_rows.items, 0..) |row, index| {
            const selected = !in_more and self.selected_saved == index;
            if (row.style) |style| style.set(S.rowSelected(selected));
            if (row.hover) |hover| hover.set(S.rowHover(selected));
            if (row.button.behavior.interaction.a11y) |*a11y| a11y.selected = selected;
        }
        for (self.more_rows.items, 0..) |row, index| {
            const selected = in_more and self.cx.focused_node == row.button and self.selected_more == index;
            if (row.style) |style| style.set(S.rowSelected(selected));
            if (row.hover) |hover| hover.set(S.rowHover(selected));
            if (row.button.behavior.interaction.a11y) |*a11y| a11y.selected = selected;
        }
        for (self.highlights, 0..) |highlight, index| {
            highlight.setStyleInline(self.cx.allocator, S.highlight());
            highlight.setDisplay(if (!in_more and !self.selected_more_trigger and self.selected_saved == null and index == @backingInt(self.selected)) .flex else .none);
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
    fn mountMore(self: *View, parent: *ui.Node) !void {
        const button = try ui.widgets.Button(.{ .a11y_label = "更多最近连接", .variant = .ghost, .base_style = S.row(), .hover_style = self.hover_style, .on_click = self.cx.on(View, self, openMore) }).mount(self.scope, self.cx);
        @import("sidebar_view.zig").setFocusRing(button);
        for (button.children.items) |child| child.setDisplay(.none);
        button.meta.ownership.meta.test_id = "session.menu.more";
        self.more_button = button;
        button.setDisplay(.none);
        self.more_highlight = try ui.box(self.cx, S.highlight(), .{});
        self.more_highlight.setDisplay(.none);
        try button.appendChild(self.cx.allocator, self.more_highlight);
        const more_content = try ui.box(self.cx, S.rowContent(), .{});
        const more_label = try ui.text(self.cx, "更多最近连接", S.label());
        more_label.setStyleInline(self.cx.allocator, .{ .width = .fill(), .flex = 1 });
        try more_content.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.chevron_left, S.theme.current().fg_2, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }));
        try more_content.appendChild(self.cx.allocator, more_label);
        try button.appendChild(self.cx.allocator, more_content);
        try parent.appendChild(self.cx.allocator, button);
        const popup = try ui.widgets.Popover(.{ .trigger = .manual, .anchor = .{ .node = button }, .position = .left_start, .width = S.width, .max_width = S.width, .viewport_padding = 8, .constrain_width_to_viewport = true, .shift_main_axis = true, .close_on_escape = false, .close_on_outside_click = false, .offset = .{ .static = 10 }, .size_policy = .fit_content }).mount(self.scope, self.cx);
        self.more_popup = popup;
        popup.chrome.behavior.events.on_event_capture = onEvent;
        popup.chrome.behavior.events.capture_context = self;
        popup.chrome.setStyleInline(self.cx.allocator, S.panel());
        popup.chrome.meta.ownership.meta.test_id = "session.menu.more.panel";
        try self.root.appendChild(self.cx.allocator, popup.wrapper);
        const area = try ui.widgets.ScrollArea(.{}).mount(popup.scope, self.cx);
        area.container.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = 8 * S.row_height }, .max_height = 8 * S.row_height, .flex_shrink = 0 });
        area.container.meta.ownership.meta.test_id = "session.menu.more.scroll";
        area.content.setStyleInline(self.cx.allocator, .{ .width = .fill(), .direction = .column });
        self.more_area = area.container;
        self.more_scroll = area.state;
        self.more_content = area.content;
        try popup.content.appendChild(self.cx.allocator, area.container);
        try self.scope.createEffect(.{ .view = self, .open = popup.open.? }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.open.get();
                if (ctx.view.open.peek()) ctx.view.paintSelection();
            }
        }.run);
        const hovered = try ui.hooks.useHover(self.scope, button);
        const over_panel = try ui.hooks.useHover(self.scope, popup.chrome);
        self.more_trigger_hover = hovered;
        self.more_panel_hover = over_panel;
        const focus = try ui.hooks.useFocusState(self.scope, self.cx, button);
        try self.scope.createEffect(.{ .view = self, .hovered = hovered, .over_panel = over_panel, .focus = focus.focused }, struct {
            fn run(ctx: anytype) void {
                if (!ctx.view.open.get() or ctx.view.more_rows.items.len == 0) {
                    ctx.view.more_popup.open.?.set(false);
                    return;
                }
                ctx.view.more_hovered = ctx.hovered.get() or ctx.over_panel.get();
                if (!ctx.view.more_hovered and !ctx.focus.get()) ctx.view.more_suppressed = false;
                if (!ctx.view.more_suppressed and (ctx.view.more_hovered or ctx.focus.get())) {
                    ctx.view.more_close_at = 0;
                    ctx.view.more_popup.open.?.set(true);
                }
                ctx.view.cx.scheduleRedrawAfterNs(180 * std.time.ns_per_ms);
            }
        }.run);
    }
    fn openMore(self: *View) void {
        self.more_suppressed = false;
        self.selected_more = 0;
        self.more_popup.show.invoke();
        if (self.more_rows.items.len > 0) self.cx.setFocus(self.more_rows.items[0].button);
        self.paintSelection();
    }
    pub fn setAll(self: *View, entries: []const Saved) !void {
        while (self.more_content.children.items.len > 0) {
            const child = self.more_content.children.items[self.more_content.children.items.len - 1];
            self.cx.detachChild(self.more_content, child);
            self.cx.freeNode(child);
        }
        if (self.more_scope) |scope| scope.dispose();
        self.more_scope = try self.more_popup.scope.childScope();
        const scope = self.more_scope.?;
        self.more_rows.clearRetainingCapacity();
        ui.widgets.scroll_area.setScrollY(self.more_scroll, self.more_content, 0);
        for (entries) |entry| {
            const cell = try scope.createState(SavedAction, .{ .view = self, .owner = entry.owner });
            const style = try scope.createSignal(ui.BoxStyle, S.rowSelected(false));
            const hover = try scope.createSignal(?ui.BoxStyle, S.rowHover(false));
            const button = try ui.widgets.Button(.{ .label = try scope.createText(entry.name, .{}), .icon_asset = entry.icon, .icon_size = @as(f32, 14), .variant = .ghost, .base_style = style, .hover_style = hover, .on_click = self.cx.on(SavedAction, cell, SavedAction.choose) }).mount(scope, self.cx);
            button.setStyleInline(self.cx.allocator, .{ .justify = .start });
            button.meta.ownership.meta.test_id = "session.menu.more.host";
            @import("sidebar_view.zig").setFocusRing(button);
            try self.more_content.appendChild(self.cx.allocator, button);
            try self.more_rows.append(self.cx.allocator, .{ .owner = entry.owner, .button = button, .label = button, .icon = firstIcon(button) orelse button, .style = style, .hover = hover });
        }
        self.more_button.setDisplay(if (entries.len == 0) .none else .flex);
        self.separator.setStyleInline(self.cx.allocator, S.separator(entries.len > 0));
        self.more_area.setStyle(self.cx.allocator, .height, .{ .px = @as(f32, @floatFromInt(@min(entries.len, 8))) * S.row_height });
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
        self.chrome.setStyleInline(self.cx.allocator, S.menuPanel(self.more_rows.items.len > 0));
        self.hover_style.set(.{ .background = S.theme.states().hover });
        self.separator.setBackground(colors.border);
        self.more_popup.chrome.setStyleInline(self.cx.allocator, S.panel());
        for (self.labels, self.icons) |label, icon| {
            label.setTextColor(colors.fg_1);
            _ = icon.setTint(session_icon.glyphInkById(if (icon.getIcon()) |glyph| glyph.icon_id else null));
        }
        for (self.saved_rows.items) |row| {
            row.label.setTextColor(colors.fg_1);
            _ = row.icon.setTint(session_icon.glyphInkById(if (row.icon.getIcon()) |glyph| glyph.icon_id else null));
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
        if (self.more_popup.open.?.peek()) {
            const focused = if (self.cx.focused_node) |node| within(self.more_popup.chrome, node) or node == self.more_button else false;
            if (self.more_hovered or focused) self.more_close_at = 0 else {
                const now = @import("../platform/realtime.zig").milliseconds(self);
                if (self.more_close_at == 0) self.more_close_at = now + 180;
                if (now >= self.more_close_at) self.more_popup.close.invoke() else self.cx.scheduleRedrawAfterNs(180 * std.time.ns_per_ms);
            }
        }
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
        self.more_rows.deinit(self.cx.allocator);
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
fn firstIcon(node: *ui.Node) ?*ui.Node {
    if (node.getIcon() != null) return node;
    for (node.children.items) |child| if (firstIcon(child)) |found| return found;
    return null;
}
fn within(parent: *ui.Node, node: *ui.Node) bool {
    var current: ?*ui.Node = node;
    while (current) |value| : (current = value.parent) if (value == parent) return true;
    return false;
}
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
    for ([_]Action{ .local, .new_profile, .new_sftp, .new_kvm, .new_web }) |action| {
        try view.show(anchor);
        view.selected = action;
        _ = view.handleKey(.@"return");
        _ = view.handleKey(.@"return");
        try std.testing.expect(!view.isOpen());
        try std.testing.expect(cx.focused_node == anchor);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.local);
    try std.testing.expectEqual(@as(usize, 0), probe.quick);
    try std.testing.expectEqual(@as(usize, 1), probe.kvm);
    try std.testing.expectEqual(@as(usize, 1), probe.saved);
    try view.show(anchor);
    _ = view.handleKey(.up);
    try std.testing.expectEqual(Action.new_web, view.selected);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.local, view.selected);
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
    _ = view.handleKey(.up);
    try std.testing.expectEqual(Action.new_web, view.selected);
    try std.testing.expect(view.more_button.style.display == .none);
    _ = view.handleKey(.down);
    try std.testing.expectEqual(Action.new_profile, view.selected);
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

test "saved session menu refreshes rows and captures stable owner" {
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
        fn connect(raw: *anyopaque, owner: identity.AssetOwner) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.owner = owner;
        }
        fn noop(_: *anyopaque) void {}
    };
    var capture: Capture = .{};
    const view = try View.mount(cx, scope, .{ .context = &capture, .local = Capture.noop, .quick = Capture.noop, .new_profile = Capture.noop, .new_web = Capture.noop, .saved = Capture.connect });
    try cx.root.?.appendChild(cx.allocator, view.root);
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
    try view.setAll(&many);
    try std.testing.expectEqual(@as(usize, 12), view.more_rows.items.len);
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
    try std.testing.expect(view.selected_more_trigger);
    _ = view.handleKey(.left);
    try std.testing.expect(cx.focused_node == view.more_rows.items[0].button);
    for (0..8) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    const icon_x = view.more_rows.items[0].icon.globalRect().x;
    try std.testing.expectApproxEqAbs(view.more_popup.chrome.globalRect().x + 17, icon_x, 0.5);
    for (view.more_rows.items) |row| try std.testing.expectApproxEqAbs(icon_x, row.icon.globalRect().x, 0.5);
    view.hide();
    try view.setSaved(&.{});
    try view.setAll(&.{});
    try std.testing.expectEqual(@as(usize, 0), view.saved_rows.items.len);
    try view.show(anchor);
    _ = view.handleKey(.down);
    try std.testing.expect(!view.selected_more_trigger);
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
