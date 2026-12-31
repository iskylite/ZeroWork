//! Dedicated centered modal bubble for application quit confirmation,
//! graceful shutdown progress, and blocked-resource recovery.
//! Mounted directly in `cx.popover_portal_root` with a full-window scrim so
//! WebView occlusion covers the entire slot and prevents input leakage.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");

pub const test_id = "app.quit.bubble";
pub const card_width: f32 = 324;

pub const State = enum { hidden, confirm, progress, blocked };

pub const QuitSummary = struct {
    active_terminals: usize = 0,
    active_transfers: usize = 0,
    transfer_percent: u8 = 0,
    unsaved_notes: usize = 0,
    restore_on_launch: bool = true,

    pub fn hasActiveWork(self: QuitSummary) bool {
        return self.active_terminals > 0 or self.active_transfers > 0 or self.unsaved_notes > 0;
    }
};

pub const QuitProgress = struct {
    snapshot_done: bool = false,
    sessions_done: bool = false,
    transfers_done: bool = false,

    pub fn completedCount(self: QuitProgress) usize {
        var n: usize = 0;
        if (self.snapshot_done) n += 1;
        if (self.sessions_done) n += 1;
        if (self.transfers_done) n += 1;
        return n;
    }
};

pub const Callbacks = struct {
    context: *anyopaque,
    on_confirm_quit: *const fn (*anyopaque, bool) void,
    on_cancel_quit: *const fn (*anyopaque) void,
    on_continue_waiting: *const fn (*anyopaque) void,
    on_force_quit: *const fn (*anyopaque) void,
};

fn secBtnStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .height = .{ .px = 28 },
        .padding = .{ .left = 12, .right = 12 },
        .align_items = .center,
        .justify = .center,
        .background = theme.current().surface_2,
        .border = .{ .radius = 7, .width = 0 },
        .flex_shrink = 0,
    };
}

fn dangerBtnStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .height = .{ .px = 28 },
        .padding = .{ .left = 12, .right = 12 },
        .align_items = .center,
        .justify = .center,
        .background = theme.current().action_danger,
        .border = .{ .radius = 7, .width = 0 },
        .flex_shrink = 0,
    };
}

fn closeBtnStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .{ .px = 22 },
        .height = .{ .px = 22 },
        .padding = .ZERO,
        .align_items = .center,
        .justify = .center,
        .background = ui.Color.TRANSPARENT,
        .border = .{ .radius = 6, .width = 0 },
        .flex_shrink = 0,
    };
}

fn btnTextStyle(color: ui.Color) ui.TextStyle {
    return .{
        .font_size = 11,
        .font_weight = 500,
        .line_height = 16.0 / 11.0,
        .color = color,
        .selectable = false,
    };
}

const ListRow = struct {
    root: *ui.Node,
    icon_ok: *ui.Node,
    icon_active: *ui.Node,
    label: *ui.Node,
    tag: *ui.Node,
};

pub const View = struct {
    cx: *ui.Cx,
    callbacks: Callbacks,
    state: State = .hidden,
    colors: ?theme.Colors = null,
    restore_on_launch: bool = true,

    root: *ui.Node,
    card: *ui.Node,
    badge: *ui.Node,
    icon_power: *ui.Node,
    icon_spin: *ui.Node,
    icon_warn: *ui.Node,
    title: *ui.Node,
    step_counter: *ui.Node,
    close_btn: *ui.Node,
    close_icon: *ui.Node,
    body_copy: *ui.Node,

    progress_track: *ui.Node,
    progress_fill: *ui.Node,

    group_card: *ui.Node,
    rows: [3]ListRow,
    dividers: [2]*ui.Node,

    blocker_card: *ui.Node,
    blocker_title: *ui.Node,
    blocker_detail: *ui.Node,

    restore_row: *ui.Node,
    restore_box: *ui.Node,
    restore_check: *ui.Node,
    restore_label: *ui.Node,

    footer: *ui.Node,
    footer_note: *ui.Node,
    wait_btn: *ui.Node,
    wait_label: *ui.Node,
    cancel_btn: *ui.Node,
    cancel_label: *ui.Node,
    confirm_btn: *ui.Node,
    confirm_label: *ui.Node,
    force_btn: *ui.Node,
    force_label: *ui.Node,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const portal = try cx.ensurePopoverPortalRoot();
        const self = try cx.allocator.create(View);
        errdefer cx.allocator.destroy(self);

        const c = theme.current();
        const root = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 }, .right = .{ .px = 0 }, .bottom = .{ .px = 0 } },
            .width = .fill(),
            .height = .fill(),
            .align_items = .center,
            .justify = .center,
            .background = ui.Color.rgba(26, 34, 24, 38),
            .hit_behavior = .@"opaque",
            .z_index = 2200,
        }, .{});
        root.meta.ownership.meta.test_id = test_id;
        root.behavior.interaction.a11y = .{ .role = .dialog, .live = "polite" };
        root.setDisplay(.none);
        @import("floating_input.zig").protect(cx, root);

        const card = try ui.box(cx, .{
            .width = .{ .px = card_width },
            .height = .{ .fit = .{} },
            .direction = .column,
            .padding = .{ .left = 16, .right = 16, .top = 16, .bottom = 16 },
            .gap = 12,
            .background = c.overlay,
            .glass = theme.floatingPaneGlass(),
            .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog },
            .shadow = theme.floatingPaneShadow(),
            .hit_behavior = .@"opaque",
        }, .{});
        try root.appendChild(cx.allocator, card);

        // Header
        const header = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .px = 28 },
            .direction = .row,
            .align_items = .center,
            .gap = 10,
            .flex_shrink = 0,
        }, .{});
        try card.appendChild(cx.allocator, header);

        const badge = try ui.box(cx, .{
            .width = .{ .px = 28 },
            .height = .{ .px = 28 },
            .align_items = .center,
            .justify = .center,
            .background = theme.states().tag_danger,
            .border = .{ .radius = 8, .width = 0 },
            .flex_shrink = 0,
        }, .{});
        const icon_style: ui.Style = .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 };
        const icon_power = try ui.iconTint(cx, ui.icons.log_out, c.danger_ink, icon_style);
        const icon_spin = try ui.iconTint(cx, ui.icons.clock, c.accent, icon_style);
        const icon_warn = try ui.iconTint(cx, ui.icons.triangle_alert, c.warn_ink, icon_style);
        for ([_]*ui.Node{ icon_power, icon_spin, icon_warn }) |ic| {
            ic.setDisplay(.none);
            try badge.appendChild(cx.allocator, ic);
        }
        try header.appendChild(cx.allocator, badge);

        const title = try ui.text(cx, "", .{
            .font_size = 13.5,
            .font_weight = 600,
            .line_height = 19.0 / 13.5,
            .color = c.fg_1,
            .selectable = false,
        });
        title.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
        try header.appendChild(cx.allocator, title);

        const step_counter = try ui.text(cx, "", .{
            .font_size = 11,
            .font_weight = 600,
            .line_height = 16.0 / 11.0,
            .color = c.fg_2,
            .use_monospace_font = true,
            .selectable = false,
        });
        step_counter.setDisplay(.none);
        try header.appendChild(cx.allocator, step_counter);

        const close_btn = try ui.widgets.Button(.{
            .icon_only = true,
            .a11y_label = "取消退出",
            .variant = .ghost,
            .base_style = closeBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleCancel),
        }).mount(scope, cx);
        const close_icon = try ui.iconTint(cx, ui.icons.x, c.fg_2, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 });
        try close_btn.appendChild(cx.allocator, close_icon);
        close_btn.setDisplay(.none);
        try header.appendChild(cx.allocator, close_btn);

        // Copy
        const body_copy = try ui.text(cx, "", .{
            .font_size = 11,
            .line_height = 16.0 / 11.0,
            .color = c.fg_2,
            .wrap = .word,
            .selectable = false,
        });
        body_copy.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try card.appendChild(cx.allocator, body_copy);

        // Progress bar
        const progress_track = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .px = 4 },
            .background = c.surface_2,
            .border = .{ .radius = 2, .width = 0 },
            .overflow_hidden = true,
            .flex_shrink = 0,
        }, .{});
        const progress_fill = try ui.box(cx, .{
            .width = .{ .percent = 0 },
            .height = .{ .px = 4 },
            .background = c.accent,
            .border = .{ .radius = 2, .width = 0 },
        }, .{});
        try progress_track.appendChild(cx.allocator, progress_fill);
        progress_track.setDisplay(.none);
        try card.appendChild(cx.allocator, progress_track);

        // Grouped 3-row summary / checklist
        const group_card = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .fit = .{} },
            .direction = .column,
            .background = c.surface_1,
            .border = .{ .width = 1, .color = c.border.withAlpha(110), .radius = 8 },
            .flex_shrink = 0,
        }, .{});
        var rows: [3]ListRow = undefined;
        var dividers: [2]*ui.Node = undefined;
        for (0..3) |i| {
            if (i > 0) {
                dividers[i - 1] = try ui.box(cx, .{
                    .width = .fill(),
                    .height = .{ .px = 1 },
                    .margin = .{ .left = 12, .right = 12 },
                    .background = c.border.withAlpha(80),
                    .flex_shrink = 0,
                }, .{});
                try group_card.appendChild(cx.allocator, dividers[i - 1]);
            }
            const r = try ui.box(cx, .{
                .width = .fill(),
                .height = .{ .px = 38 },
                .direction = .row,
                .align_items = .center,
                .padding = .{ .left = 12, .right = 12 },
                .gap = 8,
                .flex_shrink = 0,
            }, .{});
            const row_ic_ok = try ui.iconTint(cx, ui.icons.circle_check, c.ok_ink, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
            const row_ic_active = try ui.iconTint(cx, ui.icons.clock, c.fg_2, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
            row_ic_active.setDisplay(.none);
            const row_label = try ui.text(cx, "", .{
                .font_size = 11.5,
                .font_weight = 500,
                .line_height = 16.0 / 11.5,
                .color = c.fg_1,
                .text_overflow = .ellipsis,
                .selectable = false,
            });
            row_label.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
            const row_tag = try ui.text(cx, "", .{
                .font_size = 10.5,
                .font_weight = 500,
                .line_height = 15.0 / 10.5,
                .color = c.fg_3,
                .selectable = false,
            });
            try r.appendChild(cx.allocator, row_ic_ok);
            try r.appendChild(cx.allocator, row_ic_active);
            try r.appendChild(cx.allocator, row_label);
            try r.appendChild(cx.allocator, row_tag);
            try group_card.appendChild(cx.allocator, r);
            rows[i] = .{ .root = r, .icon_ok = row_ic_ok, .icon_active = row_ic_active, .label = row_label, .tag = row_tag };
        }
        try card.appendChild(cx.allocator, group_card);

        // Blocked task card
        const blocker_card = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .fit = .{} },
            .direction = .column,
            .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
            .gap = 4,
            .background = theme.states().tag_warn,
            .border = .{ .width = 1, .color = c.warn.withAlpha(90), .radius = 8 },
            .flex_shrink = 0,
        }, .{});
        const blocker_title = try ui.text(cx, "", .{
            .font_size = 11.5,
            .font_weight = 500,
            .line_height = 16.0 / 11.5,
            .color = c.fg_1,
            .text_overflow = .ellipsis,
            .selectable = false,
        });
        const blocker_detail = try ui.text(cx, "", .{
            .font_size = 10.5,
            .line_height = 15.0 / 10.5,
            .color = c.warn_ink,
            .wrap = .word,
            .selectable = false,
        });
        try blocker_card.appendChild(cx.allocator, blocker_title);
        try blocker_card.appendChild(cx.allocator, blocker_detail);
        blocker_card.setDisplay(.none);
        try card.appendChild(cx.allocator, blocker_card);

        // Restore checkbox row
        const restore_row = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .px = 20 },
            .direction = .row,
            .align_items = .center,
            .gap = 8,
            .hit_behavior = .@"opaque",
            .flex_shrink = 0,
        }, .{});
        const restore_box = try ui.box(cx, .{
            .width = .{ .px = 14 },
            .height = .{ .px = 14 },
            .align_items = .center,
            .justify = .center,
            .background = c.accent,
            .border = .{ .width = 1, .color = c.accent, .radius = 3.5 },
            .flex_shrink = 0,
        }, .{});
        const restore_check = try ui.iconTint(cx, ui.icons.check, ui.Color.WHITE, .{ .width = .{ .px = 10 }, .height = .{ .px = 10 }, .flex_shrink = 0 });
        try restore_box.appendChild(cx.allocator, restore_check);
        const restore_label = try ui.text(cx, "下次启动时恢复当前窗口与页签", .{
            .font_size = 11,
            .line_height = 16.0 / 11.0,
            .color = c.fg_2,
            .selectable = false,
        });
        try restore_row.appendChild(cx.allocator, restore_box);
        try restore_row.appendChild(cx.allocator, restore_label);
        restore_row.behavior.events.on_click = cx.on(View, self, handleToggleRestore);
        try card.appendChild(cx.allocator, restore_row);

        // Footer
        const footer = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .fit = .{} },
            .min_height = 28,
            .direction = .row,
            .align_items = .center,
            .justify = .end,
            .gap = 8,
            .padding = .{ .top = 2 },
            .flex_shrink = 0,
        }, .{});
        try card.appendChild(cx.allocator, footer);

        const footer_note = try ui.text(cx, "不会强制结束进程", .{
            .font_size = 10.5,
            .line_height = 15.0 / 10.5,
            .color = c.fg_3,
            .selectable = false,
        });
        footer_note.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
        footer_note.setDisplay(.none);
        try footer.appendChild(cx.allocator, footer_note);

        const wait_btn = try ui.widgets.Button(.{
            .variant = .secondary,
            .size = .xs,
            .a11y_label = "继续等待",
            .base_style = secBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleWait),
        }).mount(scope, cx);
        const wait_label = try ui.text(cx, "继续等待", btnTextStyle(c.fg_2));
        try wait_btn.appendChild(cx.allocator, wait_label);
        wait_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, wait_btn);

        const cancel_btn = try ui.widgets.Button(.{
            .variant = .secondary,
            .size = .xs,
            .a11y_label = "取消",
            .base_style = secBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleCancel),
        }).mount(scope, cx);
        const cancel_label = try ui.text(cx, "取消", btnTextStyle(c.fg_2));
        try cancel_btn.appendChild(cx.allocator, cancel_label);
        try footer.appendChild(cx.allocator, cancel_btn);

        const confirm_btn = try ui.widgets.Button(.{
            .variant = .danger,
            .size = .xs,
            .a11y_label = "保存并退出",
            .base_style = dangerBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleConfirm),
        }).mount(scope, cx);
        const confirm_label = try ui.text(cx, "保存并退出", btnTextStyle(ui.Color.WHITE));
        try confirm_btn.appendChild(cx.allocator, confirm_label);
        try footer.appendChild(cx.allocator, confirm_btn);

        const force_btn = try ui.widgets.Button(.{
            .variant = .danger,
            .size = .xs,
            .a11y_label = "强制退出",
            .base_style = dangerBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleForce),
        }).mount(scope, cx);
        const force_label = try ui.text(cx, "强制退出", btnTextStyle(ui.Color.WHITE));
        try force_btn.appendChild(cx.allocator, force_label);
        force_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, force_btn);

        try portal.appendChild(cx.allocator, root);

        self.* = .{
            .cx = cx,
            .callbacks = callbacks,
            .colors = c,
            .root = root,
            .card = card,
            .badge = badge,
            .icon_power = icon_power,
            .icon_spin = icon_spin,
            .icon_warn = icon_warn,
            .title = title,
            .step_counter = step_counter,
            .close_btn = close_btn,
            .close_icon = close_icon,
            .body_copy = body_copy,
            .progress_track = progress_track,
            .progress_fill = progress_fill,
            .group_card = group_card,
            .rows = rows,
            .dividers = dividers,
            .blocker_card = blocker_card,
            .blocker_title = blocker_title,
            .blocker_detail = blocker_detail,
            .restore_row = restore_row,
            .restore_box = restore_box,
            .restore_check = restore_check,
            .restore_label = restore_label,
            .footer = footer,
            .footer_note = footer_note,
            .wait_btn = wait_btn,
            .wait_label = wait_label,
            .cancel_btn = cancel_btn,
            .cancel_label = cancel_label,
            .confirm_btn = confirm_btn,
            .confirm_label = confirm_label,
            .force_btn = force_btn,
            .force_label = force_label,
        };
        return self;
    }

    fn handleToggleRestore(self: *View) void {
        self.restore_on_launch = !self.restore_on_launch;
        self.syncRestoreCheckbox();
        self.cx.requestRedraw();
    }

    fn handleConfirm(self: *View) void {
        self.callbacks.on_confirm_quit(self.callbacks.context, self.restore_on_launch);
    }

    fn handleCancel(self: *View) void {
        self.callbacks.on_cancel_quit(self.callbacks.context);
    }

    fn handleWait(self: *View) void {
        self.callbacks.on_continue_waiting(self.callbacks.context);
    }

    fn handleForce(self: *View) void {
        self.callbacks.on_force_quit(self.callbacks.context);
    }

    fn syncRestoreCheckbox(self: *View) void {
        const c = theme.current();
        if (self.restore_on_launch) {
            self.restore_box.setStyleInline(self.cx.allocator, .{
                .background = c.accent,
                .border = .{ .width = 1, .color = c.accent, .radius = 3.5 },
            });
            self.restore_check.setDisplay(.flex);
        } else {
            self.restore_box.setStyleInline(self.cx.allocator, .{
                .background = c.well,
                .border = .{ .width = 1, .color = c.well_border, .radius = 3.5 },
            });
            self.restore_check.setDisplay(.none);
        }
    }

    fn applyTheme(self: *View) void {
        const c = theme.current();
        self.colors = c;
        const rim = if (self.state == .blocked) c.warn.withAlpha(110) else theme.glassRim();
        self.card.setStyleInline(self.cx.allocator, .{
            .background = c.overlay,
            .glass = theme.floatingPaneGlass(),
            .border = .{ .width = theme.glassRimWidth(), .color = rim, .radius = theme.radius.dialog },
            .shadow = theme.floatingPaneShadow(),
        });
        self.badge.setBackground(switch (self.state) {
            .blocked => theme.states().tag_warn,
            .progress => theme.states().tag_ok,
            else => theme.states().tag_danger,
        });
        _ = self.icon_power.setTint(c.danger_ink);
        _ = self.icon_spin.setTint(c.accent);
        _ = self.icon_warn.setTint(c.warn_ink);
        _ = self.close_icon.setTint(c.fg_2);
        self.title.setTextColor(c.fg_1);
        self.step_counter.setTextColor(c.fg_2);
        self.body_copy.setTextColor(c.fg_2);
        self.progress_track.setBackground(c.surface_2);
        self.progress_fill.setBackground(c.accent);
        self.group_card.setStyleInline(self.cx.allocator, .{
            .background = c.surface_1,
            .border = .{ .width = 1, .color = c.border.withAlpha(110), .radius = 8 },
        });
        for (self.dividers) |div| div.setBackground(c.border.withAlpha(80));
        self.blocker_card.setStyleInline(self.cx.allocator, .{
            .background = theme.states().tag_warn,
            .border = .{ .width = 1, .color = c.warn.withAlpha(90), .radius = 8 },
        });
        self.blocker_title.setTextColor(c.fg_1);
        self.blocker_detail.setTextColor(c.warn_ink);
        self.restore_label.setTextColor(c.fg_2);
        self.footer_note.setTextColor(c.fg_3);
        for ([_]*ui.Node{ self.wait_btn, self.cancel_btn }) |b| b.setBackground(c.surface_2);
        for ([_]*ui.Node{ self.wait_label, self.cancel_label }) |l| l.setTextColor(c.fg_2);
        for ([_]*ui.Node{ self.confirm_btn, self.force_btn }) |b| b.setBackground(c.action_danger);
        const danger_ink = theme.actionForeground(c.action_danger);
        for ([_]*ui.Node{ self.confirm_label, self.force_label }) |l| l.setTextColor(danger_ink);
        self.syncRestoreCheckbox();
    }

    pub fn showConfirm(self: *View, summary: QuitSummary) void {
        self.state = .confirm;
        self.restore_on_launch = summary.restore_on_launch;
        const c = theme.current();

        self.icon_power.setDisplay(.flex);
        self.icon_spin.setDisplay(.none);
        self.icon_warn.setDisplay(.none);
        self.step_counter.setDisplay(.none);
        self.close_btn.setDisplay(.flex);
        self.title.setTextContent(self.cx.allocator, "退出 ZeroWork？") catch {};
        self.body_copy.setTextContent(self.cx.allocator, "以下任务仍在运行，退出前将保存笔记并结束会话：") catch {};
        self.body_copy.setDisplay(.flex);
        self.progress_track.setDisplay(.none);
        self.blocker_card.setDisplay(.none);
        self.restore_row.setDisplay(.flex);
        self.group_card.setDisplay(.flex);

        var shown: usize = 0;
        var buf0: [64]u8 = undefined;
        var buf1: [64]u8 = undefined;
        var buf2: [64]u8 = undefined;
        var tag_buf: [32]u8 = undefined;

        if (summary.active_terminals > 0) {
            const label = std.fmt.bufPrint(&buf0, "{d} 个活跃终端会话", .{summary.active_terminals}) catch "活跃终端会话";
            self.setSummaryRow(shown, ui.icons.terminal, c.ok_ink, label, "SSH · 本地", c.fg_3);
            shown += 1;
        }
        if (summary.active_transfers > 0) {
            const label = std.fmt.bufPrint(&buf1, "{d} 项文件传输进行中", .{summary.active_transfers}) catch "文件传输进行中";
            const tag = std.fmt.bufPrint(&tag_buf, "{d}%", .{@min(summary.transfer_percent, 100)}) catch "进行中";
            self.setSummaryRow(shown, ui.icons.download, c.ok_ink, label, tag, c.accent);
            shown += 1;
        }
        if (summary.unsaved_notes > 0) {
            const label = std.fmt.bufPrint(&buf2, "{d} 篇笔记有未保存修改", .{summary.unsaved_notes}) catch "未保存笔记";
            self.setSummaryRow(shown, ui.icons.notebook, c.warn_ink, label, "自动保存", c.warn_ink);
            shown += 1;
        }
        for (0..3) |i| {
            self.rows[i].root.setDisplay(if (i < shown) .flex else .none);
            if (i > 0) self.dividers[i - 1].setDisplay(if (i < shown) .flex else .none);
        }

        self.footer_note.setDisplay(.none);
        self.wait_btn.setDisplay(.none);
        self.cancel_btn.setDisplay(.flex);
        self.cancel_label.setTextContent(self.cx.allocator, "取消") catch {};
        self.confirm_btn.setDisplay(.flex);
        self.force_btn.setDisplay(.none);

        self.applyTheme();
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    fn setSummaryRow(self: *View, idx: usize, _: ui.SvgAsset, tint: ui.Color, label: []const u8, tag: []const u8, tag_color: ui.Color) void {
        if (idx >= 3) return;
        const row = &self.rows[idx];
        row.icon_ok.setDisplay(.flex);
        row.icon_active.setDisplay(.none);
        _ = row.icon_ok.setTint(tint);
        row.label.setTextContent(self.cx.allocator, label) catch {};
        row.tag.setTextContent(self.cx.allocator, tag) catch {};
        row.tag.setTextColor(tag_color);
    }

    pub fn showProgress(self: *View, steps: QuitProgress) void {
        self.state = .progress;
        const c = theme.current();
        const done = steps.completedCount();

        self.icon_power.setDisplay(.none);
        self.icon_spin.setDisplay(.flex);
        self.icon_warn.setDisplay(.none);
        self.step_counter.setDisplay(.flex);
        self.close_btn.setDisplay(.none);
        self.title.setTextContent(self.cx.allocator, "正在退出 ZeroWork…") catch {};
        var count_buf: [16]u8 = undefined;
        const count_str = std.fmt.bufPrint(&count_buf, "{d} / 3", .{done}) catch "0 / 3";
        self.step_counter.setTextContent(self.cx.allocator, count_str) catch {};
        self.body_copy.setDisplay(.none);
        self.progress_track.setDisplay(.flex);
        const pct: f32 = (@as(f32, @floatFromInt(done)) / 3.0) * 100.0;
        self.progress_fill.setStyle(self.cx.allocator, .width, .{ .percent = @max(12.0, pct) });
        self.blocker_card.setDisplay(.none);
        self.restore_row.setDisplay(.none);
        self.group_card.setDisplay(.flex);

        const step_defs = [_]struct { label: []const u8, completed: bool }{
            .{ .label = "保存笔记与工作区快照", .completed = steps.snapshot_done },
            .{ .label = "断开远端 SSH 会话与转发", .completed = steps.sessions_done },
            .{ .label = "等待文件传输收尾与释放句柄", .completed = steps.transfers_done },
        };
        for (step_defs, 0..) |s, i| {
            const row = &self.rows[i];
            row.root.setDisplay(.flex);
            if (i > 0) self.dividers[i - 1].setDisplay(.flex);
            row.icon_ok.setDisplay(if (s.completed) .flex else .none);
            row.icon_active.setDisplay(if (s.completed) .none else .flex);
            _ = row.icon_ok.setTint(c.ok_ink);
            _ = row.icon_active.setTint(c.accent);
            row.label.setTextContent(self.cx.allocator, s.label) catch {};
            row.tag.setTextContent(self.cx.allocator, if (s.completed) "已完成" else "进行中") catch {};
            row.tag.setTextColor(if (s.completed) c.ok_ink else c.fg_2);
        }

        self.footer_note.setDisplay(.flex);
        self.wait_btn.setDisplay(.none);
        self.cancel_btn.setDisplay(.flex);
        self.cancel_label.setTextContent(self.cx.allocator, "取消退出") catch {};
        self.confirm_btn.setDisplay(.none);
        self.force_btn.setDisplay(.none);

        self.applyTheme();
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    pub fn showBlocked(self: *View, blocker_name: []const u8, elapsed_seconds: u64) void {
        self.state = .blocked;

        self.icon_power.setDisplay(.none);
        self.icon_spin.setDisplay(.none);
        self.icon_warn.setDisplay(.flex);
        self.step_counter.setDisplay(.none);
        self.close_btn.setDisplay(.none);
        self.title.setTextContent(self.cx.allocator, "部分后台任务尚未释放") catch {};
        self.body_copy.setTextContent(self.cx.allocator, "以下任务等待超过 5 秒，应用尚未退出：") catch {};
        self.body_copy.setDisplay(.flex);
        self.progress_track.setDisplay(.none);
        self.group_card.setDisplay(.none);
        self.blocker_card.setDisplay(.flex);
        self.restore_row.setDisplay(.none);

        self.blocker_title.setTextContent(self.cx.allocator, blocker_name) catch {};
        var detail_buf: [96]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, "等待远端连接关闭确认 · 已耗时 {d} 秒", .{elapsed_seconds}) catch "等待远端连接关闭确认";
        self.blocker_detail.setTextContent(self.cx.allocator, detail) catch {};

        self.footer_note.setDisplay(.none);
        self.wait_btn.setDisplay(.flex);
        self.cancel_btn.setDisplay(.flex);
        self.cancel_label.setTextContent(self.cx.allocator, "取消退出") catch {};
        self.confirm_btn.setDisplay(.none);
        self.force_btn.setDisplay(.flex);

        self.applyTheme();
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    pub fn hide(self: *View) void {
        self.state = .hidden;
        self.root.setDisplay(.none);
        self.cx.requestRedraw();
    }

    pub fn deinit(self: *View) void {
        if (self.root.parent) |parent| self.cx.detachChild(parent, self.root);
        self.cx.destroyDetached(self.root);
        self.cx.allocator.destroy(self);
    }
};
