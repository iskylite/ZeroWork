//! Built-in command cheat sheet. Every colour, material and divider is read
//! from the global theme, so the card repaints with the rest of the shell when
//! the user switches between the built-in and imported palettes.
const ui = @import("ui");
const theme = @import("app_theme.zig");
const catalog = @import("command_catalog.zig");

/// Floating pane shell: shared pane glass, 14pt radius and pane shadow.
fn cardStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .{ .px = 580 },
        .direction = .column,
        .background = theme.current().overlay,
        .glass = theme.floatingPaneGlass(),
        .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog },
        .shadow = theme.floatingPaneShadow(),
        .z_index = 20,
        .overflow = .hidden,
    };
}
/// Flat head; the only separation is a hairline under it.
fn headStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 46 },
        .direction = .row,
        .align_items = .center,
        .gap = 8,
        .padding = .{ .left = 18, .right = 18, .top = 0, .bottom = 0 },
        .border_bottom_width = 1,
        .border_bottom_color = theme.current().border,
        .flex_shrink = 0,
    };
}
fn rowsStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .direction = .column, .padding = .{ .left = 0, .right = 0, .top = 5, .bottom = 5 } };
}
fn rowStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 28 },
        .direction = .row,
        .align_items = .center,
        .gap = 11,
        .padding = .{ .left = 18, .right = 18, .top = 0, .bottom = 0 },
        .flex_shrink = 0,
    };
}
fn iconCellStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 20 }, .align_items = .center, .flex_shrink = 0 };
}
fn commandCellStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 150 }, .direction = .row, .flex_shrink = 0 };
}
fn footStyle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .fill(),
        .direction = .column,
        .gap = 0,
        .padding = .{ .left = 18, .right = 18, .top = 9, .bottom = 9 },
        .border_top_width = 1,
        .border_top_color = theme.current().border,
        .flex_shrink = 0,
    };
}
fn titleText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 13, .font_weight = 600, .color = theme.current().fg_1 };
}
fn hintText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10, .font_weight = 400, .color = theme.current().fg_3 };
}
fn footnoteText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10, .color = theme.current().fg_3, .line_height = 1.6 };
}
fn iconText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .color = theme.current().fg_1 };
}
fn commandText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .font_weight = 600, .color = theme.current().accent, .use_monospace_font = true };
}
fn descriptionText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11.5, .color = theme.current().fg_2 };
}

pub fn mountCard(cx: *ui.Cx) !*ui.Node {
    const card = try ui.boxStyled(cx, cardStyle, .{});

    @import("floating_input.zig").protect(cx, card);
    // 头部（ch：padding 13 18，高 ~46，字 13·600 + 右注 10 fg3）
    const ch = try ui.boxStyled(cx, headStyle, .{});
    try ch.appendChild(cx.allocator, try ui.textStyled(cx, titleText, "❓ 内置指令速查"));
    try ch.appendChild(cx.allocator, try ui.spacer(cx));
    try ch.appendChild(cx.allocator, try ui.textStyled(cx, hintText, "Esc 关闭"));
    try card.appendChild(cx.allocator, ch);

    // 14 行速查（容器 padding 5 0；行高 ~28.5）
    const rows = try ui.boxStyled(cx, rowsStyle, .{});
    for (catalog.entries) |c| {
        try rows.appendChild(cx.allocator, try cmdRow(cx, c));
    }
    try card.appendChild(cx.allocator, rows);

    // 脚注（cf：padding 9 18，两行 10px lh1.6）
    const cf = try ui.boxStyled(cx, footStyle, .{});
    try cf.appendChild(cx.allocator, try ui.textStyled(cx, footnoteText, "在空命令行输入 @ 查看指令。"));
    try cf.appendChild(cx.allocator, try ui.textStyled(cx, footnoteText, "输入 @@ 可发送普通 @ 字符。"));
    try card.appendChild(cx.allocator, cf);
    return card;
}

/// 速查行：ic(20) + cmd(150 mono 11·600 acc) + ds(11.5 fg2)。
fn cmdRow(cx: *ui.Cx, c: catalog.Entry) !*ui.Node {
    const row = try ui.boxStyled(cx, rowStyle, .{});
    const ic = try ui.boxStyled(cx, iconCellStyle, .{});
    try ic.appendChild(cx.allocator, try ui.textStyled(cx, iconText, c.icon));
    try row.appendChild(cx.allocator, ic);
    const cmd_col = try ui.boxStyled(cx, commandCellStyle, .{});
    try cmd_col.appendChild(cx.allocator, try ui.textStyled(cx, commandText, c.usage));
    try row.appendChild(cx.allocator, cmd_col);
    try row.appendChild(cx.allocator, try ui.textStyled(cx, descriptionText, c.description));
    return row;
}
