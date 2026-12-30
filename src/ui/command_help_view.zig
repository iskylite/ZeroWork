//! Interactive built-in command cheat sheet aligned with docs/UI_V4/builtin-commands.svg.
//! Uses Zenit vector icons (no emojis), live keyword/category filtering, two-column
//! layout and one-click adoption into the active terminal's local command editor.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const catalog = @import("command_catalog.zig");
const command_icons = @import("command_icons.zig");
const search_glass = @import("search_glass.zig");
const matches = @import("../config/settings_search.zig").matches;

pub const ButtonStyle = @FieldType(ui.widgets.ControlShellConfig, "style");

pub const Hooks = struct {
    context: ?*anyopaque = null,
    adopt: ?*const fn (?*anyopaque, []const u8) void = null,
    close: ?*const fn (?*anyopaque) void = null,
};

pub const Filter = enum {
    all,
    transfer_collab,
    session_split,
    view_record,
    network_system,

    fn label(self: Filter) []const u8 {
        return switch (self) {
            .all => "全部",
            .transfer_collab => "传输与 AI",
            .session_split => "会话与分栏",
            .view_record => "视图与记录",
            .network_system => "网络与外观",
        };
    }

    fn includes(self: Filter, category: catalog.Category) bool {
        return switch (self) {
            .all => true,
            .transfer_collab => category == .transfer_collab,
            .session_split => category == .session_split,
            .view_record => category == .view_record,
            .network_system => category == .network_system,
        };
    }
};
const filters = std.enums.values(Filter);

fn cardStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .{ .px = 684 },
        .max_height = 604,
        .direction = .column,
        .background = search_glass.readableCoat(theme.current().overlay, 224),
        .glass = theme.floatingPaneGlass(),
        .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog },
        .shadow = theme.floatingPaneShadow(),
        .z_index = 20,
        .overflow = .hidden,
    };
}
fn headStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 48 },
        .direction = .row,
        .align_items = .center,
        .gap = 10,
        .padding = .{ .left = 18, .right = 18, .top = 0, .bottom = 0 },
        .flex_shrink = 0,
    };
}
fn catBarStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .fill(),
        .direction = .row,
        .flex_wrap = .wrap,
        .align_items = .center,
        .gap = 6,
        .padding = .{ .left = 18, .right = 18, .top = 0, .bottom = 10 },
        .border_bottom_width = 1,
        .border_bottom_color = theme.current().border.withAlpha(110),
        .flex_shrink = 0,
    };
}
fn filterButtonStyle(active: bool) ButtonStyle {
    const c = theme.current();
    return .{
        .height = .{ .px = 24 },
        .padding = .{ .left = 10, .right = 10 },
        .background = if (active) c.accent.withAlpha(34) else theme.popupInset(),
        .corner_radius = 12,
        .font_size = 11,
        .font_weight = if (active) 600 else 450,
        .text_color = if (active) c.accent_ink else c.fg_2,
        .flex_shrink = 0,
    };
}
fn rowButtonStyle() ButtonStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 29 },
        .direction = .row,
        .align_items = .center,
        .justify = .start,
        .gap = 7,
        .padding = .{ .left = 8, .right = 8 },
        .background = ui.Color.TRANSPARENT,
        .corner_radius = 7,
        .border_width = 0,
        .flex_shrink = 0,
        .min_width = 0,
    };
}
fn footStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 38 },
        .direction = .row,
        .align_items = .center,
        .gap = 8,
        .padding = .{ .left = 18, .right = 18, .top = 0, .bottom = 0 },
        .border_top_width = 1,
        .border_top_color = theme.current().border.withAlpha(110),
        .flex_shrink = 0,
    };
}
fn titleText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 13.5, .font_weight = 600, .color = theme.current().fg_1, .selectable = false };
}
fn groupText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10, .font_weight = 600, .color = theme.current().fg_3, .selectable = false };
}
fn footnoteText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10.5, .color = theme.current().fg_2, .selectable = false };
}
fn commandText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10.8, .font_weight = 600, .color = theme.current().accent_ink, .use_monospace_font = true, .selectable = false, .text_overflow = .ellipsis };
}
fn descriptionText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .color = theme.current().fg_1, .selectable = false, .text_overflow = .ellipsis };
}

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    hooks: Hooks,
    card: *ui.Node = undefined,
    input: ui.widgets.input.InputResult = undefined,
    query: *ui.Signal([]const u8),
    filter: Filter = .all,
    filter_styles: [filters.len]*ui.Signal(ButtonStyle) = undefined,
    scroll: ui.widgets.ScrollAreaResult = undefined,
    /// Child of `self.scope`; parent teardown disposes it automatically before parent cleanups.
    grid_scope: ?*ui.Scope = null,
    grid_container: *ui.Node = undefined,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, hooks: Hooks) !*View {
        const self = try scope.createState(View, .{
            .cx = cx,
            .scope = scope,
            .hooks = hooks,
            .query = try scope.createText("", .{}),
        });

        const card = try ui.boxStyled(cx, cardStyle, .{});
        card.meta.ownership.meta.test_id = "builtin.help.card";
        @import("floating_input.zig").protect(cx, card);
        self.card = card;

        const c = theme.current();
        const head = try ui.boxStyled(cx, headStyle, .{});
        try head.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.book_open, c.accent, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
        try head.appendChild(cx.allocator, try ui.textStyled(cx, titleText, "内置指令速查"));
        try head.appendChild(cx.allocator, try ui.spacer(cx));

        self.input = try ui.widgets.Input(.{
            .value = self.query,
            .placeholder = "搜索指令、别名或功能…",
            .leading_icon_asset = ui.icons.search,
            .embedded = true,
            .on_change = cx.on(View, self, queryChanged),
        }).mountResult(scope, cx);
        self.input.node.setStyleInline(cx.allocator, .{ .width = .{ .px = 236 }, .height = .{ .px = 28 }, .flex_shrink = 0 });
        self.input.input_container.setStyleInline(cx.allocator, .{
            .width = .fill(),
            .height = .{ .px = 28 },
            .padding = .{ .left = 8, .right = 8 },
            .background = theme.popupInset(),
            .border = .{ .width = 0.75, .color = c.border, .radius = 8 },
            .flex_shrink = 0,
        });
        self.input.input_container.meta.ownership.meta.test_id = "builtin.help.search";
        self.input.state.font_size = 11.5;
        self.input.state.line_height = 18;
        search_glass.bindInput(self.input);
        try head.appendChild(cx.allocator, self.input.node);

        const esc_pill = try ui.box(cx, .{
            .height = .{ .px = 20 },
            .padding = .{ .left = 6, .right = 6 },
            .align_items = .center,
            .justify = .center,
            .background = theme.popupInset(),
            .border = .{ .width = 0.6, .color = c.border, .radius = 5 },
            .flex_shrink = 0,
        }, .{try ui.text(cx, "Esc", .{ .font_size = 10, .font_weight = 500, .color = c.fg_2, .selectable = false })});
        try head.appendChild(cx.allocator, esc_pill);
        try card.appendChild(cx.allocator, head);

        const cat_bar = try ui.boxStyled(cx, catBarStyle, .{});
        inline for (filters, 0..) |f, idx| {
            const choice = try scope.createState(FilterChoice, .{ .view = self, .filter = f });
            const style_sig = try scope.createSignal(ButtonStyle, filterButtonStyle(f == .all));
            const btn = try ui.widgets.Button(.{
                .label = f.label(),
                .variant = .ghost,
                .base_style = style_sig,
                .hover_style = .{ .background = theme.states().hover },
                .on_click = cx.on(FilterChoice, choice, FilterChoice.choose),
            }).mount(scope, cx);
            btn.meta.ownership.meta.test_id = "builtin.help.filter." ++ @tagName(f);
            self.filter_styles[idx] = style_sig;
            try cat_bar.appendChild(cx.allocator, btn);
        }
        try card.appendChild(cx.allocator, cat_bar);

        self.scroll = try ui.widgets.ScrollArea(.{ .height = 468, .direction = .vertical }).mount(scope, cx);
        @import("ai_card_scroll.zig").containVertical(self.scroll);
        self.scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .flex_shrink = 1, .min_height = 0, .overflow_hidden = true });
        self.grid_container = self.scroll.content;
        self.grid_container.setStyleInline(cx.allocator, .{
            .width = .fill(),
            .direction = .row,
            .gap = 16,
            .padding = .{ .left = 16, .right = 16, .top = 10, .bottom = 10 },
            .will_change_transform = false,
        });
        try card.appendChild(cx.allocator, self.scroll.container);

        const foot = try ui.boxStyled(cx, footStyle, .{});
        try foot.appendChild(cx.allocator, try ui.textStyled(cx, footnoteText, "空行首输入 @ 唤起指令 · 嵌套 Shell 使用 ⌘⇧P · 点击任意行填入草稿"));
        try foot.appendChild(cx.allocator, try ui.spacer(cx));
        try foot.appendChild(cx.allocator, try ui.text(cx, "@dots 支持开发", .{ .font_size = 10.5, .color = c.fg_3, .selectable = false }));
        try card.appendChild(cx.allocator, foot);

        try self.rebuild();
        return self;
    }

    pub fn prepareOpen(self: *View) void {
        self.query.set("");
        self.filter = .all;
        self.rebuild() catch {};
        self.cx.setFocus(self.input.input_container);
    }

    fn queryChanged(self: *View, _: []const u8) void {
        self.rebuild() catch {};
    }

    fn rebuild(self: *View) !void {
        for (self.filter_styles, filters) |sig, f| sig.set(filterButtonStyle(self.filter == f));
        while (self.grid_container.children.items.len > 0) {
            const child = self.grid_container.children.items[0];
            self.cx.detachChild(self.grid_container, child);
            self.cx.destroyDetached(child);
        }
        if (self.grid_scope) |old| {
            old.dispose();
            self.grid_scope = null;
        }
        self.grid_scope = try self.scope.childScope();
        const row_scope = self.grid_scope.?;
        const q = std.mem.trim(u8, self.query.peek(), " \t\r\n");

        var matched: [catalog.entries.len]catalog.Entry = undefined;
        var count: usize = 0;
        for (catalog.entries) |entry| {
            if (!self.filter.includes(entry.category)) continue;
            if (q.len > 0 and !matches(q, entry.name) and !matches(q, entry.usage) and
                !matches(q, entry.description) and !matches(q, entry.aliases)) continue;
            matched[count] = entry;
            count += 1;
        }

        if (count == 0) {
            const empty = try ui.text(self.cx, "没有匹配的内置指令", .{ .font_size = 12, .color = theme.current().fg_2, .selectable = false });
            empty.setStyleInline(self.cx.allocator, .{ .padding = .{ .left = 8, .top = 12 } });
            try self.grid_container.appendChild(self.cx.allocator, empty);
            self.cx.requestRedraw();
            return;
        }

        const left_col = try ui.box(self.cx, .{ .width = .fill(), .flex = 1, .direction = .column, .gap = 1, .min_width = 0 }, .{});
        const right_col = try ui.box(self.cx, .{ .width = .fill(), .flex = 1, .direction = .column, .gap = 1, .min_width = 0 }, .{});
        const divider = try ui.box(self.cx, .{ .width = .{ .px = 1 }, .background = theme.current().border.withAlpha(90), .flex_shrink = 0 }, .{});

        const split_idx = (count + 1) / 2;
        try self.populateColumn(row_scope, left_col, matched[0..split_idx]);
        if (split_idx < count) try self.populateColumn(row_scope, right_col, matched[split_idx..count]);

        try self.grid_container.appendChild(self.cx.allocator, left_col);
        try self.grid_container.appendChild(self.cx.allocator, divider);
        try self.grid_container.appendChild(self.cx.allocator, right_col);
        ui.widgets.scroll_area.setScrollY(self.scroll.state, self.scroll.content, 0);
        self.cx.requestRedraw();
    }

    fn populateColumn(self: *View, row_scope: *ui.Scope, col: *ui.Node, items: []const catalog.Entry) !void {
        var last_cat: ?catalog.Category = null;
        for (items) |entry| {
            if (last_cat == null or last_cat.? != entry.category) {
                last_cat = entry.category;
                const heading = try ui.textStyled(self.cx, groupText, entry.category.label());
                heading.setStyleInline(self.cx.allocator, .{ .padding = .{ .left = 8, .top = if (col.children.items.len == 0) 2 else 8, .bottom = 3 } });
                try col.appendChild(self.cx.allocator, heading);
            }
            const click = try row_scope.createState(RowClick, .{ .view = self, .name = entry.name });
            const button = try ui.widgets.Button(.{
                .variant = .ghost,
                .a11y_label = entry.usage,
                .base_style = rowButtonStyle(),
                .hover_style = .{ .background = search_glass.readableCoat(theme.popupSelection(), 220) },
                .on_click = self.cx.on(RowClick, click, RowClick.choose),
            }).mount(row_scope, self.cx);
            for (button.children.items) |child| child.setDisplay(.none);

            const c = theme.current();
            try button.appendChild(self.cx.allocator, try ui.iconTint(self.cx, command_icons.forCommand(entry.name), c.fg_2, .{ .width = .{ .px = 13.5 }, .height = .{ .px = 13.5 }, .flex_shrink = 0 }));
            const usage = try ui.textStyled(self.cx, commandText, entry.usage);
            usage.setStyleInline(self.cx.allocator, .{ .width = .{ .px = 134 }, .flex_shrink = 0 });
            try button.appendChild(self.cx.allocator, usage);
            const desc = try ui.textStyled(self.cx, descriptionText, entry.paletteDescription());
            desc.setStyleInline(self.cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0 });
            try button.appendChild(self.cx.allocator, desc);
            try col.appendChild(self.cx.allocator, button);
        }
    }
};

const FilterChoice = struct {
    view: *View,
    filter: Filter,
    fn choose(self: *FilterChoice) void {
        if (self.view.filter == self.filter) return;
        self.view.filter = self.filter;
        self.view.rebuild() catch {};
    }
};

const RowClick = struct {
    view: *View,
    name: []const u8,
    fn choose(self: *RowClick) void {
        if (self.view.hooks.close) |close_fn| close_fn(self.view.hooks.context);
        if (self.view.hooks.adopt) |adopt_fn| adopt_fn(self.view.hooks.context, self.name);
    }
};

/// Simple static mount fallback when no reactive scope/hooks are supplied.
pub fn mountCard(cx: *ui.Cx) !*ui.Node {
    const card = try ui.boxStyled(cx, cardStyle, .{});
    @import("floating_input.zig").protect(cx, card);
    const c = theme.current();
    const head = try ui.boxStyled(cx, headStyle, .{});
    try head.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.book_open, c.accent, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
    try head.appendChild(cx.allocator, try ui.textStyled(cx, titleText, "内置指令速查"));
    try head.appendChild(cx.allocator, try ui.spacer(cx));
    try head.appendChild(cx.allocator, try ui.text(cx, "Esc 关闭", .{ .font_size = 10, .color = c.fg_3, .selectable = false }));
    try card.appendChild(cx.allocator, head);
    const rows = try ui.box(cx, .{ .width = .fill(), .direction = .column, .padding = .{ .left = 12, .right = 12, .top = 4, .bottom = 4 } }, .{});
    for (catalog.entries) |entry| {
        const row = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 26 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 8, .right = 8 } }, .{});
        try row.appendChild(cx.allocator, try ui.iconTint(cx, command_icons.forCommand(entry.name), c.fg_2, .{ .width = .{ .px = 13.5 }, .height = .{ .px = 13.5 }, .flex_shrink = 0 }));
        const cmd = try ui.textStyled(cx, commandText, entry.usage);
        cmd.setStyleInline(cx.allocator, .{ .width = .{ .px = 156 }, .flex_shrink = 0 });
        try row.appendChild(cx.allocator, cmd);
        try row.appendChild(cx.allocator, try ui.textStyled(cx, descriptionText, entry.paletteDescription()));
        try rows.appendChild(cx.allocator, row);
    }
    try card.appendChild(cx.allocator, rows);
    return card;
}

test "interactive @help card filters by category and keyword and adopts clicked command" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 720);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    const Probe = struct {
        adopted: ?[]const u8 = null,
        closed: bool = false,
        fn adopt(raw: ?*anyopaque, name: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return));
            self.adopted = name;
        }
        fn close(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return));
            self.closed = true;
        }
    };
    var probe: Probe = .{};
    const view = try View.mount(cx, scope, .{
        .context = &probe,
        .adopt = Probe.adopt,
        .close = Probe.close,
    });
    try root.appendChild(a, view.card);
    view.prepareOpen();
    cx.layout();
    _ = cx.render();

    // All entries populate two columns separated by a divider.
    try std.testing.expectEqual(@as(usize, 3), view.grid_container.children.items.len);

    // Filtering by keyword narrows the visible grid cleanly.
    view.query.set("导出");
    view.queryChanged("导出");
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqual(@as(usize, 3), view.grid_container.children.items.len);
    const left_col = view.grid_container.children.items[0];
    // Heading + @export button = 2 children in left column.
    try std.testing.expectEqual(@as(usize, 2), left_col.children.items.len);
    const export_rect = left_col.children.items[1].globalRect();
    cx.handleMouseDown(export_rect.x + export_rect.w / 2, export_rect.y + export_rect.h / 2, .{});
    cx.handleMouseUp(export_rect.x + export_rect.w / 2, export_rect.y + export_rect.h / 2);
    try std.testing.expect(probe.closed);
    try std.testing.expectEqualStrings("@export", probe.adopted.?);

    // Non-matching query displays empty-state node without crashing.
    view.query.set("不存在的关键词xyz");
    view.queryChanged("不存在的关键词xyz");
    cx.layout();
    try std.testing.expectEqual(@as(usize, 1), view.grid_container.children.items.len);
}

test "command help view teardown via Cx.deinit disposes parent root_scope without double-disposing grid_scope" {
    const a = std.testing.allocator;

    // 1. Main window close when @help was never opened (grid_scope created during mount).
    {
        const cx = try ui.Cx.init(a, std.testing.io);
        const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        cx.root = root;
        const root_scope = try ui.Scope.init(a, null, cx.owner);
        cx.root_scope = root_scope;
        const view = try View.mount(cx, root_scope, .{});
        try root.appendChild(a, view.card);
        cx.deinit();
    }

    // 2. Main window close after opening and rebuilding grid_scope.
    {
        const cx = try ui.Cx.init(a, std.testing.io);
        cx.setViewport(900, 720);
        const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        cx.root = root;
        const root_scope = try ui.Scope.init(a, null, cx.owner);
        cx.root_scope = root_scope;
        const view = try View.mount(cx, root_scope, .{});
        try root.appendChild(a, view.card);
        view.prepareOpen();
        view.query.set("导出");
        view.queryChanged("导出");
        cx.layout();
        cx.deinit();
    }
}
