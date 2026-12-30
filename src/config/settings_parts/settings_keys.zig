const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const keys = @import("../keybindings.zig");
const controls = @import("settings_controls.zig");
const S = controls.S;

const PageState = struct {
    bound: *binding.Binding,
    filter_text: [96]u8 = @splat(0),
    filter_len: usize = 0,
    modified_only: bool = false,
    rows: std.ArrayList(RowEntry) = .empty,
    const RowEntry = struct {
        node: *ui.Node,
        divider: ?*ui.Node = null,
        label: []const u8,
        action: keys.Action,
        chord: []const u8,
        digits_group: bool = false,
    };

    fn cleanup(self: *PageState) void {
        self.rows.deinit(self.bound.scope.allocator);
        self.bound.scope.allocator.destroy(self);
    }

    fn applyFilter(self: *PageState) void {
        const needle = std.mem.trim(u8, self.filter_text[0..self.filter_len], " \t\r\n");
        const defaults: keys.Map = .{};
        var any_visible = false;
        for (self.rows.items) |entry| {
            const matches_text = needle.len == 0 or
                binding.matches(needle, entry.label) or
                binding.matches(needle, @tagName(entry.action)) or
                binding.matches(needle, entry.chord);
            const is_modified = if (entry.digits_group) blk: {
                for ([_]keys.Action{ .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8, .tab_9 }) |act| {
                    if (!std.meta.eql(self.bound.controller.model.value.keys.get(act), defaults.get(act))) break :blk true;
                }
                break :blk false;
            } else !std.meta.eql(self.bound.controller.model.value.keys.get(entry.action), defaults.get(entry.action));
            const show = matches_text and (!self.modified_only or is_modified);
            entry.node.setDisplay(if (show) .flex else .none);
            if (entry.divider) |div| div.setDisplay(if (show and any_visible) .flex else .none);
            if (show) any_visible = true;
        }
        self.bound.cx.requestRedraw();
    }

    fn filterChanged(self: *PageState, text: []const u8) void {
        const len = @min(text.len, self.filter_text.len);
        @memcpy(self.filter_text[0..len], text[0..len]);
        self.filter_len = len;
        self.applyFilter();
    }

    fn showAll(self: *PageState) void {
        self.modified_only = false;
        self.applyFilter();
    }

    fn showModified(self: *PageState) void {
        self.modified_only = true;
        self.applyFilter();
    }

    fn resetAll(self: *PageState) void {
        if (self.bound.controller.state() == .saving) return;
        self.bound.controller.editKeys(.{}) catch return;
        self.bound.valuesChanged();
        self.bound.hooks.changed(self.bound.hooks.context);
    }
};

const ResetTabsClick = struct {
    bound: *binding.Binding,
    close: ui.Handler(void),
    fn run(self: *@This()) void {
        if (self.bound.controller.state() == .saving) return;
        var next = self.bound.controller.model.value.keys;
        const defaults: keys.Map = .{};
        const digit_actions = [_]keys.Action{ .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8, .tab_9 };
        for (digit_actions) |act| {
            const desired = defaults.get(act);
            if (next.conflict(act, desired)) |holder| {
                if (!isTabDigit(holder)) return;
            }
        }
        for (digit_actions) |act| {
            next.chords[@backingInt(act)] = defaults.get(act);
        }
        self.bound.controller.editKeys(next) catch return;
        self.close.invoke();
        self.bound.valuesChanged();
        self.bound.hooks.changed(self.bound.hooks.context);
    }
};

fn isTabDigit(action: keys.Action) bool {
    return switch (action) {
        .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8, .tab_9 => true,
        else => false,
    };
}

pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.keys");
    const query = bound.controller.search_query;
    const state = try bound.scope.allocator.create(PageState);
    state.* = .{ .bound = bound };
    bound.scope.onCleanup(PageState, state, PageState.cleanup) catch |err| {
        bound.scope.allocator.destroy(state);
        return err;
    };

    // Full-width pill filter box; overflow menu mounts in header_accessory (fallback inline).
    if (query.len == 0) {
        const toolbar = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 }, .{});
        var filter_input = try ui.widgets.Input(.{
            .size = .sm,
            .placeholder = "筛选快捷键或按键，如 cmd+t…",
            .leading_icon_asset = ui.icons.search,
            .on_change = cx.on(PageState, state, PageState.filterChanged),
        }).mountResult(bound.scope, cx);
        filter_input.node.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .height = .{ .px = 34 }, .min_width = 0 });
        filter_input.input_container.setStyleInline(cx.allocator, .{ .height = .{ .px = 34 }, .padding = .{ .left = 12, .right = 12 }, .background = S.inputFill(), .border = .{ .width = 0.9, .color = S.inputBorder(false, false).color, .radius = 17 } });
        S.tuneInput(&filter_input);
        @import("../../ui/app_theme.zig").styleSettingsInput(filter_input);
        filter_input.node.meta.ownership.meta.test_id = "settings.keys.filter";
        try bound.registerInput(filter_input.state);
        try toolbar.appendChild(cx.allocator, filter_input.node);

        const menu_open = try bound.scope.createSignal(bool, false);
        const menu = try ui.widgets.Menu(.{
            .open = menu_open,
            .width = @as(f32, 180),
            .items = &[_]ui.widgets.MenuItem{
                .{ .id = "all", .label = "全部展开", .on_click = cx.on(PageState, state, PageState.showAll) },
                .{ .id = "modified", .label = "仅显示已修改", .on_click = cx.on(PageState, state, PageState.showModified) },
                .{ .id = "reset", .label = "恢复全部默认快捷键", .danger = true, .on_click = cx.on(PageState, state, PageState.resetAll) },
            },
        }).mount(bound.scope, cx);
        menu.trigger.meta.ownership.meta.test_id = "settings.keys.menu";
        const more_btn = try ui.widgets.Button(.{
            .icon_only = true,
            .icon_asset = ui.icons.get("ellipsis") orelse ui.icons.settings,
            .icon_size = @as(f32, 14),
            .a11y_label = "快捷键选项",
            .variant = .secondary,
            .base_style = S.ButtonStyle{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .padding = ui.Padding.ZERO, .corner_radius = 14, .background = S.actionControl(false).background, .border_width = 0, .flex_shrink = 0 },
        }).mount(bound.scope, cx);
        try menu.trigger.appendChild(cx.allocator, more_btn);
        if (bound.hooks.header_accessory) |accessory| {
            try accessory.appendChild(cx.allocator, menu.wrapper);
        } else {
            try toolbar.appendChild(cx.allocator, menu.wrapper);
        }
        try page.root.appendChild(cx.allocator, toolbar);

        const hint = try ui.text(cx, "点击右侧按键录制应用快捷键；Tab 与 Control 组合键保留给远端终端。", .{ .font_size = 11, .color = S.theme.current().fg_2, .wrap = .word });
        hint.setStyleInline(cx.allocator, .{ .padding = .{ .left = 6, .bottom = 2 }, .flex_shrink = 0 });
        try page.root.appendChild(cx.allocator, hint);
    }

    if (binding.matches(query, "页签 分栏 新建 关闭 序号 直达 上一个 下一个 最近使用 split tab") or
        try actionMatches(bound, query, .previous_pane) or try actionMatches(bound, query, .next_pane))
    {
        const section = try page.section("页签与分栏", "点击右侧按键录制", ui.icons.keyboard, 6, "settings.keys.tabs", null);
        const expand_digits = query.len != 0;
        var emitted_compact = false;
        for (keys.rows[0..6]) |row| for (row.actions) |action| {
            if (!expand_digits and isTabDigit(action)) {
                if (!emitted_compact) {
                    emitted_compact = true;
                    try compactTabDigitsRow(cx, bound, section.body, state);
                }
                continue;
            }
            try shortcutRow(cx, bound, section.body, actionLabel(action), &.{action}, state);
        };
    }
    if (binding.matches(query, "终端 应用 复制 粘贴 搜索 补全 采纳 快速连接 立即重连 侧栏 AI 上传 广播 terminal") or
        try actionMatches(bound, query, .notes_float) or try actionMatches(bound, query, .notes_directory))
    {
        const section = try page.section("终端与应用", "Control 与 Tab 保留给远端", ui.icons.terminal, 5, "settings.keys.terminal", null);
        for (keys.rows[6..]) |row| for (row.actions) |action| {
            try shortcutRow(cx, bound, section.body, actionLabel(action), &.{action}, state);
        };
    }
    return page.finish();
}

fn compactTabDigitsRow(cx: *ui.Cx, bound: *binding.Binding, parent: *ui.Node, state: *PageState) !void {
    var divider: ?*ui.Node = null;
    if (parent.children.items.len > 0) {
        divider = try ui.boxStyled(cx, S.rowDivider, .{});
        try parent.appendChild(cx.allocator, divider.?);
    }
    const row = try ui.boxStyled(cx, S.fieldRow, .{});
    row.setStyleInline(cx.allocator, .{ .min_height = 46, .padding = .{ .top = 8, .bottom = 8 }, .gap = 12 });
    row.meta.ownership.meta.test_id = "settings.key.row.tabs_1_9";
    const labels = try ui.boxStyled(cx, S.fieldLabel, .{});
    try labels.appendChild(cx.allocator, try ui.textStyled(cx, S.label, "按序号直达第 1–9 个页签"));
    try row.appendChild(cx.allocator, labels);

    const open = try bound.scope.createSignal(bool, false);
    const pop = try ui.widgets.Popover(.{
        .open = open,
        .trigger = .click,
        .position = .bottom_end,
        .width = @as(f32, 260),
        .max_width = @as(f32, 260),
        .max_height = @as(f32, 380),
        .offset = .{ .static = 6 },
        .viewport_padding = 12,
        .size_policy = .fit_or_scroll,
    }).mount(bound.scope, cx);
    try bound.registerPopover(pop);
    var pop_border = S.cardBorder();
    pop_border.radius = 10;
    pop.chrome.setStyleInline(cx.allocator, .{ .padding = ui.Padding.all(10), .gap = 4, .background = S.theme.current().overlay, .border = pop_border });
    pop.chrome.meta.ownership.meta.test_id = "popover.shortcuts_tabs_1_9";

    const pop_title = try ui.text(cx, "按序号直达第 1–9 页签", .{ .font_size = 11.5, .font_weight = 600, .color = S.theme.current().fg_1 });
    pop_title.setStyleInline(cx.allocator, .{ .padding = .{ .bottom = 4, .left = 4 } });
    try pop.content.appendChild(cx.allocator, pop_title);

    const digit_actions = [_]keys.Action{ .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8, .tab_9 };
    const digit_labels = [_][]const u8{ "页签 1", "页签 2", "页签 3", "页签 4", "页签 5", "页签 6", "页签 7", "页签 8", "最后一个页签" };
    for (digit_actions, digit_labels) |action, label| {
        const drow = try ui.box(cx, .{ .width = .{ .px = 236 }, .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .justify = .space_between, .padding = .{ .left = 4, .right = 4 }, .gap = 8, .flex_shrink = 0 }, .{});
        const lnode = try ui.text(cx, label, .{ .font_size = 11.5, .color = S.theme.current().fg_1 });
        lnode.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
        try drow.appendChild(cx.allocator, lnode);
        const click = try pop.scope.createState(Click, .{ .bound = bound, .action = action, .close = pop.close });
        var buf: [64]u8 = undefined;
        const chord = try keys.chordText(bound.controller.model.value.keys.get(action), &buf);
        const kbtn = try ui.widgets.Button(.{
            .label = try controls.owned(pop.scope, chord),
            .variant = .secondary,
            .disabled = bound.controller.state() == .saving,
            .on_click = cx.on(Click, click, Click.run),
            .base_style = S.ButtonStyle{ .height = .{ .px = 22 }, .padding = .{ .left = 8, .right = 8 }, .font_size = 11, .corner_radius = 6, .flex_shrink = 0 },
        }).mount(pop.scope, cx);
        click.node = kbtn;
        kbtn.meta.ownership.meta.test_id = try controls.stableId(pop.scope, "settings.key.", @tagName(action));
        try drow.appendChild(cx.allocator, kbtn);
        try pop.content.appendChild(cx.allocator, drow);
    }

    try pop.content.appendChild(cx.allocator, try ui.boxStyled(cx, S.rowDivider, .{}));
    const reset_click = try pop.scope.createState(ResetTabsClick, .{ .bound = bound, .close = pop.close });
    const reset_btn = try ui.widgets.Button(.{
        .label = "恢复默认",
        .variant = .ghost,
        .base_style = S.ButtonStyle{ .width = .{ .px = 236 }, .height = .{ .px = 24 }, .font_size = 11, .text_color = S.theme.current().accent_ink, .corner_radius = 6, .flex_shrink = 0 },
        .on_click = cx.on(ResetTabsClick, reset_click, ResetTabsClick.run),
    }).mount(pop.scope, cx);
    try pop.content.appendChild(cx.allocator, reset_btn);

    var range_buf: [96]u8 = undefined;
    const range_text = bound.controller.model.value.keys.rowText("按序号直达", &range_buf) catch "⌘1 – ⌘9";
    const trigger_btn = try ui.widgets.Button(.{
        .label = try controls.owned(bound.scope, range_text),
        .variant = .secondary,
        .base_style = shortcutStyle(),
        .hover_style = S.buttonHover(),
    }).mount(bound.scope, cx);
    trigger_btn.meta.ownership.meta.test_id = "settings.key.tabs_1_9";
    try pop.trigger.appendChild(cx.allocator, trigger_btn);
    try row.appendChild(cx.allocator, pop.wrapper);
    try state.rows.append(bound.scope.allocator, .{
        .node = row,
        .divider = divider,
        .label = "按序号直达 页签 tab_1 tab_2 tab_3 tab_4 tab_5 tab_6 tab_7 tab_8 tab_9 ⌘1 ⌘9",
        .action = .tab_1,
        .chord = try controls.owned(bound.scope, range_text),
        .digits_group = true,
    });
    try parent.appendChild(cx.allocator, row);
}

fn shortcutRow(cx: *ui.Cx, bound: *binding.Binding, parent: *ui.Node, label: []const u8, actions: []const keys.Action, state: *PageState) !void {
    const query = bound.controller.search_query;
    const section_id = if (parent.parent) |item| item.meta.ownership.meta.test_id orelse "" else "";
    const section_title = if (std.mem.eql(u8, section_id, "settings.keys.tabs")) "页签与分栏" else "终端与应用";
    var matched = binding.matches(query, label) or binding.matches(query, section_title) or binding.matches(query, "快捷键");
    for (actions) |action| if (try actionMatches(bound, query, action)) {
        matched = true;
    };
    if (!matched) return;
    var divider: ?*ui.Node = null;
    if (parent.children.items.len > 0) {
        divider = try ui.boxStyled(cx, S.rowDivider, .{});
        try parent.appendChild(cx.allocator, divider.?);
    }
    const row = try ui.boxStyled(cx, S.fieldRow, .{});
    row.setStyleInline(cx.allocator, .{ .min_height = 46, .padding = .{ .top = 8, .bottom = 8 }, .gap = 16 });
    row.meta.ownership.meta.test_id = try controls.stableId(bound.scope, "settings.key.row.", @tagName(actions[0]));
    const labels = try ui.boxStyled(cx, S.fieldLabel, .{});
    labels.setStyleInline(cx.allocator, .{ .direction = .row, .align_items = .center, .gap = 4 });
    try labels.appendChild(cx.allocator, try ui.textStyled(cx, S.label, label));
    if (actions[0] == .recent_tab or actions[0] == .accept_completion) {
        try labels.appendChild(cx.allocator, try controls.inlineHint(cx, bound, try controls.stableId(bound.scope, "settings.key.fixed.", @tagName(actions[0])), "保留给应用，不可修改", ui.icons.lock, S.theme.current().fg_2));
    }
    try row.appendChild(cx.allocator, labels);
    const group = try ui.boxStyled(cx, S.shortcutGroup, .{});
    group.setStyleInline(cx.allocator, .{ .height = .{ .px = 30 } });
    var last_chord: []const u8 = "";
    for (actions) |action| {
        const fixed = action == .recent_tab or action == .accept_completion;
        const click = try bound.scope.allocator.create(Click);
        click.* = .{ .bound = bound, .action = action };
        bound.scope.onCleanup(Click, click, Click.cleanup) catch |err| {
            bound.scope.allocator.destroy(click);
            return err;
        };
        var buffer: [96]u8 = undefined;
        const text = try keys.chordText(bound.controller.model.value.keys.get(action), &buffer);
        last_chord = try controls.owned(bound.scope, text);
        const node = try ui.widgets.Button(.{ .label = last_chord, .a11y_label = if (fixed) "此快捷键不可修改" else @tagName(action), .variant = .secondary, .disabled = fixed or bound.controller.state() == .saving, .on_click = cx.on(Click, click, Click.run), .base_style = shortcutStyle(), .hover_style = S.buttonHover() }).mount(bound.scope, cx);
        click.node = node;
        node.meta.ownership.meta.test_id = try controls.stableId(bound.scope, "settings.key.", @tagName(action));
        const tooltip = try @import("../../ui/control_hint.zig").mount(cx, bound.scope, node, if (fixed) "此快捷键不可修改" else "点击录制此动作的快捷键", .{ .id = try controls.stableId(bound.scope, "settings.key.tooltip.", @tagName(action)) });
        try group.appendChild(cx.allocator, tooltip.wrapper);
    }
    try row.appendChild(cx.allocator, group);
    try state.rows.append(bound.scope.allocator, .{ .node = row, .divider = divider, .label = label, .action = actions[0], .chord = last_chord });
    try parent.appendChild(cx.allocator, row);
}

fn actionMatches(bound: *binding.Binding, query: []const u8, action: keys.Action) !bool {
    var buffer: [96]u8 = undefined;
    return binding.matches(query, actionLabel(action)) or binding.matches(query, @tagName(action)) or
        binding.matches(query, try keys.chordText(bound.controller.model.value.keys.get(action), &buffer));
}

fn shortcutStyle() S.ButtonStyle {
    var style = S.shortcutButton(110, false);
    style.height = .{ .px = 28 };
    style.padding = .{ .left = 12, .right = 12 };
    style.font_size = 11.5;
    style.font_weight = 600;
    style.corner_radius = 7;
    return style;
}

fn actionLabel(action: keys.Action) []const u8 {
    return switch (action) {
        .new_tab => "新建会话",
        .close_tab => "关闭页签",
        .tab_1 => "直达第 1 个页签",
        .tab_2 => "直达第 2 个页签",
        .tab_3 => "直达第 3 个页签",
        .tab_4 => "直达第 4 个页签",
        .tab_5 => "直达第 5 个页签",
        .tab_6 => "直达第 6 个页签",
        .tab_7 => "直达第 7 个页签",
        .tab_8 => "直达第 8 个页签",
        .tab_9 => "直达第 9 个页签",
        .previous_tab => "上一个页签",
        .next_tab => "下一个页签",
        .recent_tab => "最近使用的页签",
        .split_vertical => "垂直分栏",
        .split_horizontal => "水平分栏",
        .previous_pane => "聚焦上一个分栏",
        .next_pane => "聚焦下一个分栏",
        .copy => "复制",
        .paste => "粘贴",
        .search => "搜索当前终端",
        .completion => "打开补全菜单",
        .accept_completion => "采纳补全",
        .quick_connect => "快速连接",
        .reconnect => "立即重连",
        .sidebar => "显示或隐藏侧栏",
        .ai => "AI 运维助手",
        .upload => "上传面板",
        .broadcast => "广播输入",
        .notes_float => "显示或隐藏笔记浮窗",
        .notes_directory => "显示或隐藏笔记目录",
    };
}

const Click = struct {
    bound: *binding.Binding,
    action: keys.Action,
    node: *ui.Node = undefined,
    close: ?ui.Handler(void) = null,
    fn cleanup(self: *Click) void {
        self.bound.scope.allocator.destroy(self);
    }
    fn run(self: *Click) void {
        if (self.bound.controller.state() == .saving or self.action == .recent_tab or self.action == .accept_completion) return;
        if (self.close) |c| c.invoke();
        self.bound.hooks.request_edit(self.bound.hooks.context, .{ .section = "keys", .key = @tagName(self.action) }, self.node);
    }
};
