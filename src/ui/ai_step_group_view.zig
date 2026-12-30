//! Aggregates existing step cards without changing their content or disclosure.
const std = @import("std");
const ui = @import("ui");
const S = @import("ai_step_group_styles.zig");
const theme = @import("app_theme.zig");
const groups = @import("../ai/step_groups.zig");
const events = @import("../ai/step_events.zig");
const motion = @import("layout_motion.zig");
pub const Props = struct {
    group: *groups.State,
    title: []const u8,
    projection: []const u8,
    tool_name: ?[]const u8 = null,
    step_count: ?usize = null,
    phase: events.Phase,
    tone: ?@import("ai_step_disclosure.zig").Tone = null,
    status: ?[]const u8 = null,
    elapsed_ms: u64,
    live: bool = false,
    on_toggle: ?ui.Handler(void) = null,
};
pub const Result = struct {
    root: *ui.Node,
    content: *ui.Node,
    state: *State,
    pub fn update(self: Result, props: Props) !void {
        try self.state.update(props);
    }
};
const State = struct {
    cx: *ui.Cx,
    props: Props,
    disclosure: *motion.Disclosure,
    indicator: *@import("ai_step_disclosure.zig").Indicator,
    clock: *ui.Node,
    title: *ui.Node,
    title_text: *ui.Signal([]const u8),
    projection: *ui.Node,
    count: *ui.Node,
    count_separator: *ui.Node,
    bottom_edge: *ui.Node,
    mounted_ms: u64,
    last_tick_ms: u64 = 0,
    fn update(self: *State, props: Props) !void {
        if (self.props.group != props.group) {
            props.group.retain();
            self.props.group.release();
        }
        self.props = props;
        self.mounted_ms = monotonicMs();
        self.title_text.set(props.title);
        try self.title.setTextContent(self.cx.allocator, props.title);
        const disclosure = @import("ai_step_disclosure.zig");
        const tone = props.tone orelse disclosure.phaseTone(props.phase);
        const color = disclosure.iconColor(tone);
        const asset = disclosure.activityIcon(props.tool_name);
        if (asset.icon_id) |id| if (asset.pickRep(14)) |rep| self.indicator.activity.setIcon(.{ .icon_id = id, .rep = rep, .tint = color });
        disclosure.bindIconColor(self.indicator.activity, tone);
        const status = statusLabel(props);
        const text = try @import("ai_tool_header_projection.zig").withStatus(self.cx.allocator, props.projection, status);
        defer self.cx.allocator.free(text);
        try self.projection.setTextContent(self.cx.allocator, text);
        self.projection.setTextColor(disclosure.statusColor(tone));
        disclosure.bindStatusColor(self.projection, tone);
        self.count.setDisplay(if (props.step_count != null) .flex else .none);
        self.count_separator.setDisplay(if (props.step_count != null) .flex else .none);
        var buffer: [64]u8 = undefined;
        if (props.step_count) |count| try self.count.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&buffer, "{d} 个步骤", .{count}));
        try self.clock.setTextContent(self.cx.allocator, try elapsed(&buffer, props.elapsed_ms));
    }
    fn toggle(self: *State) void {
        self.props.group.expanded = !self.props.group.expanded;
        self.disclosure.setExpanded(self.props.group.expanded);
        self.indicator.setExpanded(self.props.group.expanded);
        if (self.props.on_toggle) |callback| callback.invoke();
        self.cx.requestRedraw();
    }
    fn cleanup(self: *State) void {
        self.cx.removeAfterLayoutHook(self);
        self.props.group.release();
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *State = @ptrCast(@alignCast(raw));
        // Nested details can increase the fit height after absolute children
        // have already been placed. Use the disclosure's resolved height.
        const top = self.disclosure.root.globalRect().h - self.bottom_edge.globalRect().h;
        const previous = self.bottom_edge.style.inset().top;
        const edge_moved = previous != .px or @abs(previous.px - top) > 0.05;
        if (edge_moved) self.bottom_edge.setStyle(self.cx.allocator, .inset, .{ .left = .{ .px = 0 }, .top = .{ .px = top } });
        const result: ui.AfterLayoutResult = if (edge_moved) .needs_layout else .done;
        if (@import("material_geometry.zig").snapshot(self.cx, self.disclosure.root) == null) return result;
        if (!self.props.live) return result;
        const now = monotonicMs();
        self.cx.scheduleRedrawAfterNs(100 * std.time.ns_per_ms);
        if (now -| self.last_tick_ms < 100) return result;
        self.last_tick_ms = now;
        var buffer: [32]u8 = undefined;
        const value = elapsed(&buffer, self.props.elapsed_ms +| (now -| self.mounted_ms)) catch return result;
        self.clock.setTextContent(self.cx.allocator, value) catch return result;
        return .needs_layout;
    }
};
fn monotonicMs() u64 {
    return @intCast(@divTrunc(@import("../platform/realtime.zig").monotonicNs(), std.time.ns_per_ms));
}
fn elapsed(buffer: []u8, ms: u64) ![]const u8 {
    return if (ms < 1000) std.fmt.bufPrint(buffer, "{d}ms", .{ms}) else std.fmt.bufPrint(buffer, "{d:.1}s", .{@as(f64, @floatFromInt(ms)) / 1000});
}
fn statusLabel(props: Props) []const u8 {
    if (props.status) |explicit| return explicit;
    if (props.phase == .failed or props.tone == .danger) return "有步骤失败";
    if (props.phase == .rejected) return "有步骤被拒绝";
    if (props.tone == .warning) return "有步骤待核实";
    if (props.phase == .cancelled) return "有步骤取消";
    return @import("ai_tool_header_projection.zig").phaseLabel(props.phase);
}
pub fn mount(cx: *ui.Cx, scope: *ui.Scope, props: Props) !Result {
    const root = try ui.boxStyled(cx, S.root, .{});
    root.meta.ownership.meta.test_id = "ai.step_group";
    const title_text = try scope.createText(props.title, .{});
    const header = try ui.widgets.Button(.{ .variant = .ghost, .label = "", .a11y_label = title_text, .base_style = S.headerButton() }).mount(scope, cx);
    header.setStyleInline(cx.allocator, S.header(cx.tokens));
    header.meta.ownership.meta.test_id = "ai.step_group.header";
    for (header.children.items) |child| child.setDisplay(.none);
    const palette = theme.current();
    const disclosure_ui = @import("ai_step_disclosure.zig");
    const tone = props.tone orelse disclosure_ui.phaseTone(props.phase);
    const indicator = try disclosure_ui.Indicator.mount(cx, scope, header, props.tool_name, disclosure_ui.iconColor(tone), props.group.expanded, "ai.step_group.status", "ai.step_group.disclosure");
    disclosure_ui.bindIconColor(indicator.activity, tone);
    // Align group title at +22px with turn status bar label (14px icon + 8px gap)
    // while keeping the 6px separator rhythm across the rest of the header.
    indicator.slot.setStyleInline(cx.allocator, .{ .margin = .{ .right = 2 } });
    const title = try ui.textStyled(cx, S.steps.title, props.title);
    title.setStyleInline(cx.allocator, S.steps.headerTitle(cx.tokens));
    title.meta.ownership.meta.test_id = "ai.step_group.title";
    try header.appendChild(cx.allocator, title);
    try header.appendChild(cx.allocator, try ui.boxStyled(cx, S.steps.headerSeparator, .{}));
    const summary = try ui.boxStyled(cx, S.summary, .{});
    summary.meta.ownership.meta.test_id = "ai.step_group.summary";
    const header_projection = @import("ai_tool_header_projection.zig");
    const status_label = statusLabel(props);
    const projected = try header_projection.withStatus(cx.allocator, props.projection, status_label);
    defer cx.allocator.free(projected);
    const count_label = try ui.text(cx, "", .{ .font_size = 10.5, .line_height = 16.0 / 10.5, .color = palette.fg_2 });
    count_label.setStyleInline(cx.allocator, S.count(cx.tokens));
    count_label.meta.ownership.meta.test_id = "ai.step_group.count";
    try summary.appendChild(cx.allocator, count_label);
    const count_separator = try ui.boxStyled(cx, S.steps.headerSeparator, .{});
    try summary.appendChild(cx.allocator, count_separator);
    const projection = try ui.text(cx, projected, .{ .font_size = 10.5, .line_height = 16.0 / 10.5, .color = disclosure_ui.statusColor(tone), .text_overflow = .ellipsis });
    disclosure_ui.bindStatusColor(projection, tone);
    projection.setStyleInline(cx.allocator, S.steps.headerSummary(cx.tokens));
    projection.meta.ownership.meta.test_id = "ai.step_group.projection";
    try summary.appendChild(cx.allocator, projection);
    try header.appendChild(cx.allocator, summary);
    var buffer: [32]u8 = undefined;
    const clock = try ui.textStyled(cx, S.steps.elapsed, try elapsed(&buffer, props.elapsed_ms));
    clock.setStyleInline(cx.allocator, S.steps.elapsedSlot(cx.tokens));
    clock.meta.ownership.meta.test_id = "ai.step_group.elapsed";
    try header.appendChild(cx.allocator, clock);
    try root.appendChild(cx.allocator, header);
    const content = try ui.boxStyled(cx, S.content, .{});
    content.meta.ownership.meta.test_id = "ai.step_group.content";
    const disclosure = try motion.Disclosure.mount(cx, scope, content, props.group.expanded);
    const top_edge = try ui.boxStyled(cx, S.edge, .{});
    top_edge.meta.ownership.meta.test_id = "ai.step_group.edge.top";
    top_edge.setHitTestVisible(false);
    try disclosure.root.appendChild(cx.allocator, top_edge);
    const bottom_edge = try ui.boxStyled(cx, S.edge, .{});
    bottom_edge.meta.ownership.meta.test_id = "ai.step_group.edge.bottom";
    bottom_edge.setHitTestVisible(false);
    try disclosure.root.appendChild(cx.allocator, bottom_edge);
    try root.appendChild(cx.allocator, disclosure.root);
    const state = try scope.createState(State, .{ .cx = cx, .props = props, .disclosure = disclosure, .indicator = indicator, .clock = clock, .title = title, .title_text = title_text, .projection = projection, .count = count_label, .count_separator = count_separator, .bottom_edge = bottom_edge, .mounted_ms = monotonicMs() });
    props.group.retain();
    scope.onCleanup(State, state, State.cleanup) catch |err| {
        props.group.release();
        return err;
    };
    try cx.addAfterLayoutHook(state, State.afterLayout);
    try state.update(props);
    _ = ui.clickable(header, cx.on(State, state, State.toggle));
    return .{ .root = root, .content = content, .state = state };
}
