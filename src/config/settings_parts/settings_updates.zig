//! Native Rex-style 通用 (General) page: inline App Update lifecycle (all 7 states),
//! 3-way 自动更新 segmented control, and visual Dock App Icon selector.
const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const controls = @import("settings_controls.zig");
const S = @import("settings_updates_styles.zig");
const theme = S.theme;

const Click = struct {
    bound: *binding.Binding,
    action: binding.Action,
    fn run(self: *@This()) void {
        if (self.bound.saving.peek()) return;
        self.bound.hooks.action(self.bound.hooks.context, self.action);
    }
};

const AutoMode = enum { manual, notify, download };
const AutoModeClick = struct {
    bound: *binding.Binding,
    mode: AutoMode,
    buttons: *[3]?*ui.Node,
    fn run(self: *@This()) void {
        if (self.bound.saving.peek()) return;
        const auto_check = self.mode != .manual;
        const auto_download = self.mode == .download;
        self.bound.controller.editKey("updates", "auto_check", .{ .boolean = auto_check }) catch return;
        self.bound.controller.editKey("updates", "auto_download", .{ .boolean = auto_download }) catch return;
        for (self.buttons.*, [_]AutoMode{ .manual, .notify, .download }) |maybe_btn, m| {
            if (maybe_btn) |btn| {
                const selected = m == self.mode;
                const dark = theme.currentName() == .dark;
                btn.setStyleInline(self.bound.cx.allocator, .{
                    .background = if (selected) (if (dark) ui.Color.WHITE.withAlpha(42) else ui.Color.WHITE.withAlpha(250)) else ui.Color.TRANSPARENT,
                    .text_color = if (selected) theme.current().fg_1 else theme.current().fg_2,
                    .border = .{ .width = if (selected) @as(f32, 0.5) else 0, .color = if (dark) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(18), .radius = 12 },
                    .font_weight = if (selected) @as(u16, 600) else 450,
                });
                if (btn.behavior.interaction.a11y) |*a11y| a11y.selected = selected;
            }
        }
        self.bound.valuesChanged();
        self.bound.hooks.changed(self.bound.hooks.context);
    }
};

const AppIconClick = struct {
    bound: *binding.Binding,
    value: []const u8,
    fn run(self: *@This()) void {
        if (self.bound.saving.peek()) return;
        self.bound.controller.editKey("ui", "icon_background", .{ .text = self.value }) catch return;
        self.bound.valuesChanged();
        self.bound.hooks.changed(self.bound.hooks.context);
    }
};

fn read(bound: *binding.Binding, key: []const u8, fallback: []const u8) []const u8 {
    if (bound.hooks.read) |get| if (get(bound.hooks.context, .{ .section = "updates", .key = key })) |value| {
        if (value == .text) return value.text;
    };
    return fallback;
}

fn readSnapshot(bound: *binding.Binding) binding.UpdateSnapshot {
    if (bound.hooks.update_snapshot) |get| return get(bound.hooks.context);
    const state_str = read(bound, "state", "idle");
    const state: c_int = if (std.mem.eql(u8, state_str, "checking")) 1
    else if (std.mem.eql(u8, state_str, "available")) 2
    else if (std.mem.eql(u8, state_str, "downloading")) 3
    else if (std.mem.eql(u8, state_str, "verifying")) 4
    else if (std.mem.eql(u8, state_str, "ready")) 5
    else if (std.mem.eql(u8, state_str, "preparing")) 6
    else if (std.mem.eql(u8, state_str, "prepared")) 7
    else if (std.mem.eql(u8, state_str, "installing")) 8
    else if (std.mem.eql(u8, state_str, "cancelled")) 9
    else if (std.mem.eql(u8, state_str, "failed")) 10
    else if (std.mem.eql(u8, state_str, "aborted")) 11
    else if (std.mem.eql(u8, state_str, "no_release")) 12
    else 0;
    const draining: usize = if (std.mem.eql(u8, state_str, "draining")) 1 else 0;
    return .{
        .state = state,
        .draining = draining,
        .version = read(bound, "available_version", ""),
        .message = read(bound, "status", ""),
        .last_check = read(bound, "last_check", "尚未检查"),
        .current_version = read(bound, "current_version", "—"),
        .version_metadata = read(bound, "version_metadata", "构建信息未知"),
    };
}

fn ink(cx: *ui.Cx, parent: *ui.Node, value: []const u8, size: f32, height: f32, weight: u16, comptime role: []const u8) !*ui.Node {
    const node = try ui.text(cx, value, .{ .font_size = size, .line_height = height / size, .font_weight = weight, .color = @field(theme.current(), role), .wrap = .word });
    node.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .flex_shrink = 0 });
    theme.bindInk(node, role);
    try parent.appendChild(cx.allocator, node);
    return node;
}

fn sectionHeading(cx: *ui.Cx, text_value: []const u8) !*ui.Node {
    const label = try ui.text(cx, text_value, .{ .font_size = 12.5, .font_weight = 600, .color = theme.current().fg_1 });
    label.setStyleInline(cx.allocator, .{ .padding = .{ .left = 4, .bottom = 4 }, .flex_shrink = 0 });
    theme.bindInk(label, "fg_1");
    return label;
}

/// Live observer updating inline text/progress/state visibility without
/// rebuilding the page or stealing focus from controls.
const Live = struct {
    cx: *ui.Cx,
    bound: *binding.Binding,
    version_title: ?*ui.Node = null,
    meta_text: ?*ui.Node = null,
    badge: ?*ui.Node = null,
    badge_container: ?*ui.Node = null,
    action_label: *ui.Signal([]const u8),
    action_disabled: *ui.Signal(bool),
    secondary_label: *ui.Signal([]const u8),
    secondary_btn: ?*ui.Node = null,
    primary_click: *Click,
    secondary_click: *Click,
    detail_panel: ?*ui.Node = null,
    detail_title: ?*ui.Node = null,
    detail_body: ?*ui.Node = null,
    progress_wrap: ?*ui.Node = null,
    progress_sig: *ui.Signal(f32),
    progress_label: ?*ui.Node = null,
    last_state: c_int = -99,
    last_can_install: bool = true,
    last_draining: usize = 0,

    fn cleanup(self: *@This()) void {
        self.cx.removeAfterLayoutHook(self);
        self.bound.scope.allocator.destroy(self);
    }
    fn setText(self: *@This(), node: ?*ui.Node, value: []const u8) bool {
        const target = node orelse return false;
        if (target.getText()) |old| if (std.mem.eql(u8, old.content, value)) return false;
        target.setTextContent(self.cx.allocator, value) catch return false;
        return true;
    }
    fn refresh(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var changed = false;
        const snap = readSnapshot(self.bound);

        var title_buf: [160]u8 = undefined;
        const title_str = std.fmt.bufPrint(&title_buf, "ZeroWork {s}", .{if (snap.current_version.len != 0) snap.current_version else "—"}) catch "ZeroWork";
        changed = self.setText(self.version_title, title_str) or changed;

        var meta_buf: [512]u8 = undefined;
        const meta_str = if (snap.version_metadata.len != 0 and snap.last_check.len != 0)
            std.fmt.bufPrint(&meta_buf, "{s} · 正式版 · {s}", .{ snap.version_metadata, snap.last_check }) catch snap.last_check
        else if (snap.version_metadata.len != 0)
            std.fmt.bufPrint(&meta_buf, "{s} · 正式版", .{snap.version_metadata}) catch snap.version_metadata
        else if (snap.last_check.len != 0)
            std.fmt.bufPrint(&meta_buf, "正式版 · {s}", .{snap.last_check}) catch snap.last_check
        else
            "正式版";
        changed = self.setText(self.meta_text, meta_str) or changed;

        const is_manual = !snap.can_install and (snap.state == 2 or snap.state == 5 or snap.state == 9 or snap.state == 11);
        const badge_text: []const u8 = if (snap.draining != 0) "收尾中"
        else if (is_manual) "需手动安装"
        else switch (snap.state) {
            1 => "检查中",
            2 => "新版本",
            3 => "下载中",
            4 => "校验中",
            5 => "校验通过",
            6, 7 => "准备安装",
            8 => "安装中",
            9 => "已取消",
            10 => switch (snap.failure_stage) {
                1 => "检查失败",
                4 => "校验失败",
                6 => "准备失败",
                else => "下载失败",
            },
            11 => "已中止",
            12 => "暂无正式版",
            else => if (snap.version.len == 0) "待检查" else "已是最新",
        };
        const state_key: []const u8 = if (snap.draining != 0) "draining"
        else if (is_manual) "manual"
        else switch (snap.state) {
            1 => "checking",
            2 => "available",
            3, 4 => "downloading",
            5 => "ready",
            6, 7, 8 => "active",
            10 => "failed",
            else => "idle",
        };
        changed = self.setText(self.badge, badge_text) or changed;
        if (self.badge) |badge| {
            const color = S.badgeInk(state_key, badge_text);
            if (badge.getText()) |tv| if (!ui.Color.eql(tv.color, color)) badge.setTextColor(color);
            if (self.badge_container) |container| if (!ui.Color.eql(container.getBackground(), color.withAlpha(28))) container.setBackground(color.withAlpha(28));
        }

        // Primary & secondary button routing (inline for routine states; safety modal only for install!)
        var primary_label: []const u8 = "检查更新";
        var primary_act: binding.Action = .check_updates_inline;
        var primary_disabled = self.bound.saving.peek();
        var show_secondary = false;
        var secondary_label: []const u8 = "官方发布页";
        var secondary_act: binding.Action = .open_update_release;

        if (snap.draining != 0) {
            primary_label = "查看进度";
            primary_act = .install_update;
        } else if (is_manual) {
            primary_label = "前往官方发布页";
            primary_act = .open_update_release;
        } else switch (snap.state) {
            1 => {
                primary_label = "检查中…";
                primary_disabled = true;
            },
            2 => {
                primary_label = "下载更新";
                primary_act = .download_update;
                show_secondary = true;
                secondary_label = "官方发布页";
                secondary_act = .open_update_release;
            },
            3 => {
                primary_label = "取消";
                primary_act = .cancel_update_download;
            },
            4 => {
                primary_label = "校验中…";
                primary_disabled = true;
            },
            5, 9, 11 => {
                primary_label = "重启并更新";
                primary_act = .install_update;
                show_secondary = true;
                secondary_label = "更新说明";
                secondary_act = .open_update_release;
            },
            6 => {
                primary_label = "正在准备…";
                primary_disabled = true;
            },
            7 => {
                primary_label = "等待安装…";
                primary_disabled = true;
            },
            8 => {
                primary_label = "正在安装…";
                primary_disabled = true;
            },
            10 => {
                primary_label = "重新检查";
                primary_act = .check_updates_inline;
                show_secondary = true;
                secondary_label = "官方发布页";
                secondary_act = .open_update_release;
            },
            else => {
                primary_label = "检查更新";
                primary_act = .check_updates_inline;
            },
        }
        self.primary_click.action = primary_act;
        self.secondary_click.action = secondary_act;
        if (!std.mem.eql(u8, self.action_label.peek(), primary_label)) {
            self.action_label.set(primary_label);
            changed = true;
        }
        if (self.action_disabled.peek() != primary_disabled) self.action_disabled.set(primary_disabled);
        if (!std.mem.eql(u8, self.secondary_label.peek(), secondary_label)) {
            self.secondary_label.set(secondary_label);
            changed = true;
        }
        if (self.secondary_btn) |sb| sb.setDisplay(if (show_secondary) .flex else .none);

        // Inline state detail panel (all non-idle states render right inside 通用)
        const show_detail = snap.draining != 0 or is_manual or (snap.state >= 1 and snap.state <= 12);
        if (self.detail_panel) |panel| {
            panel.setDisplay(if (show_detail) .flex else .none);
            const is_err = snap.state == 10;
            const is_ok = snap.state == 5;
            if (self.last_state != snap.state or self.last_can_install != snap.can_install or self.last_draining != snap.draining) {
                panel.setStyleInline(self.cx.allocator, S.inlinePanel(is_err, is_ok));
                self.last_state = snap.state;
                self.last_can_install = snap.can_install;
                self.last_draining = snap.draining;
                changed = true;
            }
            var dt_buf: [256]u8 = undefined;
            var db_buf: [1024]u8 = undefined;
            if (snap.draining != 0) {
                changed = self.setText(self.detail_title, std.fmt.bufPrint(&dt_buf, "更新已取消 · 仍有 {d} 项工作正在收尾", .{snap.draining}) catch "更新已取消") or changed;
                changed = self.setText(self.detail_body, "已发出的关闭请求继续完成，其余会话与任务正常运行。") or changed;
            } else if (is_manual) {
                changed = self.setText(self.detail_title, "当前位置需手动安装更新") or changed;
                changed = self.setText(self.detail_body, if (snap.manual_reason.len != 0) snap.manual_reason else "请将 ZeroWork 移至“应用程序”目录，或使用 DMG 覆盖安装。") or changed;
            } else switch (snap.state) {
                1 => {
                    changed = self.setText(self.detail_title, "正在检查更新…") or changed;
                    changed = self.setText(self.detail_body, "正在连接官方 GitHub Release 获取最新版本信息。") or changed;
                },
                2 => {
                    const ver_title = if (snap.version.len != 0) std.fmt.bufPrint(&dt_buf, "发现新版本 ZeroWork {s}", .{snap.version}) catch "发现新版本" else "发现新版本";
                    changed = self.setText(self.detail_title, ver_title) or changed;
                    changed = self.setText(self.detail_body, if (snap.notes.len != 0) snap.notes else "下载后自动校验发布签名与 SHA-256 完整性。") or changed;
                },
                3 => {
                    const pct: f32 = if (snap.expected > 0) @min(100, @as(f32, @floatFromInt(snap.received)) / @as(f32, @floatFromInt(snap.expected)) * 100) else 0;
                    if (self.progress_sig.peek() != pct) self.progress_sig.set(pct);
                    const dl_title = if (snap.version.len != 0) std.fmt.bufPrint(&dt_buf, "正在下载 ZeroWork {s}", .{snap.version}) catch "正在下载更新" else "正在下载更新";
                    changed = self.setText(self.detail_title, dl_title) or changed;
                    changed = self.setText(self.detail_body, "下载完成后自动校验签名与完整性；取消下载会清除临时更新包。") or changed;
                    const prog_str = if (snap.expected > 0)
                        std.fmt.bufPrint(&db_buf, "已下载 {d:.1} MB / {d:.1} MB · {d:.0}%", .{ @as(f64, @floatFromInt(snap.received)) / 1_000_000, @as(f64, @floatFromInt(snap.expected)) / 1_000_000, pct }) catch "下载中…"
                    else if (snap.received > 0)
                        std.fmt.bufPrint(&db_buf, "已下载 {d:.1} MB", .{@as(f64, @floatFromInt(snap.received)) / 1_000_000}) catch "下载中…"
                    else
                        "正在连接下载…";
                    changed = self.setText(self.progress_label, prog_str) or changed;
                },
                4 => {
                    if (self.progress_sig.peek() != 100) self.progress_sig.set(100);
                    changed = self.setText(self.detail_title, "正在校验更新包") or changed;
                    changed = self.setText(self.detail_body, "正在执行 SHA-256 完整性、发布签名与应用身份校验…") or changed;
                    changed = self.setText(self.progress_label, "校验签名与完整性") or changed;
                },
                5 => {
                    const ready_title = if (snap.version.len != 0) std.fmt.bufPrint(&dt_buf, "ZeroWork {s} 已就绪", .{snap.version}) catch "更新已就绪" else "更新已就绪";
                    changed = self.setText(self.detail_title, ready_title) or changed;
                    changed = self.setText(self.detail_body, "已完成 SHA-256 完整性、发布签名与应用身份三重校验。安装前将自动保存工作区快照，随后重启应用。") or changed;
                },
                6 => {
                    changed = self.setText(self.detail_title, "正在准备安装…") or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "正在启动独立安装辅助程序并校验事务。") or changed;
                },
                7 => {
                    changed = self.setText(self.detail_title, "等待提交安装") or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "安装程序已准备完成，等待确认提交。") or changed;
                },
                8 => {
                    changed = self.setText(self.detail_title, "正在安装更新…") or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "正在安全退出当前应用并完成替换。") or changed;
                },
                9 => {
                    changed = self.setText(self.detail_title, "安装已取消") or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "本次安装已取消，可稍后重新发起更新。") or changed;
                },
                10 => {
                    const fail_title: []const u8 = switch (snap.failure_stage) {
                        1 => "检查更新失败",
                        4 => "更新包校验失败",
                        6 => "安装准备失败",
                        else => "更新下载失败",
                    };
                    changed = self.setText(self.detail_title, fail_title) or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "请检查系统代理或网络连接后重试，也可从官方发布页手动下载 DMG。") or changed;
                },
                11 => {
                    changed = self.setText(self.detail_title, "安装已中止") or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "应用退出超时，尚未替换应用；旧的退出授权已撤销。") or changed;
                },
                12 => {
                    changed = self.setText(self.detail_title, "暂无正式版更新") or changed;
                    changed = self.setText(self.detail_body, if (snap.message.len != 0) snap.message else "当前官方仓库尚未发布可自动更新的正式版。") or changed;
                },
                else => {},
            }
            if (self.progress_wrap) |pw| pw.setDisplay(if (snap.draining == 0 and !is_manual and (snap.state == 3 or snap.state == 4)) .flex else .none);
        }
        return if (changed) .needs_layout else .done;
    }
};

pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.updates");
    const query = bound.controller.search_query;

    // ── Card 1: ZeroWork 版本与更新（含全部 7 种页内状态 + 3 档自动更新）──
    if (binding.matches(query, "通用 ZeroWork 关于 更新 版本 自动更新 手动 仅提醒 自动下载 检查 自动 下载 偏好 通道 正式版 来源 GitHub release update version auto_check auto_download channel")) {
        const live = try bound.scope.allocator.create(Live);
        var live_registered = false;
        errdefer if (!live_registered) bound.scope.allocator.destroy(live);
        const primary_click = try bound.scope.createState(Click, .{ .bound = bound, .action = .check_updates_inline });
        const secondary_click = try bound.scope.createState(Click, .{ .bound = bound, .action = .open_update_release });
        live.* = .{
            .cx = cx,
            .bound = bound,
            .action_label = try bound.scope.createText("检查更新", .{}),
            .action_disabled = try bound.scope.createSignal(bool, bound.saving.peek()),
            .secondary_label = try bound.scope.createText("官方发布页", .{}),
            .primary_click = primary_click,
            .secondary_click = secondary_click,
            .progress_sig = try bound.scope.createSignal(f32, 0),
        };
        try bound.scope.onCleanup(Live, live, Live.cleanup);
        live_registered = true;
        try cx.addAfterLayoutHook(live, Live.refresh);

        const card = try ui.boxStyled(cx, S.card, .{});
        card.meta.ownership.meta.test_id = "settings.updates.version";
        try page.root.appendChild(cx.allocator, card);
        @import("../../ui/layer_materials.zig").card(card, .settings_card);

        // Top identity + status badge + actions
        const identity = try ui.boxStyled(cx, S.identity, .{});
        try card.appendChild(cx.allocator, identity);

        const mark = try ui.boxStyled(cx, S.appMark, .{});
        if (bound.hooks.app_icon_textures[0]) |tex| {
            const img = try ui.image(cx, tex, .{ .width = .{ .px = 42 }, .height = .{ .px = 42 }, .flex_shrink = 0 });
            try mark.appendChild(cx.allocator, img);
            mark.setBackground(ui.Color.TRANSPARENT);
        } else {
            try mark.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.terminal, theme.actionForeground(theme.current().action_accent), .{ .width = .{ .px = 20 }, .height = .{ .px = 20 } }));
        }
        try identity.appendChild(cx.allocator, mark);

        const title_col = try ui.boxStyled(cx, S.column, .{});
        title_col.setStyleInline(cx.allocator, .{ .gap = 3, .flex = 1, .min_width = 0 });
        try identity.appendChild(cx.allocator, title_col);

        const name_row = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 }, .{});
        try title_col.appendChild(cx.allocator, name_row);
        const ver_title = try ui.text(cx, "ZeroWork", .{ .font_size = 15, .line_height = 21.0 / 15.0, .font_weight = 700, .color = theme.current().fg_1, .wrap = .none });
        ver_title.meta.ownership.meta.test_id = "settings.updates.version_text";
        theme.bindInk(ver_title, "fg_1");
        live.version_title = ver_title;
        try name_row.appendChild(cx.allocator, ver_title);

        const badge = try ui.boxStyled(cx, S.badge, .{});
        live.badge_container = badge;
        badge.meta.ownership.meta.test_id = "settings.updates.badge";
        try name_row.appendChild(cx.allocator, badge);
        live.badge = try ui.text(cx, "已是最新", .{ .font_size = 10.5, .line_height = 14.0 / 10.5, .font_weight = 600, .color = theme.current().ok_ink, .wrap = .none });
        live.badge.?.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .height = .{ .px = 14 }, .flex_shrink = 0 });
        try badge.appendChild(cx.allocator, live.badge.?);

        live.meta_text = try ink(cx, title_col, "", 11, 16, 400, "fg_2");
        live.meta_text.?.meta.ownership.meta.test_id = "settings.updates.last_check";

        const btn_row = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 }, .{});
        try identity.appendChild(cx.allocator, btn_row);

        const secondary_style = try theme.paintSignal(controls.S.ButtonStyle, cx, bound.scope, S.secondaryButton, .{});
        const secondary_btn = try ui.widgets.Button(.{ .label = live.secondary_label, .variant = .secondary, .disabled = bound.saving, .on_click = cx.on(Click, secondary_click, Click.run), .base_style = secondary_style }).mount(bound.scope, cx);
        secondary_btn.meta.ownership.meta.test_id = "settings.updates.secondary";
        secondary_btn.setDisplay(.none);
        live.secondary_btn = secondary_btn;
        try btn_row.appendChild(cx.allocator, secondary_btn);

        const primary_style = try theme.paintSignal(controls.S.ButtonStyle, cx, bound.scope, S.primaryButton, .{});
        const primary_btn = try ui.widgets.Button(.{ .label = live.action_label, .variant = .primary, .disabled = live.action_disabled, .on_click = cx.on(Click, primary_click, Click.run), .base_style = primary_style }).mount(bound.scope, cx);
        primary_btn.meta.ownership.meta.test_id = "settings.updates.open";
        try theme.stylePrimary(cx, bound.scope, primary_btn, live.action_disabled);
        try btn_row.appendChild(cx.allocator, primary_btn);

        // Inline state detail panel (available / downloading / verifying / ready / failed / manual / draining)
        const detail_panel = try ui.box(cx, S.inlinePanel(false, false), .{});
        detail_panel.meta.ownership.meta.test_id = "settings.updates.inline_state";
        detail_panel.setDisplay(.none);
        live.detail_panel = detail_panel;
        live.detail_title = try ink(cx, detail_panel, "", 12.5, 18, 600, "fg_1");
        live.detail_body = try ink(cx, detail_panel, "", 11.5, 17, 400, "fg_2");
        const progress_wrap = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 4, .flex_shrink = 0 }, .{});
        progress_wrap.setDisplay(.none);
        const progress = try ui.widgets.Progress(.{ .value = live.progress_sig, .height = 5, .show_text = false }).mount(bound.scope, cx);
        try progress_wrap.appendChild(cx.allocator, progress);
        live.progress_label = try ink(cx, progress_wrap, "", 11, 15, 450, "fg_2");
        live.progress_wrap = progress_wrap;
        try detail_panel.appendChild(cx.allocator, progress_wrap);
        try card.appendChild(cx.allocator, detail_panel);

        // Hairline divider before auto-update control
        try card.appendChild(cx.allocator, try ui.boxStyled(cx, controls.S.rowDivider, .{}));

        // 3-way 自动更新 segmented control (手动 / 仅提醒 / 自动下载)
        const pref_group = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 6, .flex_shrink = 0 }, .{});
        pref_group.meta.ownership.meta.test_id = "settings.updates.preferences";
        const pref_row = try ui.boxStyled(cx, S.preferenceRow, .{});
        const pref_label = try ink(cx, pref_row, "自动更新", 12.5, 18, 500, "fg_1");
        pref_label.setStyleInline(cx.allocator, .{ .flex = 1 });

        const seg_track = try ui.box(cx, S.segmentTrack(), .{});
        seg_track.meta.ownership.meta.test_id = "settings.updates.auto_mode";
        const btns = try bound.scope.createState([3]?*ui.Node, .{ null, null, null });
        const current_mode: AutoMode = if (!bound.controller.model.value.updates.auto_check) .manual
        else if (bound.controller.model.value.updates.auto_download) .download
        else .notify;
        inline for ([_]AutoMode{ .manual, .notify, .download }, [_][]const u8{ "手动", "仅提醒", "自动下载" }, [_][]const u8{ "settings.updates.mode.manual", "settings.updates.mode.notify", "settings.updates.mode.download" }, 0..) |mode, label, tid, i| {
            const click = try bound.scope.createState(AutoModeClick, .{ .bound = bound, .mode = mode, .buttons = btns });
            const selected = mode == current_mode;
            const btn = try ui.widgets.Button(.{
                .label = label,
                .variant = .ghost,
                .disabled = bound.saving,
                .base_style = S.segmentItem(selected),
                .on_click = cx.on(AutoModeClick, click, AutoModeClick.run),
            }).mount(bound.scope, cx);
            btn.meta.ownership.meta.test_id = tid;
            if (btn.behavior.interaction.a11y) |*a11y| a11y.selected = selected;
            btns.*[i] = btn;
            try seg_track.appendChild(cx.allocator, btn);
        }
        try pref_row.appendChild(cx.allocator, seg_track);
        try pref_group.appendChild(cx.allocator, pref_row);

        // Hidden-label compatibility markers for auto_check / auto_download search tests
        const ac_marker = try ui.box(cx, .{ .display = .none }, .{});
        ac_marker.meta.ownership.meta.test_id = "settings.field.auto_check";
        try pref_group.appendChild(cx.allocator, ac_marker);
        const ad_marker = try ui.box(cx, .{ .display = .none }, .{});
        ad_marker.meta.ownership.meta.test_id = "settings.field.auto_download";
        try pref_group.appendChild(cx.allocator, ad_marker);

        try card.appendChild(cx.allocator, pref_group);

        // Footer release source link sits cleanly outside below Card 1 (matches settings.svg)
        const release_row = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 4, .padding = .{ .left = 8, .top = 6 }, .flex_shrink = 0 }, .{});
        const src_prefix = try ui.text(cx, "发布来源：", .{ .font_size = 11, .color = theme.current().fg_2 });
        theme.bindInk(src_prefix, "fg_2");
        try release_row.appendChild(cx.allocator, src_prefix);
        const release_click = try bound.scope.createState(Click, .{ .bound = bound, .action = .open_update_release });
        const link_style = try theme.paintSignal(controls.S.ButtonStyle, cx, bound.scope, S.sourceButton, .{});
        const source = try ui.widgets.Button(.{ .label = "GitHub / iskylite / ZeroWork", .variant = .link, .disabled = bound.saving, .on_click = cx.on(Click, release_click, Click.run), .base_style = link_style }).mount(bound.scope, cx);
        source.meta.ownership.meta.test_id = "settings.updates.source";
        try source.appendChild(cx.allocator, try theme.icon(cx, ui.icons.external_link, "accent_ink", .{ .width = .{ .px = 11 }, .height = .{ .px = 11 }, .flex_shrink = 0 }));
        try release_row.appendChild(cx.allocator, source);
        try page.root.appendChild(cx.allocator, release_row);
    }

    // ── Card 2: 应用图标（Rex 三枚视觉预览卡）──────────────────────────────
    if (binding.matches(query, "应用图标 图标背景 透明背景 黑底 白底 Dock icon_background")) {
        const group = try ui.boxStyled(cx, S.column, .{});
        group.style.gap = 6;
        group.meta.ownership.meta.test_id = "settings.appearance.app_icon";
        try group.appendChild(cx.allocator, try sectionHeading(cx, "应用图标"));

        const card = try ui.boxStyled(cx, S.card, .{});
        @import("../../ui/layer_materials.zig").card(card, .settings_card);
        try group.appendChild(cx.allocator, card);

        const row_label = try ui.text(cx, "图标背景", .{ .font_size = 12, .font_weight = 500, .color = theme.current().fg_2 });
        theme.bindInk(row_label, "fg_2");
        try card.appendChild(cx.allocator, row_label);

        const grid = try ui.box(cx, .{ .width = .fill(), .direction = .row, .gap = 12, .flex_shrink = 0 }, .{});
        grid.meta.ownership.meta.test_id = "settings.field.icon_background";
        const current_icon = @tagName(bound.controller.model.value.ui.icon_background);
        const icon_specs = [_]struct { value: []const u8, label: []const u8, tid: []const u8, tex_idx: usize, plate_bg: ?ui.Color }{
            .{ .value = "transparent", .label = "透明背景 — 默认", .tid = "settings.option.icon_background.transparent", .tex_idx = 0, .plate_bg = null },
            .{ .value = "dark", .label = "黑底", .tid = "settings.option.icon_background.dark", .tex_idx = 2, .plate_bg = ui.Color.hex(0x14171A) },
            .{ .value = "light", .label = "白底", .tid = "settings.option.icon_background.light", .tex_idx = 1, .plate_bg = ui.Color.hex(0xFFFFFF) },
        };
        for (icon_specs) |spec| {
            const selected = std.mem.eql(u8, current_icon, spec.value);
            const click = try bound.scope.createState(AppIconClick, .{ .bound = bound, .value = spec.value });
            const item = try ui.widgets.Button(.{
                .a11y_label = spec.label,
                .variant = .ghost,
                .disabled = bound.saving,
                .on_click = cx.on(AppIconClick, click, AppIconClick.run),
                .base_style = controls.S.ButtonStyle{ .width = .fill(), .flex = 1, .height = .{ .px = 116 }, .padding = ui.Padding.ZERO, .background = ui.Color.TRANSPARENT, .border_width = 0, .corner_radius = 14 },
            }).mount(bound.scope, cx);
            item.setStyleInline(cx.allocator, .{ .position = .relative, .flex = 1, .min_width = 0 });
            item.meta.ownership.meta.test_id = spec.tid;
            if (item.behavior.interaction.a11y) |*a11y| {
                a11y.role = .radio;
                a11y.checked = selected;
            }
            const col = try ui.box(cx, .{
                .position = .absolute,
                .inset = .{ .left = .{ .px = 0 }, .right = .{ .px = 0 }, .top = .{ .px = 0 } },
                .width = .fill(),
                .direction = .column,
                .align_items = .center,
                .gap = 6,
            }, .{});
            const frame = try ui.box(cx, S.iconWellFrame(selected), .{});
            const well = try ui.box(cx, S.iconWell(selected), .{});
            if (bound.hooks.app_icon_textures[spec.tex_idx]) |tex| {
                const img = try ui.image(cx, tex, .{ .width = .{ .px = 60 }, .height = .{ .px = 60 }, .flex_shrink = 0 });
                try well.appendChild(cx.allocator, img);
            } else {
                const plate = try ui.box(cx, .{
                    .width = .{ .px = 52 },
                    .height = .{ .px = 52 },
                    .border = .{ .radius = 12 },
                    .background = spec.plate_bg orelse ui.Color.WHITE.withAlpha(38),
                    .align_items = .center,
                    .justify = .center,
                    .flex_shrink = 0,
                }, .{});
                try plate.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.terminal, if (spec.plate_bg != null and spec.plate_bg.?.r > 200) ui.Color.hex(0x18181B) else ui.Color.WHITE, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } }));
                try well.appendChild(cx.allocator, plate);
            }
            try frame.appendChild(cx.allocator, well);
            try col.appendChild(cx.allocator, frame);
            const caption = try ui.text(cx, spec.label, .{ .font_size = 11.5, .font_weight = if (selected) @as(u16, 600) else 450, .color = if (selected) theme.current().fg_1 else theme.current().fg_2, .wrap = .none });
            if (selected) theme.bindInk(caption, "fg_1") else theme.bindInk(caption, "fg_2");
            try col.appendChild(cx.allocator, caption);
            try item.appendChild(cx.allocator, col);
            try grid.appendChild(cx.allocator, item);
        }
        try card.appendChild(cx.allocator, grid);

        const hint_wrap = try ui.box(cx, .{ .width = .fill(), .padding = .{ .left = 8, .top = 2 }, .flex_shrink = 0 }, .{});
        const hint = try ink(cx, hint_wrap, "保存后更新 Dock 图标，启动和退出后均使用此选择。", 11, 16, 400, "fg_2");
        hint.meta.ownership.meta.test_id = "settings.appearance.help.icon_background";
        try group.appendChild(cx.allocator, hint_wrap);
        try page.root.appendChild(cx.allocator, group);
    }

    // ── Card 3: 系统集成（Markdown 默认应用 / 访达服务 / zw 命令行工具）────
    if (binding.matches(query, "系统集成 Finder 访达 右键菜单 打开方式 Markdown 默认应用 命令行工具 zw 速记浮窗 system_integration markdown_default cli_tool")) {
        const snap: binding.SystemIntegrationSnapshot = if (bound.hooks.system_integration_snapshot) |get|
            get(bound.hooks.context)
        else
            .{};

        const group = try ui.boxStyled(cx, S.column, .{});
        group.style.gap = 6;
        group.meta.ownership.meta.test_id = "settings.general.system_integration";
        try group.appendChild(cx.allocator, try sectionHeading(cx, "系统集成"));

        const card = try ui.boxStyled(cx, S.card, .{});
        @import("../../ui/layer_materials.zig").card(card, .settings_card);
        try group.appendChild(cx.allocator, card);

        const secondary_style = try theme.paintSignal(controls.S.ButtonStyle, cx, bound.scope, S.secondaryButton, .{});

        // Row 1: Markdown 默认打开应用
        {
            const row = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 12, .flex_shrink = 0 }, .{});
            const col = try ui.boxStyled(cx, S.column, .{});
            col.setStyleInline(cx.allocator, .{ .gap = 2, .flex = 1, .min_width = 0 });
            _ = try ink(cx, col, "Markdown 默认打开应用", 12.5, 18, 500, "fg_1");
            const md_desc_owned: ?[]u8 = if (!snap.markdown_is_default and snap.markdown_handler_name.len != 0)
                try std.fmt.allocPrint(bound.scope.allocator, "当前默认：{s}（点击右侧可切换为 ZeroWork）", .{snap.markdown_handler_name})
            else
                null;
            defer if (md_desc_owned) |buf| bound.scope.allocator.free(buf);
            const md_desc = if (snap.markdown_is_default)
                "当前默认：ZeroWork（支持 .md / .markdown / .mdown / .mkd / .mkdn）"
            else
                md_desc_owned orelse "尚未设为默认打开应用（支持 .md / .markdown）";
            _ = try ink(cx, col, md_desc, 11, 16, 400, "fg_2");
            try row.appendChild(cx.allocator, col);

            const click = try bound.scope.createState(Click, .{ .bound = bound, .action = .set_default_markdown });
            const md_disabled = try bound.scope.createSignal(bool, bound.saving.peek() or snap.markdown_is_default);
            const btn = try ui.widgets.Button(.{
                .label = if (snap.markdown_is_default) "已设为默认" else "设为默认",
                .variant = .secondary,
                .disabled = md_disabled,
                .on_click = cx.on(Click, click, Click.run),
                .base_style = secondary_style,
            }).mount(bound.scope, cx);
            btn.meta.ownership.meta.test_id = "settings.system.markdown_default";
            try row.appendChild(cx.allocator, btn);
            try card.appendChild(cx.allocator, row);
        }

        try card.appendChild(cx.allocator, try ui.boxStyled(cx, controls.S.rowDivider, .{}));

        // Row 2: 访达右键服务与全局速记
        {
            const row = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 12, .flex_shrink = 0 }, .{});
            const col = try ui.boxStyled(cx, S.column, .{});
            col.setStyleInline(cx.allocator, .{ .gap = 2, .flex = 1, .min_width = 0 });
            _ = try ink(cx, col, "访达右键服务与快捷唤起", 12.5, 18, 500, "fg_1");
            const svc_desc = if (snap.bundled_app)
                "右键文件夹 → 服务 →「在 ZeroWork 中打开终端」或「记入 ZeroWork 临时笔记」；全局速记快捷键 ⌥⇧N。"
            else
                "右键文件夹 → 服务 →「在 ZeroWork 中打开终端」或「记入 ZeroWork 临时笔记」；全局速记快捷键 ⌥⇧N（需从 ZeroWork.app 启动以注册系统服务）。";
            _ = try ink(cx, col, svc_desc, 11, 16, 400, "fg_2");
            try row.appendChild(cx.allocator, col);

            const btns = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 }, .{});
            const refresh_click = try bound.scope.createState(Click, .{ .bound = bound, .action = .refresh_system_services });
            const refresh_btn = try ui.widgets.Button(.{
                .label = "刷新注册",
                .variant = .secondary,
                .disabled = bound.saving,
                .on_click = cx.on(Click, refresh_click, Click.run),
                .base_style = secondary_style,
            }).mount(bound.scope, cx);
            refresh_btn.meta.ownership.meta.test_id = "settings.system.refresh_services";
            try btns.appendChild(cx.allocator, refresh_btn);

            const open_click = try bound.scope.createState(Click, .{ .bound = bound, .action = .open_services_settings });
            const open_btn = try ui.widgets.Button(.{
                .label = "系统服务设置…",
                .variant = .secondary,
                .disabled = bound.saving,
                .on_click = cx.on(Click, open_click, Click.run),
                .base_style = secondary_style,
            }).mount(bound.scope, cx);
            open_btn.meta.ownership.meta.test_id = "settings.system.open_services";
            try btns.appendChild(cx.allocator, open_btn);

            try row.appendChild(cx.allocator, btns);
            try card.appendChild(cx.allocator, row);
        }

        try card.appendChild(cx.allocator, try ui.boxStyled(cx, controls.S.rowDivider, .{}));

        // Row 3: 命令行工具 (zw)
        {
            const row = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 12, .flex_shrink = 0 }, .{});
            const col = try ui.boxStyled(cx, S.column, .{});
            col.setStyleInline(cx.allocator, .{ .gap = 2, .flex = 1, .min_width = 0 });
            _ = try ink(cx, col, "命令行工具 (zw)", 12.5, 18, 500, "fg_1");
            const cli_desc_owned: ?[]u8 = if (snap.cli_installed)
                try std.fmt.allocPrint(bound.scope.allocator, "已安装：{s}（支持 zw .、zw <文件.md>、zw --scratchpad）", .{snap.cli_path})
            else
                null;
            defer if (cli_desc_owned) |buf| bound.scope.allocator.free(buf);
            const cli_desc = cli_desc_owned orelse "未安装（首次启动会自动安装到 ~/.local/bin/zw，也可在此手动安装）";
            _ = try ink(cx, col, cli_desc, 11, 16, 400, "fg_2");
            try row.appendChild(cx.allocator, col);

            const cli_click = try bound.scope.createState(Click, .{
                .bound = bound,
                .action = if (snap.cli_installed) .uninstall_cli_tool else .install_cli_tool,
            });
            const cli_btn = try ui.widgets.Button(.{
                .label = if (snap.cli_installed) "卸载" else "安装 zw",
                .variant = .secondary,
                .disabled = bound.saving,
                .on_click = cx.on(Click, cli_click, Click.run),
                .base_style = secondary_style,
            }).mount(bound.scope, cx);
            cli_btn.meta.ownership.meta.test_id = "settings.system.cli_toggle";
            try row.appendChild(cx.allocator, cli_btn);
            try card.appendChild(cx.allocator, row);
        }

        if (snap.feedback) |msg| if (msg.len != 0) {
            const fb = try ink(cx, card, msg, 11, 16, 450, "accent_ink");
            fb.meta.ownership.meta.test_id = "settings.system.feedback";
        };

        try page.root.appendChild(cx.allocator, group);
    }

    return page.finish();
}
