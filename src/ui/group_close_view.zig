//! Stateless native widget rendering of the frozen group-close ledger.
const std = @import("std");
const ui = @import("ui");
const controller = @import("group_close_controller.zig");
const styles = @import("group_close_styles.zig");
const theme = @import("app_theme.zig");
pub const Props = struct {
    group_name: []const u8,
    plan: *const controller.Plan,
    partial: bool,
    cancel: ui.Handler(void),
    approve: ui.Handler(void),
};
pub fn render(cx: *ui.Cx, scope: *ui.Scope, dialog: *ui.Node, body: *ui.Node, props: Props) !*ui.Node {
    dialog.setStyleInline(cx.allocator, styles.dialog(props.partial));
    body.setStyleInline(cx.allocator, styles.body());
    var heading_style = styles.slot(13, 20);
    heading_style.direction = .row;
    heading_style.align_items = .center;
    heading_style.gap = 8;
    const heading = try ui.box(cx, heading_style, .{});
    heading.meta.ownership.meta.test_id = "groups.close.heading";
    try body.appendChild(cx.allocator, heading);
    try heading.appendChild(cx.allocator, try theme.icon(cx, ui.icons.circle_alert, "warn_ink", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
    var buf: [512]u8 = undefined;
    const closing = props.plan.phase == .closing;
    const title = if (closing) "正在关闭组内会话" else if (props.partial) "部分成员尚未关闭" else try std.fmt.bufPrint(&buf, "关闭「{s}」的 {d} 个会话？", .{ props.group_name, props.plan.approvalCount() });
    try label(cx, heading, title, .{ .width = .fill(), .min_width = 0 }, styles.title());
    if (props.partial) {
        const counts = props.plan.counts();
        const summary = try std.fmt.bufPrint(&buf, "{s} · 已关闭 {d} · 未关闭 {d} · 待核实 {d}", .{ props.group_name, counts.closed, counts.unclosed, counts.unknown });
        try label(cx, body, summary, styles.slot(40, 18), styles.text(false));
    }
    const scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical, .rubber_band_y = false }).mount(scope, cx);
    scroll.container.setStyleInline(cx.allocator, styles.scroll(props.partial));
    scroll.container.meta.ownership.meta.test_id = "groups.close.members";
    scroll.content.setStyleInline(cx.allocator, styles.scrollContent());
    const list = try ui.box(cx, styles.list(), .{});
    for (props.plan.members.items, 0..) |*member, index| {
        var line = std.Io.Writer.Allocating.init(cx.allocator);
        defer line.deinit();
        const name = member.label();
        const separator = " · ";
        const display = if (std.mem.indexOf(u8, name, separator)) |at| (if (std.mem.eql(u8, name[0..at], name[at + separator.len ..])) name[0..at] else name) else name;
        try line.writer.print("{s} #{d}", .{ display, member.id });
        if (props.partial or !member.eligible or member.state != .queued) try line.writer.print(" · {s}", .{stateText(member.state)});
        if (!props.partial and member.eligible and member.state == .queued) {
            const impact = member.impact;
            if (impact.detail_len != 0) {
                try line.writer.writeByte('\n');
                try line.writer.writeAll(impact.detailText());
            }
            if (member.risk & 8 != 0) try line.writer.writeAll("\n运行命令将结束");
            if (impact.transfer != 0 or member.risk & 1 != 0) try line.writer.writeAll(" · 传输暂停并保留");
            if (impact.ai != 0 or member.risk & 2 != 0) try line.writer.writeAll(" · 停止 AI");
            if (impact.socks != 0 or member.risk & 4 != 0) try line.writer.writeAll(" · 释放 SOCKS");
            if (impact.unknown != 0 or member.risk & 16 != 0) try line.writer.writeAll(" · 存在待核实资源");
        }
        if (member.remote_effect_unknown) try line.writer.writeAll(" · 远端后果待核实");
        var text_style = styles.text(true);
        if (props.partial) text_style.color = if (member.state == .closed) theme.current().ok_ink else theme.current().warn_ink;
        if (index != 0) {
            const rule = try ui.box(cx, .{ .height = .{ .px = 1 }, .width = .fill(), .margin = .{ .left = 24 }, .background = theme.current().border, .flex_shrink = 0 }, .{});
            try theme.bindMaterial(cx, scope, rule, "border");
            try list.appendChild(cx.allocator, rule);
        }
        const entry = try ui.box(cx, .{ .width = .fill(), .direction = .row, .gap = 8, .align_items = .center, .padding = .{ .top = 8, .bottom = if (index == 0) 8 else 7 }, .flex_shrink = 0 }, .{});
        try entry.appendChild(cx.allocator, try theme.icon(cx, ui.icons.terminal, "fg_2", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
        const row = try ui.text(cx, "", text_style);
        try row.setTextContent(cx.allocator, line.writer.buffered());
        if (props.partial) {
            if (member.state == .closed) theme.bindInk(row, "ok_ink") else theme.bindInk(row, "warn_ink");
        } else theme.bindInk(row, "fg_1");
        row.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
        try entry.appendChild(cx.allocator, row);
        try list.appendChild(cx.allocator, entry);
    }
    try scroll.content.appendChild(cx.allocator, list);
    if (props.partial) {
        try label(cx, scroll.content, "已关闭成员保留结果；只重试尚未关闭的原成员。", .{ .width = .fill(), .flex_shrink = 0 }, styles.note());
    } else {
        try label(cx, scroll.content, "独立页签将一并关闭，已关闭的会话无法自动恢复。", .{ .width = .fill(), .flex_shrink = 0 }, styles.text(false));
    }
    try body.appendChild(cx.allocator, scroll.container);
    const actions = try ui.box(cx, styles.actions(props.partial), .{});
    const cancel = try ui.widgets.Button(.{ .size = .sm, .label = if (props.plan.phase == .closing) "停止后续关闭" else if (props.partial) "收起结果" else "取消", .variant = .secondary, .on_click = props.cancel }).mount(scope, cx);
    cancel.setStyleInline(cx.allocator, styles.button(props.partial, false, closing));
    cancel.meta.ownership.meta.test_id = "groups.close.cancel";
    try actions.appendChild(cx.allocator, cancel);
    const approve_label = if (props.partial) "重试未关闭项" else try std.fmt.bufPrint(&buf, "关闭全部 {d} 个会话", .{props.plan.approvalCount()});
    const approve = try ui.widgets.Button(.{ .size = .sm, .label = if (props.partial) "重试未关闭项" else "关闭全部会话", .a11y_label = try scope.createText(approve_label, .{}), .disabled = props.plan.phase == .closing or props.plan.phase == .complete, .variant = @as(ui.widgets.ButtonVariant, if (props.partial) .primary else .danger), .on_click = props.approve }).mount(scope, cx);
    if (props.partial) try theme.stylePrimary(cx, scope, approve, null);
    approve.setStyleInline(cx.allocator, styles.button(props.partial, true, closing));
    approve.meta.ownership.meta.test_id = "groups.close.accept";
    try actions.appendChild(cx.allocator, approve);
    try body.appendChild(cx.allocator, actions);
    try scope.createEffect(.{ .cx = cx, .dialog = dialog, .list = list, .cancel = cancel, .approve = approve, .partial = props.partial, .publication = try cx.themeSignal(scope) }, struct {
        fn paint(ctx: anytype) void {
            _ = ctx.publication.get();
            ctx.dialog.setBackground(theme.current().overlay);
            ctx.list.setBackground(theme.popupInset());
            ctx.cancel.setBackground(theme.popupAction());
            ctx.approve.setBackground(if (ctx.partial) theme.current().action_accent else styles.danger());
        }
    }.paint);
    try @import("compact_overlay_layout.zig").mount(cx, scope, dialog, scroll.container, scroll.content, if (props.partial) 140 else 116, if (props.partial) 132 else 180, actions, if (props.partial) 96 else 72);
    return cancel;
}
fn label(cx: *ui.Cx, parent: *ui.Node, value: []const u8, box: ui.BoxStyle, text: ui.TextStyle) !void {
    const node = try ui.text(cx, "", text);
    try node.setTextContent(cx.allocator, value);
    if (ui.Color.eql(text.color, theme.current().fg_1)) theme.bindInk(node, "fg_1") else theme.bindInk(node, "fg_2");
    node.setStyleInline(cx.allocator, box);
    try parent.appendChild(cx.allocator, node);
}
pub fn stateText(state: controller.MemberState) []const u8 {
    return switch (state) {
        .queued => "等待关闭",
        .await_confirm => "等待成员确认",
        .closing => "正在关闭",
        .closed => "已关闭",
        .cancelled => "已取消 · 仍存活",
        .failed => "关闭失败 · 可重试",
        .cleanup_unknown => "资源释放待核实",
    };
}
