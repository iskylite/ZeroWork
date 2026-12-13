//! Shared sidebar title row, using the default host sidebar's native recipes.
const std = @import("std");
const ui = @import("ui");
const host = @import("sidebar_view.zig");
const S = host.styles;
const T = S.theme;
const search_glass = @import("search_glass.zig");
const shell = @import("shell_styles.zig");
const icon_size: f32 = 17;

pub const Config = struct {
    icon: ui.SvgAsset,
    title: []const u8,
    on_create: ?ui.Handler(void) = null,
    on_search_changed: ?ui.Handler([]const u8) = null,
    value: ?*ui.Signal([]const u8) = null,
    id_prefix: []const u8 = "sidebar",
    search_label: []const u8 = "搜索",
    search_placeholder: []const u8 = "搜索…",
    create_label: []const u8 = "新建",
};

pub const View = struct {
    cx: *ui.Cx,
    root: *ui.Node,
    header: *ui.Node,
    leading: *ui.Node,
    icon: *ui.Node,
    title: *ui.Node,
    search_box: *ui.Node,
    search_input: ui.widgets.input.InputResult,
    search_button: *ui.Node,
    search_clear: *ui.Node,
    create_button: *ui.Node,
    create_slot: *ui.Node,
    query: *ui.Signal([]const u8),
    expanded: bool = false,
    animating: bool = false,
    start_ms: f64 = 0,
    start_width: f32 = 24,
    search_width: f32 = 24,
    tint: *ui.Signal(?ui.Color),
    hover: *ui.Signal(?ui.BoxStyle),
    on_search_changed: ?ui.Handler([]const u8),

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, config: Config) !*View {
        const header = try ui.box(cx, S.header(), .{});
        header.meta.ownership.meta.test_id = try testId(scope, config.id_prefix, ".header");
        header.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        const leading = try ui.box(cx, .{ .width = .{ .grow = .{ .min = icon_size } }, .min_width = icon_size, .direction = .row, .align_items = .center, .gap = header.style.gap }, .{});
        try header.appendChild(cx.allocator, leading);
        const icon = try ui.iconTint(cx, config.icon, S.headerIconInk(), S.icon(icon_size));
        try leading.appendChild(cx.allocator, icon);
        const title = try host.text(cx, leading, config.title, 13, 700, false);
        title.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0 });
        const tint = try scope.createSignal(?ui.Color, T.current().fg_2);
        const hover = try scope.createSignal(?ui.BoxStyle, .{ .background = T.states().hover });
        const query = config.value orelse try scope.createText("", .{});
        const input = try mountSearchInput(cx, scope, query, config.on_search_changed, config.search_placeholder);
        search_glass.bindInput(input);
        input.node.meta.ownership.meta.test_id = try testId(scope, config.id_prefix, ".search");
        input.node.setDisplay(.none);
        const search_box = try ui.box(cx, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .border = .{ .radius = 8 }, .min_width = 0, .overflow = .hidden, .flex_shrink = 0 }, .{});
        search_box.meta.ownership.meta.test_id = try testId(scope, config.id_prefix, ".search.well");
        const self = try scope.createState(View, .{ .cx = cx, .root = header, .header = header, .leading = leading, .icon = icon, .title = title, .search_box = search_box, .search_input = input, .search_button = undefined, .search_clear = undefined, .create_button = undefined, .create_slot = undefined, .query = query, .tint = tint, .hover = hover, .on_search_changed = config.on_search_changed });
        try search_box.appendChild(cx.allocator, input.node);
        const clear = try host.iconButton(cx, scope, "x", "清空搜索", try testId(scope, config.id_prefix, ".search.clear"), S.headerAction(), tint, hover, cx.on(View, self, View.clearSearch), null);
        // The hint shell owns the show/hide state; the button itself stays laid out.
        self.search_clear = try host.hint(cx, scope, clear, "清空搜索", .right);
        self.search_clear.setDisplay(.none);
        try search_box.appendChild(cx.allocator, self.search_clear);
        const toggle = try host.iconButton(cx, scope, "search", config.search_label, try testId(scope, config.id_prefix, ".search.toggle"), S.headerAction(), tint, hover, cx.on(View, self, View.toggleSearch), null);
        self.search_button = toggle;
        try search_box.appendChild(cx.allocator, try host.hint(cx, scope, toggle, config.search_label, .right));
        try header.appendChild(cx.allocator, search_box);
        const create = try host.iconButton(cx, scope, "plus", config.create_label, try testId(scope, config.id_prefix, ".new"), S.headerAction(), tint, hover, config.on_create, null);
        self.create_button = create;
        self.create_slot = try host.hint(cx, scope, create, config.create_label, .right);
        try header.appendChild(cx.allocator, self.create_slot);
        try scope.createEffect(.{ .view = self, .value = query }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.value.get();
                ctx.view.syncSearchClear();
            }
        }.run);
        const search_focus = try ui.hooks.useFocusState(scope, cx, input.input_container);
        try scope.createEffect(.{ .view = self, .focused = search_focus.focused, .preferences = try cx.a11yPreferencesSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.preferences.get();
                ctx.view.paintSearch(ctx.focused.get());
            }
        }.run);
        try scope.createEffect(.{ .view = self, .theme = try cx.themeSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.theme.get();
                ctx.view.retheme();
            }
        }.run);
        try cx.addAfterLayoutHook(self, afterLayout);
        errdefer cx.removeAfterLayoutHook(self);
        try scope.onCleanup(View, self, cleanup);
        return self;
    }

    /// Like Input's value setter, this does not synthesize an on_change event.
    pub fn setQuery(self: *View, value: []const u8) void {
        self.query.set(value);
        self.syncSearchClear();
    }

    pub fn setExpanded(self: *View, expanded: bool) void {
        if (self.expanded == expanded) return;
        self.search_width = self.search_box.globalRect().w;
        self.search_box.setStyle(self.cx.allocator, .width, .{ .px = self.search_width });
        self.leading.setStyle(self.cx.allocator, .width, .{ .grow = .{ .min = icon_size } });
        self.expanded = expanded;
        self.start_width = self.search_width;
        self.start_ms = self.cx.eventTimeMs();
        self.animating = true;
        if (expanded) {
            self.title.setDisplay(.none);
            self.search_input.node.setDisplay(.flex);
            self.search_box.setStyle(self.cx.allocator, .height, .{ .px = 26 });
            self.search_box.setStyle(self.cx.allocator, .padding, .{});
            self.paintSearch(true);
            self.cx.setFocus(self.search_input.input_container);
        } else {
            if (self.query.peek().len != 0) {
                self.query.set("");
                if (self.on_search_changed) |changed| changed.call("");
            }
            self.search_input.node.setDisplay(.none);
            if (self.cx.focus_manager.getFocused()) |focused| {
                if (focused.isDescendantOf(self.search_box)) self.cx.setFocus(self.search_button);
            }
        }
        self.syncSearchClear();
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
    }

    fn toggleSearch(self: *View) void {
        self.setExpanded(!self.expanded);
    }

    fn clearSearch(self: *View) void {
        self.query.set("");
        if (self.on_search_changed) |changed| changed.call("");
        self.syncSearchClear();
        self.cx.setFocus(self.search_input.input_container);
    }

    fn syncSearchClear(self: *View) void {
        self.search_clear.setDisplay(if (self.expanded and self.query.peek().len != 0) .flex else .none);
    }

    fn paintSearch(self: *View, focused: bool) void {
        if (self.expanded or self.animating) {
            search_glass.paint(self.search_box, self.cx.allocator, focused);
            self.search_box.setStyle(self.cx.allocator, .border, .{ .width = self.search_box.style.border.width, .radius = 13, .color = self.search_box.style.border.color });
        } else {
            shell.applyGlass(self.cx.allocator, self.search_box, null);
            self.search_box.setStyleInline(self.cx.allocator, .{ .background = ui.Color.TRANSPARENT, .border = .{ .radius = 8 } });
        }
    }

    fn animateSearch(self: *View) bool {
        if (!self.animating) return false;
        const target: f32 = if (self.expanded) @max(24, self.header.globalRect().w - icon_size - self.create_slot.globalRect().w - 2 * self.header.style.gap) else 24;
        const elapsed = @max(0, self.cx.eventTimeMs() - self.start_ms);
        const progress: f32 = if (ui.a11y.preferences.reduceMotion()) 1 else @floatCast(@min(1, elapsed / 200.0));
        const eased = 1 - (1 - progress) * (1 - progress);
        const width = self.start_width + (target - self.start_width) * eased;
        const changed = @abs(width - self.search_width) > 0.01;
        if (changed) {
            self.search_width = width;
            self.search_box.setStyle(self.cx.allocator, .width, .{ .px = width });
            if (self.expanded) {
                const pad_left: f32 = if (width > 28) @min(8, (width - 28) * 0.5) else 0;
                self.search_box.setStyle(self.cx.allocator, .padding, if (pad_left > 0) .{ .left = pad_left } else .{});
            }
        }
        if (progress >= 1) {
            self.animating = false;
            if (self.expanded) {
                self.leading.setStyle(self.cx.allocator, .width, .{ .px = icon_size });
                self.search_box.setStyle(self.cx.allocator, .width, .{ .grow = .{ .min = 0 } });
                self.search_box.setStyle(self.cx.allocator, .padding, .{ .left = 8 });
            } else {
                self.search_box.setStyle(self.cx.allocator, .height, .{ .px = 24 });
                self.search_box.setStyle(self.cx.allocator, .padding, .{});
                self.paintSearch(false);
                self.title.setDisplay(.flex);
            }
            return true;
        }
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        return changed;
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        return if (self.animateSearch()) .needs_layout else .done;
    }

    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
    }

    /// Re-read every themed surface from its role in the new palette. The old
    /// implementation remapped painted values through `S.repaint`, which
    /// resolves a color by comparing it against the previous palette's roles in
    /// order. A palette that aliases two roles (light paints `accent` and
    /// `accent_ink` with the same value) therefore resolved the title icon to
    /// whichever role came first instead of the one it was painted from. Taking
    /// the roles directly makes the alias irrelevant.
    pub fn retheme(self: *View) void {
        const c = T.current();
        _ = self.icon.setTint(S.headerIconInk());
        self.title.setTextColor(c.fg_1);
        self.tint.set(c.fg_2);
        self.hover.set(.{ .background = T.states().hover });
        self.paintSearch(self.search_input.state.focused);
        self.search_input.state.tokens = self.cx.tokens;
        self.search_input.state.placeholder_color = c.fg_2;
        self.search_input.state.dirty = true;
        if (self.search_input.state.text_display_node) |label| if (label.getText()) |old| {
            var next = old;
            next.font_size = 12;
            next.font_weight = 400;
            next.line_height = 1.5;
            next.color = if (self.query.peek().len == 0) c.fg_2 else c.fg_1;
            label.setText(next);
        };
        self.cx.requestRedraw();
    }
};

fn testId(scope: *ui.Scope, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const value = try std.fmt.allocPrint(scope.allocator, "{s}{s}", .{ prefix, suffix });
    defer scope.allocator.free(value);
    return (try scope.createText(value, .{})).peek();
}

fn mountSearchInput(cx: *ui.Cx, scope: *ui.Scope, value: *ui.Signal([]const u8), changed: ?ui.Handler([]const u8), placeholder: []const u8) !ui.widgets.input.InputResult {
    const input = try ui.widgets.Input(.{ .value = value, .placeholder = placeholder, .placeholder_color = T.current().fg_2, .embedded = true, .on_change = changed }).mountResult(scope, cx);
    input.node.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_width = 0, .justify = .center });
    input.state.font_size = 12;
    input.state.line_height = 18;
    input.state.char_width = 12 * 0.6;
    input.state.dirty = true;
    if (input.state.text_display_node) |label| if (label.getText()) |old| {
        var next = old;
        next.font_size = 12;
        next.font_weight = 400;
        next.line_height = 1.5;
        next.color = T.current().fg_2;
        label.setText(next);
    };
    return input;
}
