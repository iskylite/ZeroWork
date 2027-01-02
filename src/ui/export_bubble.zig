//! Dedicated top-right floating bubble for Note document export progress,
//! completion (with Finder reveal / open file / 8s countdown), and failure.
//! Mounted directly in `cx.popover_portal_root` and explicitly included in
//! WebView occlusion collection by `plugin_window_host.zig`.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const host = @import("../host/notification_host.zig");
const Countdown = @import("notification_countdown.zig").View;

pub const test_id = "notes.export.bubble";
pub const bubble_width: f32 = 324;
pub const dismiss_duration_ms: u64 = 8000;

pub const State = enum { hidden, progress, done, failed };

pub const Callbacks = struct {
    context: *anyopaque,
    on_cancel: *const fn (*anyopaque) void,
    on_open_file: *const fn (*anyopaque, []const u8) void,
    on_reveal_in_finder: *const fn (*anyopaque, []const u8) void,
    on_choose_location: *const fn (*anyopaque) void,
    on_retry: *const fn (*anyopaque) void,
    on_dismiss: *const fn (*anyopaque) void,
};

fn secBtnStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .height = .{ .px = 26 },
        .padding = .{ .left = 10, .right = 10 },
        .align_items = .center,
        .justify = .center,
        .background = theme.current().surface_2,
        .border = .{ .radius = 6, .width = 0 },
        .flex_shrink = 0,
    };
}

fn priBtnStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .height = .{ .px = 26 },
        .padding = .{ .left = 10, .right = 10 },
        .align_items = .center,
        .justify = .center,
        .background = theme.current().action_accent,
        .border = .{ .radius = 6, .width = 0 },
        .flex_shrink = 0,
    };
}

fn closeBtnStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .{ .px = 20 },
        .height = .{ .px = 20 },
        .padding = .ZERO,
        .align_items = .center,
        .justify = .center,
        .background = ui.Color.TRANSPARENT,
        .border = .{ .radius = 6, .width = 0 },
        .flex_shrink = 0,
    };
}

pub const View = struct {
    cx: *ui.Cx,
    callbacks: Callbacks,
    state: State = .hidden,
    colors: ?theme.Colors = null,
    is_warning: bool = false,
    destination: ?[]u8 = null,
    expires_ms: u64 = 0,
    remaining_ms: u64 = dismiss_duration_ms,
    last_tick_ms: u64 = 0,

    root: *ui.Node,
    icon_progress: *ui.Node,
    icon_done: *ui.Node,
    icon_warn: *ui.Node,
    icon_failed: *ui.Node,
    title: *ui.Node,
    percent_label: *ui.Node,
    close_btn: *ui.Node,
    close_icon: *ui.Node,

    filename: *ui.Node,
    subtitle: *ui.Node,
    progress_track: *ui.Node,
    progress_fill: *ui.Node,
    divider: *ui.Node,

    footer: *ui.Node,
    countdown: Countdown,
    cancel_btn: *ui.Node,
    cancel_label: *ui.Node,
    reveal_btn: *ui.Node,
    reveal_label: *ui.Node,
    open_btn: *ui.Node,
    open_label: *ui.Node,
    choose_btn: *ui.Node,
    choose_label: *ui.Node,
    retry_btn: *ui.Node,
    retry_label: *ui.Node,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const portal = try cx.ensurePopoverPortalRoot();
        const self = try cx.allocator.create(View);
        errdefer cx.allocator.destroy(self);

        const c = theme.current();
        const root = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .right = .{ .px = 20 }, .top = .{ .px = 62 } },
            .width = .{ .px = bubble_width },
            .height = .{ .fit = .{} },
            .direction = .column,
            .padding = .{ .left = 16, .right = 16, .top = 14, .bottom = 14 },
            .gap = 8,
            .background = c.overlay,
            .glass = theme.toastGlass(),
            .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.toast },
            .shadow = .{ .color = c.shadow, .blur = 32, .offset_y = 12 },
            .overflow_hidden = true,
            .hit_behavior = .@"opaque",
            .z_index = 2100,
        }, .{});
        root.meta.ownership.meta.test_id = test_id;
        root.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
        root.setDisplay(.none);
        @import("floating_input.zig").protect(cx, root);

        // Header
        const header = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .px = 20 },
            .direction = .row,
            .align_items = .center,
            .gap = 8,
            .flex_shrink = 0,
        }, .{});
        try root.appendChild(cx.allocator, header);

        const icon_style: ui.Style = .{ .width = .{ .px = 15 }, .height = .{ .px = 15 }, .flex_shrink = 0 };
        const icon_progress = try ui.iconTint(cx, ui.icons.download, c.accent, icon_style);
        const icon_done = try ui.iconTint(cx, ui.icons.circle_check, c.ok_ink, icon_style);
        const icon_warn = try ui.iconTint(cx, ui.icons.triangle_alert, c.warn_ink, icon_style);
        const icon_failed = try ui.iconTint(cx, ui.icons.circle_alert, c.danger_ink, icon_style);
        for ([_]*ui.Node{ icon_progress, icon_done, icon_warn, icon_failed }) |icon| {
            icon.setDisplay(.none);
            try header.appendChild(cx.allocator, icon);
        }

        const title = try ui.text(cx, "", .{
            .font_size = 12,
            .font_weight = 600,
            .line_height = 18.0 / 12.0,
            .color = c.fg_1,
            .text_overflow = .ellipsis,
            .selectable = false,
        });
        title.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
        try header.appendChild(cx.allocator, title);

        const percent_label = try ui.text(cx, "", .{
            .font_size = 11,
            .font_weight = 600,
            .line_height = 16.0 / 11.0,
            .color = c.accent,
            .use_monospace_font = true,
            .selectable = false,
        });
        percent_label.setDisplay(.none);
        try header.appendChild(cx.allocator, percent_label);

        const close_btn = try ui.widgets.Button(.{
            .icon_only = true,
            .a11y_label = "关闭导出提示",
            .variant = .ghost,
            .base_style = closeBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleDismiss),
        }).mount(scope, cx);
        const close_icon = try ui.iconTint(cx, ui.icons.x, c.fg_2, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 });
        try close_btn.appendChild(cx.allocator, close_icon);
        close_btn.setDisplay(.none);
        try header.appendChild(cx.allocator, close_btn);

        // Body
        const filename = try ui.text(cx, "", .{
            .font_size = 11.5,
            .font_weight = 500,
            .line_height = 16.0 / 11.5,
            .color = c.fg_2,
            .text_overflow = .ellipsis,
            .selectable = false,
        });
        filename.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try root.appendChild(cx.allocator, filename);

        const subtitle = try ui.text(cx, "", .{
            .font_size = 10.5,
            .line_height = 15.0 / 10.5,
            .color = c.fg_3,
            .wrap = .word,
            .selectable = false,
        });
        subtitle.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try root.appendChild(cx.allocator, subtitle);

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
        try root.appendChild(cx.allocator, progress_track);

        const divider = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .px = 1 },
            .background = c.border.withAlpha(110),
            .flex_shrink = 0,
        }, .{});
        divider.setDisplay(.none);
        try root.appendChild(cx.allocator, divider);

        // Footer
        const footer = try ui.box(cx, .{
            .width = .fill(),
            .height = .{ .fit = .{} },
            .min_height = 26,
            .direction = .row,
            .align_items = .center,
            .justify = .end,
            .gap = 8,
            .padding = .{ .top = 2 },
            .flex_shrink = 0,
        }, .{});
        try root.appendChild(cx.allocator, footer);

        const countdown = try Countdown.mount(cx, footer, "notes.export.countdown");
        countdown.root.setStyleInline(cx.allocator, .{ .flex = 1, .justify = .start, .width = .{ .fit = .{} } });
        countdown.root.setDisplay(.none);

        const cancel_btn = try ui.widgets.Button(.{
            .variant = .secondary,
            .size = .xs,
            .a11y_label = "取消导出",
            .base_style = secBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleCancel),
        }).mount(scope, cx);
        const cancel_label = try ui.text(cx, "取消导出", btnTextStyle(c.fg_2));
        try cancel_btn.appendChild(cx.allocator, cancel_label);
        cancel_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, cancel_btn);

        const reveal_btn = try ui.widgets.Button(.{
            .variant = .secondary,
            .size = .xs,
            .a11y_label = "在访达中显示",
            .base_style = secBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleReveal),
        }).mount(scope, cx);
        const reveal_label = try ui.text(cx, "在访达中显示", btnTextStyle(c.fg_2));
        try reveal_btn.appendChild(cx.allocator, reveal_label);
        reveal_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, reveal_btn);

        const open_btn = try ui.widgets.Button(.{
            .variant = .primary,
            .size = .xs,
            .a11y_label = "打开文件",
            .base_style = priBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleOpen),
        }).mount(scope, cx);
        const open_label = try ui.text(cx, "打开文件", btnTextStyle(theme.actionForeground(c.action_accent)));
        try open_btn.appendChild(cx.allocator, open_label);
        open_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, open_btn);

        const choose_btn = try ui.widgets.Button(.{
            .variant = .secondary,
            .size = .xs,
            .a11y_label = "另选位置",
            .base_style = secBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleChoose),
        }).mount(scope, cx);
        const choose_label = try ui.text(cx, "另选位置", btnTextStyle(c.fg_2));
        try choose_btn.appendChild(cx.allocator, choose_label);
        choose_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, choose_btn);

        const retry_btn = try ui.widgets.Button(.{
            .variant = .primary,
            .size = .xs,
            .a11y_label = "重试导出",
            .base_style = priBtnStyle(cx.tokens),
            .on_click = cx.on(View, self, handleRetry),
        }).mount(scope, cx);
        const retry_label = try ui.text(cx, "重试导出", btnTextStyle(theme.actionForeground(c.action_accent)));
        try retry_btn.appendChild(cx.allocator, retry_label);
        retry_btn.setDisplay(.none);
        try footer.appendChild(cx.allocator, retry_btn);

        try portal.appendChild(cx.allocator, root);

        self.* = .{
            .cx = cx,
            .callbacks = callbacks,
            .colors = c,
            .root = root,
            .icon_progress = icon_progress,
            .icon_done = icon_done,
            .icon_warn = icon_warn,
            .icon_failed = icon_failed,
            .title = title,
            .percent_label = percent_label,
            .close_btn = close_btn,
            .close_icon = close_icon,
            .filename = filename,
            .subtitle = subtitle,
            .progress_track = progress_track,
            .progress_fill = progress_fill,
            .divider = divider,
            .footer = footer,
            .countdown = countdown,
            .cancel_btn = cancel_btn,
            .cancel_label = cancel_label,
            .reveal_btn = reveal_btn,
            .reveal_label = reveal_label,
            .open_btn = open_btn,
            .open_label = open_label,
            .choose_btn = choose_btn,
            .choose_label = choose_label,
            .retry_btn = retry_btn,
            .retry_label = retry_label,
        };
        root.behavior.events.on_hover = cx.on(View, self, handlePointerChanged);
        root.behavior.events.on_leave = cx.on(View, self, handlePointerChanged);
        return self;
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

    fn handlePointerChanged(self: *View) void {
        self.cx.requestRedraw();
    }

    fn handleCancel(self: *View) void {
        self.callbacks.on_cancel(self.callbacks.context);
    }

    fn handleOpen(self: *View) void {
        if (self.destination) |path| self.callbacks.on_open_file(self.callbacks.context, path);
    }

    fn handleReveal(self: *View) void {
        if (self.destination) |path| self.callbacks.on_reveal_in_finder(self.callbacks.context, path);
    }

    fn handleChoose(self: *View) void {
        self.callbacks.on_choose_location(self.callbacks.context);
    }

    fn handleRetry(self: *View) void {
        self.callbacks.on_retry(self.callbacks.context);
    }

    fn handleDismiss(self: *View) void {
        self.hide();
        self.callbacks.on_dismiss(self.callbacks.context);
    }

    fn setDestination(self: *View, path: ?[]const u8) void {
        if (self.destination) |old| self.cx.allocator.free(old);
        self.destination = null;
        if (path) |p| {
            self.destination = self.cx.allocator.dupe(u8, p) catch null;
        }
    }

    fn applyTheme(self: *View) void {
        const c = theme.current();
        self.colors = c;
        const rim = if (self.state == .failed) c.danger.withAlpha(110) else theme.glassRim();
        self.root.setStyleInline(self.cx.allocator, .{
            .background = c.overlay,
            .glass = theme.toastGlass(),
            .border = .{ .width = theme.glassRimWidth(), .color = rim, .radius = theme.radius.toast },
            .shadow = .{ .color = c.shadow, .blur = 32, .offset_y = 12 },
        });
        _ = self.icon_progress.setTint(c.accent);
        _ = self.icon_done.setTint(c.ok_ink);
        _ = self.icon_warn.setTint(c.warn_ink);
        _ = self.icon_failed.setTint(c.danger_ink);
        _ = self.close_icon.setTint(c.fg_2);
        self.title.setTextColor(if (self.state == .failed) c.danger_ink else c.fg_1);
        self.percent_label.setTextColor(c.accent);
        self.filename.setTextColor(if (self.state == .done) c.fg_1 else c.fg_2);
        self.subtitle.setTextColor(if (self.state == .failed) c.danger_ink else c.fg_3);
        self.progress_track.setBackground(c.surface_2);
        self.progress_fill.setBackground(c.accent);
        self.divider.setBackground(if (self.state == .failed) c.danger.withAlpha(64) else c.border.withAlpha(110));
        const pri_ink = theme.actionForeground(c.action_accent);
        for ([_]*ui.Node{ self.cancel_btn, self.reveal_btn, self.choose_btn }) |btn| {
            btn.setBackground(c.surface_2);
        }
        for ([_]*ui.Node{ self.cancel_label, self.reveal_label, self.choose_label }) |lbl| {
            lbl.setTextColor(c.fg_2);
        }
        for ([_]*ui.Node{ self.open_btn, self.retry_btn }) |btn| {
            btn.setBackground(c.action_accent);
        }
        for ([_]*ui.Node{ self.open_label, self.retry_label }) |lbl| {
            lbl.setTextColor(pri_ink);
        }
        self.countdown.retheme();
    }

    fn clampPosition(self: *View) void {
        const bounds = if (self.cx.root) |r| r.globalRect() else ui.ComputedRect{ .x = 0, .y = 0, .w = self.cx.viewport.width, .h = self.cx.viewport.height };
        const width = @min(bubble_width, @max(180, bounds.w - 24));
        self.root.setStyle(self.cx.allocator, .width, .{ .px = width });
        const x = @max(bounds.x + 12, bounds.x + bounds.w - width - 20);
        const y = @max(bounds.y + 12, bounds.y + 62);
        self.root.setStyle(self.cx.allocator, .inset, .{ .left = .{ .px = x }, .top = .{ .px = y } });
    }

    pub fn showProgress(self: *View, format_label: []const u8, file_name: []const u8, percent: u8, stage_text: []const u8) void {
        var title_buf: [64]u8 = undefined;
        const title_str = std.fmt.bufPrint(&title_buf, "正在导出 {s}", .{format_label}) catch "正在导出";
        self.showProgressTitled(title_str, file_name, percent, stage_text);
    }

    pub fn showProgressTitled(self: *View, title_str: []const u8, file_name: []const u8, percent: u8, stage_text: []const u8) void {
        self.state = .progress;
        self.is_warning = false;
        self.remaining_ms = 0;
        self.expires_ms = 0;
        self.root.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };

        self.title.setTextContent(self.cx.allocator, title_str) catch {};

        const clamped = @min(percent, 100);
        var pct_buf: [16]u8 = undefined;
        const pct_str = std.fmt.bufPrint(&pct_buf, "{d}%", .{clamped}) catch "";
        self.percent_label.setTextContent(self.cx.allocator, pct_str) catch {};

        self.filename.setTextContent(self.cx.allocator, file_name) catch {};
        self.subtitle.setTextContent(self.cx.allocator, stage_text) catch {};
        self.progress_fill.setStyle(self.cx.allocator, .width, .{ .percent = @floatFromInt(clamped) });

        self.icon_progress.setDisplay(.flex);
        self.icon_done.setDisplay(.none);
        self.icon_warn.setDisplay(.none);
        self.icon_failed.setDisplay(.none);
        self.percent_label.setDisplay(.flex);
        self.close_btn.setDisplay(.none);
        self.progress_track.setDisplay(.flex);
        self.divider.setDisplay(.none);
        self.countdown.root.setDisplay(.none);
        self.cancel_btn.setDisplay(.flex);
        self.reveal_btn.setDisplay(.none);
        self.open_btn.setDisplay(.none);
        self.choose_btn.setDisplay(.none);
        self.retry_btn.setDisplay(.none);

        self.applyTheme();
        self.clampPosition();
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    pub fn showDone(self: *View, title_str: []const u8, file_name: []const u8, meta_text: []const u8, is_warning: bool, destination_path: []const u8) void {
        self.state = .done;
        self.is_warning = is_warning;
        self.setDestination(destination_path);
        self.remaining_ms = dismiss_duration_ms;
        const now = (host.localClock() catch host.notifications.Clock{ .local_minute = 0, .monotonic_ms = 0 }).monotonic_ms;
        self.last_tick_ms = now;
        self.expires_ms = now + dismiss_duration_ms;
        self.root.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };

        self.title.setTextContent(self.cx.allocator, title_str) catch {};
        self.filename.setTextContent(self.cx.allocator, file_name) catch {};
        self.subtitle.setTextContent(self.cx.allocator, meta_text) catch {};

        self.icon_progress.setDisplay(.none);
        self.icon_done.setDisplay(if (is_warning) .none else .flex);
        self.icon_warn.setDisplay(if (is_warning) .flex else .none);
        self.icon_failed.setDisplay(.none);
        self.percent_label.setDisplay(.none);
        self.close_btn.setDisplay(.flex);
        self.progress_track.setDisplay(.none);
        self.divider.setDisplay(.flex);
        self.cancel_btn.setDisplay(.none);
        self.reveal_btn.setDisplay(.flex);
        self.open_btn.setDisplay(.flex);
        self.choose_btn.setDisplay(.none);
        self.retry_btn.setDisplay(.none);

        self.countdown.update(self.cx, self.remaining_ms, false) catch {};
        self.applyTheme();
        self.clampPosition();
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
        self.cx.scheduleRedrawAfterNs(200 * std.time.ns_per_ms);
    }

    pub fn showFailed(self: *View, title_str: []const u8, file_name: []const u8, error_text: []const u8) void {
        self.state = .failed;
        self.is_warning = false;
        self.remaining_ms = 0;
        self.expires_ms = 0;
        self.root.behavior.interaction.a11y = .{ .role = .alert, .live = "assertive" };

        self.title.setTextContent(self.cx.allocator, title_str) catch {};
        self.filename.setTextContent(self.cx.allocator, file_name) catch {};
        self.subtitle.setTextContent(self.cx.allocator, error_text) catch {};

        self.icon_progress.setDisplay(.none);
        self.icon_done.setDisplay(.none);
        self.icon_warn.setDisplay(.none);
        self.icon_failed.setDisplay(.flex);
        self.percent_label.setDisplay(.none);
        self.close_btn.setDisplay(.flex);
        self.progress_track.setDisplay(.none);
        self.divider.setDisplay(.flex);
        self.countdown.root.setDisplay(.none);
        self.cancel_btn.setDisplay(.none);
        self.reveal_btn.setDisplay(.none);
        self.open_btn.setDisplay(.none);
        self.choose_btn.setDisplay(.flex);
        self.retry_btn.setDisplay(.flex);

        self.applyTheme();
        self.clampPosition();
        self.root.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    fn isPaused(self: *const View) bool {
        const hovered = if (self.cx.hovered_node) |node|
            (node == self.root or node.isDescendantOf(self.root)) and self.root.globalRect().contains(self.cx.mouse_x, self.cx.mouse_y)
        else
            false;
        const focused = if (self.cx.focus_manager.getFocused()) |f|
            f == self.root or f.isDescendantOf(self.root)
        else
            false;
        return hovered or focused;
    }

    pub fn tick(self: *View, now_ms: u64) bool {
        if (self.state == .hidden) return false;
        if (self.colors == null or !std.meta.eql(self.colors.?, theme.current())) self.applyTheme();
        self.clampPosition();
        if (self.state != .done) return false;

        const paused = self.isPaused();
        const dt = if (self.last_tick_ms > 0 and now_ms > self.last_tick_ms) now_ms - self.last_tick_ms else 0;
        self.last_tick_ms = now_ms;
        if (!paused) {
            if (dt >= self.remaining_ms) {
                self.remaining_ms = 0;
                self.hide();
                return false;
            }
            self.remaining_ms -= dt;
        }
        self.countdown.update(self.cx, self.remaining_ms, paused) catch {};
        return true;
    }

    pub fn hide(self: *View) void {
        self.state = .hidden;
        self.remaining_ms = 0;
        self.expires_ms = 0;
        self.root.setDisplay(.none);
        self.cx.requestRedraw();
    }

    pub fn deinit(self: *View) void {
        if (self.destination) |old| self.cx.allocator.free(old);
        self.destination = null;
        if (self.root.parent) |parent| self.cx.detachChild(parent, self.root);
        self.cx.destroyDetached(self.root);
        self.cx.allocator.destroy(self);
    }
};
