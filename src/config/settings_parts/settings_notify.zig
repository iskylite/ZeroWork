const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const config = @import("../config.zig");
const controls = @import("settings_controls.zig");
const theme = controls.S.theme;
const Position = config.NotificationPosition;

pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.notifications");
    const query = bound.controller.search_query;
    if (binding.matches(query, "应用内通知 通知 弹出位置 通知位置 角落 左上 顶部居中 右上 左下 底部居中 右下 position")) {
        const section = try page.section("应用内通知", "", ui.icons.app_window, 60, "settings.notifications.placement", null);
        const pos_row = try ui.boxStyled(cx, controls.S.fieldRow, .{});
        pos_row.setStyleInline(cx.allocator, .{ .min_height = 84, .padding = .{ .top = 10, .bottom = 10 }, .gap = 16 });
        const pos_labels = try ui.boxStyled(cx, controls.S.fieldLabel, .{});
        try pos_labels.appendChild(cx.allocator, try ui.textStyled(cx, controls.S.label, "通知弹出位置"));
        const pos_desc = try ui.textStyled(cx, controls.S.sectionSummary, positionLabel(bound.controller.model.value.notify.position));
        pos_desc.meta.ownership.meta.test_id = "settings.notifications.position.label";
        try pos_labels.appendChild(cx.allocator, pos_desc);
        try pos_row.appendChild(cx.allocator, pos_labels);
        try pos_row.appendChild(cx.allocator, try PositionPicker.mount(cx, bound, pos_desc));
        try section.body.appendChild(cx.allocator, pos_row);
    }
    if (binding.matches(query, "事件提醒 通知 传输完成 断线 重连 AI 助手 回合 结束 终端 Bell 声音 transfer_done reconnect ai_ready bell")) {
        const section = try page.section("事件提醒", "后台事件与终端声音", ui.icons.bell, 48, "settings.notifications.events", null);
        try section.toggle(.{ .section = "notify", .key = "transfer_done" }, "后台传输完成", "仅离开应用时提醒。", null);
        try section.toggle(.{ .section = "notify", .key = "reconnect" }, "持续连接故障", "断线后自动重连停止并影响工作时提醒。", null);
        try section.toggle(.{ .section = "notify", .key = "ai_ready" }, "后台 AI 任务完成", "默认关闭；仅最终答复完成且离开应用时提醒。", null);
        try section.toggle(.{ .section = "notify", .key = "bell" }, "终端 Bell 声音", "", null);
        try section.addDivider();
        const row = try ui.boxStyled(cx, controls.S.fieldRow, .{});
        row.setStyleInline(cx.allocator, .{ .min_height = 54, .padding = .{ .top = 9, .bottom = 9 }, .gap = 12 });
        row.meta.ownership.meta.test_id = "settings.notifications.permission";
        const labels = try ui.boxStyled(cx, controls.S.fieldLabel, .{});
        labels.style.gap = 2;
        try labels.appendChild(cx.allocator, try ui.textStyled(cx, controls.S.label, "系统通知权限"));
        const help = if (bound.hooks.authorization_help) |read| read(bound.hooks.context) else "当前无法使用系统通知。";
        const status = permissionStatus(help);
        var sub_buf: [160]u8 = undefined;
        const sub_text = std.fmt.bufPrint(&sub_buf, "当前状态：{s} · 可在系统设置中管理", .{status}) catch status;
        const status_row = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 4 }, .{});
        try status_row.appendChild(cx.allocator, try ui.textStyled(cx, controls.S.note, try controls.owned(bound.scope, sub_text)));
        try status_row.appendChild(cx.allocator, try controls.inlineHint(cx, bound, "settings.notifications.permission.info", help, ui.icons.info, controls.S.theme.current().fg_2));
        try labels.appendChild(cx.allocator, status_row);
        try row.appendChild(cx.allocator, labels);
        if (!std.mem.eql(u8, status, "不可用") and !std.mem.eql(u8, status, "查询中…")) {
            const waiting = if (bound.hooks.authorization_feedback) |read| blk: {
                const feedback = read(bound.hooks.context) orelse break :blk false;
                break :blk std.mem.eql(u8, feedback, "正在等待系统通知授权结果…");
            } else false;
            if (waiting) {
                try row.appendChild(cx.allocator, try ui.textStyled(cx, controls.S.note, "等待授权…"));
            } else {
                const label = if (std.mem.eql(u8, status, "未授权")) "允许通知" else "打开系统设置";
                const action = try bound.actionButton(cx, .notification_permission, ui.icons.external_link, label, "settings.notifications.permission.open", false);
                action.button.setStyleInline(cx.allocator, .{ .height = .{ .px = 28 }, .padding = .{ .left = 14, .right = 14 }, .corner_radius = 14 });
                try row.appendChild(cx.allocator, action.wrapper);
            }
        }
        try section.body.appendChild(cx.allocator, row);
    }
    if (binding.matches(query, "注意标记 勿扰 非活跃 后台 标签 图标 跳动 圆点 时段 tab_dot quiet_hours")) {
        const section = try page.section("注意标记与勿扰", "标签跳动与勿扰时段", ui.icons.moon, 49, "settings.notifications.attention", null);
        try section.toggle(.{ .section = "notify", .key = "tab_dot" }, "后台标签图标跳动", "", null);
        try section.input(.{ .section = "notify", .key = "quiet_hours" }, "勿扰时段", "24 小时制，如 22:00-08:00；留空关闭勿扰，不影响后台任务。", null);
    }
    return page.finish();
}

const PositionPicker = struct {
    const choices = [_]struct { value: Position, label: []const u8, id: []const u8 }{
        .{ .value = .top_left, .label = "左上", .id = "settings.notifications.position.top_left" },
        .{ .value = .top_center, .label = "顶部居中", .id = "settings.notifications.position.top_center" },
        .{ .value = .top_right, .label = "右上", .id = "settings.notifications.position.top_right" },
        .{ .value = .bottom_left, .label = "左下", .id = "settings.notifications.position.bottom_left" },
        .{ .value = .bottom_center, .label = "底部居中", .id = "settings.notifications.position.bottom_center" },
        .{ .value = .bottom_right, .label = "右下", .id = "settings.notifications.position.bottom_right" },
    };

    const Choice = struct {
        picker: *PositionPicker,
        index: usize,
        button: *ui.Node,
        dot: *ui.Node,

        fn activate(self: *Choice) void {
            self.picker.choose(self.index);
        }

        fn onEvent(event: ui.events.Event, context: ?*anyopaque) ui.events.EventResult {
            const self: *Choice = @ptrCast(@alignCast(context orelse return .ignored));
            const key = switch (event) {
                .key_down => |key| key.key,
                else => return .ignored,
            };
            const step: usize = switch (key) {
                .left => choices.len - 1,
                .right => 1,
                .up, .down => 3,
                else => return .ignored,
            };
            self.picker.choose((self.index + step) % choices.len);
            return .stop;
        }
    };

    bound: *binding.Binding,
    selected: *ui.Signal(Position),
    label_node: ?*ui.Node = null,
    items: [choices.len]Choice = undefined,

    fn mount(cx: *ui.Cx, bound: *binding.Binding, label_node: ?*ui.Node) !*ui.Node {
        const self = try bound.scope.allocator.create(PositionPicker);
        bound.scope.adoptResource(@ptrCast(self), struct {
            fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
                allocator.destroy(@as(*PositionPicker, @ptrCast(@alignCast(raw))));
            }
        }.destroy) catch |err| {
            bound.scope.allocator.destroy(self);
            return err;
        };
        self.* = .{ .bound = bound, .selected = try bound.scope.createSignal(Position, bound.controller.model.value.notify.position), .label_node = label_node };
        const frame = try ui.boxStyled(cx, frameStyle, .{});
        frame.meta.ownership.meta.test_id = "settings.notifications.position";
        frame.behavior.interaction.a11y = .{ .role = .radiogroup, .label = "通知弹出位置" };
        try frame.appendChild(cx.allocator, try ui.boxStyled(cx, windowBar, .{}));
        for (0..2) |row_index| {
            const row = try ui.box(cx, .{ .width = .fill(), .direction = .row, .justify = .space_between }, .{});
            for (row_index * 3..(row_index + 1) * 3) |index| {
                const choice = choices[index];
                const item = &self.items[index];
                item.* = .{ .picker = self, .index = index, .button = undefined, .dot = undefined };
                item.button = try ui.widgets.Button(.{
                    .a11y_label = choice.label,
                    .variant = .ghost,
                    .icon_only = true,
                    .base_style = .{ .width = .{ .px = 34 }, .height = .{ .px = 18 }, .padding = ui.Padding.ZERO, .gap = 0, .justify = .center, .corner_radius = 6, .background = ui.Color.TRANSPARENT },
                    .on_click = cx.on(Choice, item, Choice.activate),
                    .on_event = &Choice.onEvent,
                    .event_context = @as(*anyopaque, item),
                }).mount(bound.scope, cx);
                item.button.meta.ownership.meta.test_id = choice.id;
                item.dot = try ui.box(cx, .{ .hit_behavior = .pass_through }, .{});
                item.dot.meta.ownership.meta.component_name = "WorkspaceGlass";
                try item.button.appendChild(cx.allocator, item.dot);
                try row.appendChild(cx.allocator, item.button);
                _ = try @import("../../ui/control_hint.zig").attach(cx, bound.scope, item.button, choice.label, .{});
            }
            try frame.appendChild(cx.allocator, row);
        }
        try bound.scope.createEffect(.{ .picker = self, .publication = try cx.themeSignal(bound.scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.picker.refresh();
            }
        }.run);
        return frame;
    }

    fn choose(self: *PositionPicker, index: usize) void {
        if (self.bound.appearance_disabled.peek()) return;
        const value = choices[index].value;
        if (self.bound.controller.model.value.notify.position != value) {
            self.bound.controller.editKey("notify", "position", .{ .text = @tagName(value) }) catch return;
            self.selected.set(value);
            if (self.label_node) |ln| ln.setTextContent(self.bound.cx.allocator, positionLabel(value)) catch {};
            self.bound.valuesChanged();
        }
        self.bound.cx.setFocus(self.items[index].button);
    }

    fn refresh(self: *PositionPicker) void {
        const selected = self.selected.get();
        const disabled = self.bound.appearance_disabled.get();
        const colors = theme.current();
        const dark = theme.currentName() == .dark;
        for (&self.items, choices) |*item, choice| {
            const checked = selected == choice.value;
            item.button.behavior.interaction.a11y = .{ .role = .radio, .label = choice.label, .checked = checked, .disabled = disabled };
            item.button.setTabIndex(if (checked) null else -1);
            item.button.setFocusable(!disabled);
            item.button.markInteractionDirty();
            const fill = if (checked) colors.action_accent else if (dark) ui.Color.WHITE.withAlpha(28) else ui.Color.lerp(colors.border.withAlpha(255), colors.overlay.withAlpha(255), 0.35);
            item.dot.setStyleInline(self.bound.cx.allocator, .{
                .width = .{ .px = 34 },
                .height = .{ .px = 18 },
                .background = fill,
                .glass = null,
                .border = .{ .width = 0.5, .color = if (checked) colors.action_accent else colors.border.withAlpha(if (dark) 60 else 120), .radius = 6 },
                .flex_shrink = 0,
            });
        }
    }

    fn frameStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
        const c = theme.current();
        const dark = theme.currentName() == .dark;
        return .{ .width = .{ .px = 134 }, .height = .{ .px = 68 }, .direction = .column, .justify = .space_between, .align_items = .center, .padding = ui.Padding.all(8), .background = if (dark) ui.Color.WHITE.withAlpha(14) else ui.Color.lerp(c.overlay.withAlpha(255), c.surface_2.withAlpha(255), 0.45), .border = .{ .width = 0.9, .color = if (dark) ui.Color.WHITE.withAlpha(32) else c.border.withAlpha(160), .radius = 11 } };
    }

    fn windowBar(_: *const ui.ThemeTokens) ui.BoxStyle {
        return .{ .width = .{ .px = 28 }, .height = .{ .px = 3 }, .background = theme.current().fg_2.withAlpha(120), .border = .{ .radius = 1.5 }, .hit_behavior = .pass_through };
    }
};

fn quietSummary(value: config.Config, buffer: []u8) ![]const u8 {
    const time = value.notify.quiet_hours;
    if (time.len != 11) return time;
    return std.fmt.bufPrint(buffer, "{s}–{s}", .{ time[0..5], time[6..11] });
}

fn positionLabel(pos: Position) []const u8 {
    return switch (pos) {
        .top_left => "显示在左上角",
        .top_center => "显示在顶部居中",
        .top_right => "显示在右上角",
        .bottom_left => "显示在左下角",
        .bottom_center => "显示在底部居中",
        .bottom_right => "显示在右下角",
    };
}

fn permissionStatus(help: []const u8) []const u8 {
    if (std.mem.indexOf(u8, help, "均关闭") != null) return "系统显示已关闭";
    if (std.mem.indexOf(u8, help, "已被拒绝") != null) return "已拒绝";
    if (std.mem.indexOf(u8, help, "临时授权") != null) return "临时授权";
    if (std.mem.indexOf(u8, help, "已获授权") != null) return "已允许";
    if (std.mem.indexOf(u8, help, "尚未授权") != null) return "未授权";
    if (std.mem.indexOf(u8, help, "正在查询") != null) return "查询中…";
    return "不可用";
}
