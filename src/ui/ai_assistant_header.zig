//! One shell for main and child conversations; consumers append authorized
//! actions to the same header instead of maintaining a second layout.
const ui = @import("ui");
const std = @import("std");
const S = @import("ai_assistant_styles.zig");
const theme = @import("app_theme.zig");
pub const View = struct {
    grip: *ui.Node,
    bar: *ui.Node,
    brand_pill: *ui.Node,
    brand_logo: *ui.Node,
    brand_drag: *ui.Node,
    owner: *ui.Node,
    owner_pill: *ui.Node,
    spacer: *ui.Node,
};
pub fn mountCountBadge(cx: *ui.Cx, button: *ui.Node, test_id: []const u8) !*ui.Node {
    button.setStyleInline(cx.allocator, .{ .position = .relative });
    const badge = try ui.textStyled(cx, S.countBadgeText, "");
    badge.setStyleInline(cx.allocator, S.countBadge(cx.tokens));
    badge.meta.ownership.meta.test_id = test_id;
    badge.setDisplay(.none);
    badge.setHitTestVisible(false);
    try button.appendChild(cx.allocator, badge);
    return badge;
}
pub fn mountDotBadge(cx: *ui.Cx, button: *ui.Node, test_id: []const u8) !*ui.Node {
    button.setStyleInline(cx.allocator, .{ .position = .relative });
    const dot = try ui.boxStyled(cx, S.countDot, .{});
    dot.meta.ownership.meta.test_id = test_id;
    dot.setDisplay(.none);
    dot.setHitTestVisible(false);
    try button.appendChild(cx.allocator, dot);
    return dot;
}
pub fn updateDotBadge(_: *ui.Cx, dot: *ui.Node, visible: bool) void {
    dot.setDisplay(if (visible) .flex else .none);
}
pub fn updateCountBadge(cx: *ui.Cx, badge: *ui.Node, count: usize) !void {
    var buffer: [32]u8 = undefined;
    const number = try std.fmt.bufPrint(&buffer, "{d}", .{count});
    if (!std.mem.eql(u8, badge.getText().?.content, number)) try badge.setTextContent(cx.allocator, number);
    badge.setDisplay(if (count == 0) .none else .flex);
}
pub fn repaintCountBadge(cx: *ui.Cx, badge: *ui.Node) void {
    badge.setStyleInline(cx.allocator, S.countBadge(cx.tokens));
    badge.setTextColor(theme.current().accent_ink);
}
pub fn mount(cx: *ui.Cx, panel: *ui.Node, owner: []const u8) !View {
    const grip = try ui.boxStyled(cx, S.gripRow, .{});
    try grip.appendChild(cx.allocator, try ui.boxStyled(cx, S.grip, .{}));
    try panel.appendChild(cx.allocator, grip);
    const bar = try ui.boxStyled(cx, S.header, .{});
    bar.meta.ownership.meta.test_id = "ai.header";
    const brand_pill = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 6, .height = .{ .px = 26 }, .padding = .{ .left = 4, .right = 6 }, .margin = .{ .left = -4 }, .border = .{ .radius = 7 }, .flex_shrink = 0, .cursor = .grab, .hit_behavior = .@"opaque" }, .{});
    brand_pill.meta.ownership.meta.test_id = "ai.brand";
    brand_pill.behavior.interaction.a11y = .{ .role = .button, .label = "拖动到窗口四边停靠" };
    const brand_slot = try ui.box(cx, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .align_items = .center, .justify = .center, .flex_shrink = 0, .hit_behavior = .pass_through }, .{});
    const brand_logo = try ui.iconTint(cx, ui.icons.sparkles, theme.current().accent, S.regionIcon());
    brand_logo.meta.ownership.meta.test_id = "ai.brand.logo";
    brand_logo.setHitTestVisible(false);
    try brand_slot.appendChild(cx.allocator, brand_logo);
    const brand_drag = try ui.iconTint(cx, ui.icons.move, theme.current().fg_1, S.regionIcon());
    brand_drag.meta.ownership.meta.test_id = "ai.brand.drag";
    brand_drag.setDisplay(.none);
    brand_drag.setHitTestVisible(false);
    try brand_slot.appendChild(cx.allocator, brand_drag);
    try brand_pill.appendChild(cx.allocator, brand_slot);
    const title = try ui.textStyled(cx, S.title, "AI 助手");
    title.setHitTestVisible(false);
    try brand_pill.appendChild(cx.allocator, title);
    try bar.appendChild(cx.allocator, brand_pill);
    const label = try ui.textStyled(cx, S.ownerText, owner);
    label.meta.ownership.meta.test_id = "ai.owner.label";
    label.setStyleInline(cx.allocator, .{ .max_width = 144, .min_width = 0, .flex_shrink = 1 });
    const pill = try ui.boxStyled(cx, S.ownerPill, .{});
    pill.meta.ownership.meta.test_id = "ai.owner";
    try pill.appendChild(cx.allocator, label);
    try bar.appendChild(cx.allocator, pill);
    const spacer = try ui.spacer(cx);
    try bar.appendChild(cx.allocator, spacer);
    try panel.appendChild(cx.allocator, bar);
    return .{ .grip = grip, .bar = bar, .brand_pill = brand_pill, .brand_logo = brand_logo, .brand_drag = brand_drag, .owner = label, .owner_pill = pill, .spacer = spacer };
}
