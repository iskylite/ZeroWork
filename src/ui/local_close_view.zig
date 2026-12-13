//! Frozen local-close details; no process operation occurs before confirmation.
const std = @import("std");
const ui = @import("ui");
const styles = @import("local_close_styles.zig");
const theme = @import("app_theme.zig");
const SessionId = @import("session_lifecycle.zig").SessionId;
const Risk = @import("../host/process_service.zig").CloseRiskSnapshot;
pub const Hooks = struct {
    context: *anyopaque,
    resolve: *const fn (*anyopaque, SessionId, bool) void,
    overlay_owner: ?*const fn (*anyopaque, SessionId) ?*ui.Node = null,
};
pub const View = struct {
    cx: *ui.Cx,
    hooks: Hooks,
    open: *ui.Signal(bool),
    overlay: *ui.Node,
    session: ?SessionId = null,
    identity: *ui.Node,
    risk_title: *ui.Node,
    risk_detail: *ui.Node,
    extra_text: *ui.Node,
    scroll: ui.widgets.ScrollAreaResult = undefined,
    dialog: *ui.Node,
    body: *ui.Node,
    actions: *ui.Node = undefined,
    action_spacer: *ui.Node = undefined,
    cancel_button: *ui.Node,
    compact: bool = false,
    stacked: bool = false,
    focus_pending: bool = false,
    confirm_button: *ui.Node = undefined,
    risk: *ui.Node = undefined,
    title_icon: *ui.Node = undefined,
    notice: *ui.Node = undefined,
    colors: theme.Colors = undefined,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, hooks: Hooks) !*View {
        const self = try cx.allocator.create(View);
        errdefer cx.allocator.destroy(self);
        const open = try scope.createSignal(bool, false);
        self.* = .{ .cx = cx, .hooks = hooks, .open = open, .overlay = undefined, .identity = undefined, .risk_title = undefined, .risk_detail = undefined, .extra_text = undefined, .dialog = undefined, .body = undefined, .cancel_button = undefined, .colors = theme.current() };
        const modal = try ui.widgets.Modal(.{ .open = open, .width = 480, .max_height = 500, .background = theme.current().overlay, .managed_focus = false, .on_open_change = cx.on(View, self, changed) }).mount(scope, cx);
        self.overlay = modal.overlay;
        self.overlay.meta.ownership.meta.test_id = "local.close.overlay";
        if (!modal.portaled) if (cx.root) |root| try root.appendChild(cx.allocator, modal.overlay);
        if (hooks.overlay_owner != null) _ = try @import("scoped_modal.zig").bind(cx, scope, modal, .{ .owner = .{ .resolve = .{ .context = self, .get = overlayOwner } } });
        self.dialog = modal.dialog;
        self.body = modal.body;
        modal.dialog.setStyleInline(cx.allocator, styles.dialog());
        modal.dialog.meta.ownership.meta.test_id = "local.close.confirmation";
        modal.body.setStyleInline(cx.allocator, styles.body(false));
        const head = try ui.box(cx, styles.row(22), .{});
        self.title_icon = try ui.iconTint(cx, ui.icons.terminal, theme.current().accent, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 } });
        try head.appendChild(cx.allocator, self.title_icon);
        self.identity = try ui.text(cx, "关闭本地会话？", styles.text(13, true));
        self.identity.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0, .flex = 1 });
        try head.appendChild(cx.allocator, self.identity);
        const close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .a11y_label = "取消关闭本地会话", .on_click = cx.on(View, self, cancel) }).mount(scope, cx);
        close.setStyleInline(cx.allocator, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .padding = .{}, .border = .{ .radius = 7 } });
        close.meta.ownership.meta.test_id = "local.close.dismiss";
        const close_hint = try @import("control_hint.zig").mount(cx, scope, close, "取消关闭（Esc）", .{ .id = "local.close.dismiss.tooltip", .visible = open });
        try head.appendChild(cx.allocator, close_hint.wrapper);
        try modal.body.appendChild(cx.allocator, head);
        const scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical, .rubber_band_y = false }).mount(scope, cx);
        self.scroll = scroll;
        scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .grow = .{ .min = 0 } }, .min_height = 0, .flex = 1 });
        scroll.content.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 12 });
        self.notice = try ui.text(cx, "", .{ .font_size = 12, .color = theme.current().fg_2, .wrap = .word });
        self.notice.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .flex_shrink = 0 });
        try scroll.content.appendChild(cx.allocator, self.notice);
        const risk = try ui.box(cx, styles.risk(), .{});
        @import("layer_materials.zig").card(risk, .action);
        self.risk = risk;
        self.risk_title = try self.label(risk, "", 18, styles.text(12, true));
        self.risk_detail = try self.label(risk, "", 18, styles.text(12, false));
        try scroll.content.appendChild(cx.allocator, risk);
        const jobs_style = styles.text(11.5, false);
        const extra_text = try ui.text(cx, "", .{ .font_size = jobs_style.font_size, .color = jobs_style.color, .wrap = .char });
        self.extra_text = extra_text;
        extra_text.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .flex_shrink = 0, .display = .none });
        try risk.appendChild(cx.allocator, extra_text);
        try modal.body.appendChild(cx.allocator, scroll.container);
        const actions = try ui.box(cx, styles.row(28), .{});
        self.actions = actions;
        self.action_spacer = try ui.spacer(cx);
        try actions.appendChild(cx.allocator, self.action_spacer);
        self.cancel_button = try ui.widgets.Button(.{ .size = .sm, .label = "取消", .variant = .secondary, .on_click = cx.on(View, self, cancel) }).mount(scope, cx);
        self.cancel_button.setStyleInline(cx.allocator, styles.button(60, false));
        self.cancel_button.meta.ownership.meta.test_id = "local.close.cancel";
        try actions.appendChild(cx.allocator, self.cancel_button);
        const confirm = try ui.widgets.Button(.{ .size = .sm, .label = "结束并关闭", .variant = .danger, .on_click = cx.on(View, self, accept) }).mount(scope, cx);
        self.confirm_button = confirm;
        confirm.setStyleInline(cx.allocator, styles.button(92, true));
        confirm.meta.ownership.meta.test_id = "local.close.accept";
        try actions.appendChild(cx.allocator, confirm);
        try modal.body.appendChild(cx.allocator, actions);
        try scope.onCleanup(View, self, cleanup);
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }
    fn label(self: *View, parent: *ui.Node, value: []const u8, height: f32, style: ui.TextStyle) !*ui.Node {
        const node = try ui.text(self.cx, value, style);
        node.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .px = height }, .flex_shrink = 0 });
        try parent.appendChild(self.cx.allocator, node);
        return node;
    }
    pub fn show(self: *View, id: SessionId, snapshot: ?*const Risk) !void {
        if (self.session != null) return error.CloseConfirmationAlreadyOpen;
        self.retheme();
        var buffer: [128]u8 = undefined;
        var pid_buffer: [48]u8 = undefined;
        try self.identity.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&buffer, "关闭本地会话 #{d}？", .{id}));
        var title: []const u8 = "无法核实本地进程状态";
        var detail: []const u8 = "部分程序可能仍在运行。";
        var extra: std.Io.Writer.Allocating = .init(self.cx.allocator);
        defer extra.deinit();
        if (snapshot) |risk| {
            switch (risk.foreground_state) {
                .task => {
                    title = "有程序正在运行";
                    detail = "";
                    if (risk.foreground) |fg| {
                        const name = std.mem.sliceTo(&fg.name, 0);
                        if (name.len > 0) title = try std.fmt.bufPrint(&buffer, "正在运行：{s}", .{name});
                        detail = try std.fmt.bufPrint(&pid_buffer, "进程编号：{d}", .{fg.pid});
                    }
                },
                .idle_shell => {
                    title = "终端正在等待输入";
                    detail = "";
                },
                .not_running => {
                    title = "终端程序已退出";
                    detail = "";
                },
                .unknown => {},
            }
            for (risk.active_exec) |job| {
                const state: []const u8 = switch (job.state) {
                    .pending => "等待执行",
                    .running => "正在执行",
                    .cleanup_unknown => "状态未知",
                };
                try extra.writer.print("{s}：{s}{s}", .{ state, job.command, if (job.command_truncated) "…" else "" });
                if (job.pid) |pid| try extra.writer.print("（进程编号 {d}）", .{pid});
                try extra.writer.writeByte('\n');
            }
            if (risk.unknown and risk.foreground_state != .unknown) try extra.writer.writeAll("无法确认部分程序的运行状态。\n");
        }
        const notice: []const u8 = if (snapshot == null or snapshot.?.unknown or snapshot.?.foreground_state == .unknown)
            "关闭时会尝试终止正在运行的程序，会话历史会保留。"
        else if (snapshot.?.foreground_state == .not_running and snapshot.?.active_exec.len == 0)
            "关闭后仍可查看会话历史。"
        else
            "关闭后，正在运行的程序将被终止，会话历史会保留。";
        try self.notice.setTextContent(self.cx.allocator, notice);
        try self.risk_title.setTextContent(self.cx.allocator, title);
        try self.risk_detail.setTextContent(self.cx.allocator, detail);
        self.risk_detail.setDisplay(if (detail.len == 0) .none else .flex);
        const bytes = std.mem.trimEnd(u8, extra.writer.buffered(), "\n");
        try self.extra_text.setTextContent(self.cx.allocator, bytes);
        self.extra_text.setDisplay(if (bytes.len == 0) .none else .flex);
        ui.widgets.setScrollY(self.scroll.state, self.scroll.content, 0);
        self.dialog.setStyleInline(self.cx.allocator, .{ .height = .{ .px = if (bytes.len != 0) 314 else if (detail.len == 0) 184 else 220 } });
        self.session = id;
        self.focus_pending = true;
        self.open.set(true);
        self.cx.requestRedraw();
    }
    fn retheme(self: *View) void {
        const c = theme.current();
        self.dialog.setStyleInline(self.cx.allocator, styles.dialogPaint());
        self.risk.setBackground(theme.popupAction());
        self.styleActions();
        _ = self.title_icon.setTint(c.accent);
        for ([_]*ui.Node{ self.identity, self.risk_title }) |node| node.setTextColor(c.fg_1);
        for ([_]*ui.Node{ self.risk_detail, self.extra_text, self.notice }) |node| node.setTextColor(c.fg_2);
        self.colors = c;
        self.cx.requestRedraw();
    }
    fn styleActions(self: *View) void {
        var row = styles.row(if (self.stacked) 64 else 28);
        if (self.stacked) row.direction = .column;
        self.actions.setStyleInline(self.cx.allocator, row);
        self.action_spacer.setDisplay(if (self.stacked) .none else .flex);
        var cancel_style = styles.button(if (self.compact) 44 else 60, false);
        var confirm_style = styles.button(if (self.compact) 76 else 92, true);
        if (self.stacked) {
            cancel_style.width = .fill();
            confirm_style.width = .fill();
        }
        self.cancel_button.setStyleInline(self.cx.allocator, cancel_style);
        self.confirm_button.setStyleInline(self.cx.allocator, confirm_style);
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!std.meta.eql(self.colors, theme.current())) self.retheme();
        const rect = self.dialog.globalRect();
        if (self.open.peek() and rect.w > 0 and rect.h > 0) {
            const compact = rect.w < 224 or rect.h < 132;
            const stacked = rect.w < 142;
            if (self.compact != compact or self.stacked != stacked) {
                self.compact = compact;
                self.stacked = stacked;
                self.body.setStyleInline(self.cx.allocator, styles.body(compact));
                self.styleActions();
                return .needs_layout;
            }
        }
        if (self.focus_pending and self.cancel_button.isDisplayedInTree()) {
            self.focus_pending = false;
            self.cx.setFocus(self.cancel_button);
        }
        return .done;
    }
    fn overlayOwner(raw: *anyopaque) ?*ui.Node {
        const self: *View = @ptrCast(@alignCast(raw));
        return (self.hooks.overlay_owner orelse return null)(self.hooks.context, self.session orelse return null);
    }
    pub fn cancel(self: *View) void {
        self.resolve(false);
    }
    pub fn accept(self: *View) void {
        self.resolve(true);
    }
    fn resolve(self: *View, accepted: bool) void {
        const id = self.session orelse return;
        self.session = null;
        self.focus_pending = false;
        self.open.set(false);
        self.hooks.resolve(self.hooks.context, id, accepted);
        self.cx.requestRedraw();
    }
    fn changed(self: *View, value: bool) void {
        if (!value) self.cancel();
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        self.cx.allocator.destroy(self);
    }
};
