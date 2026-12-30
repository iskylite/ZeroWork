//! Shared native controls for Rex-style settings cards and field rows.
const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const config = @import("../config.zig");
const values = @import("../settings_values.zig");
const schema = @import("../settings_schema.zig");
const window_policy = @import("../../transfer/window_policy.zig");
pub const S = @import("../settings_styles.zig");
pub const Key = binding.Key;
pub const Summary = *const fn (config.Config, []u8) anyerror![]const u8;
pub const Enabled = *const fn (config.Config) bool;

fn inputPresentation(key: Key, label: []const u8) struct { label: []const u8, unit: ?[]const u8 } {
    if (std.mem.eql(u8, key.section, "log") and std.mem.eql(u8, key.key, "retention_days")) return .{ .label = "保留天数", .unit = "天" };
    if (std.mem.lastIndexOf(u8, label, "（")) |start| {
        if (std.mem.endsWith(u8, label, "）")) return .{ .label = label[0..start], .unit = label[start + "（".len .. label.len - "）".len] };
    }
    return .{ .label = label, .unit = null };
}

pub const RexCard = struct {
    root: *ui.Node,
    card: *ui.Node,
    body: *ui.Node,
    header: *ui.Node,
    title: *ui.Node,
    summary: *ui.Node,
    trailing: *ui.Node,
};

/// Mount a Rex-style non-collapsible settings section: outer heading row above
/// a crisp inset card whose rows are separated by 1px dividers.
pub fn rexCard(cx: *ui.Cx, bound: *binding.Binding, title: []const u8, summary: []const u8, id: []const u8) !RexCard {
    const outer = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 6, .flex_shrink = 0, .min_width = 0 }, .{});
    const header = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .min_height = 20, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 6, .right = 4 }, .flex_shrink = 0, .min_width = 0 }, .{});
    header.meta.ownership.meta.test_id = try stableId(bound.scope, id, ".header");
    const title_node = try ui.text(cx, try owned(bound.scope, title), .{ .font_size = 13, .font_weight = 700, .line_height = 18.0 / 13.0, .color = S.theme.current().fg_1 });
    S.theme.bindInk(title_node, "fg_1");
    title_node.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
    try header.appendChild(cx.allocator, title_node);
    const summary_node = try ui.textStyled(cx, S.note, try owned(bound.scope, summary));
    summary_node.setStyleInline(cx.allocator, .{ .flex = 1, .min_width = 0 });
    summary_node.setDisplay(if (summary.len != 0) .flex else .none);
    summary_node.meta.ownership.meta.test_id = try stableId(bound.scope, id, ".summary");
    try header.appendChild(cx.allocator, summary_node);
    const trailing = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 }, .{});
    try header.appendChild(cx.allocator, trailing);
    if (title.len != 0) try outer.appendChild(cx.allocator, header);

    var card_style = S.sectionState(true);
    card_style.padding = .{ .left = 16, .right = 16, .top = 2, .bottom = 2 };
    const card = try ui.box(cx, card_style, .{});
    @import("../../ui/layer_materials.zig").card(card, .settings_card);
    card.meta.ownership.meta.test_id = id;
    const body = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 0, .flex_shrink = 0, .min_width = 0 }, .{});
    try card.appendChild(cx.allocator, body);
    try outer.appendChild(cx.allocator, card);
    return .{ .root = outer, .card = card, .body = body, .header = header, .title = title_node, .summary = summary_node, .trailing = trailing };
}

/// Arrange the native Accordion parts once for callers that still require it.
pub fn sectionHeader(cx: *ui.Cx, scope: *ui.Scope, result: ui.widgets.AccordionItemResult, icon: ui.SvgAsset, expanded: bool, summary: []const u8, id: []const u8) !*SectionHeading {
    @import("../../ui/layer_materials.zig").card(result.item, .settings_card);
    result.item.setStyleInline(cx.allocator, S.sectionState(expanded));
    result.header.setStyleInline(cx.allocator, S.summaryHeader(summary.len != 0));
    result.header.setBorderWidth(0);
    try bindHeaderInteraction(cx, result.item.meta.ownership.scope.scope orelse scope, result.header);

    result.header.removeChild(result.chevron);
    result.header.removeChild(result.title);
    try result.header.appendChild(cx.allocator, try ui.iconTintStyled(cx, icon, S.theme.current().accent_ink, S.sectionIcon(undefined)));
    const heading = try ui.boxStyled(cx, S.sectionHeading, .{});
    try result.header.appendChild(cx.allocator, heading);
    result.title.setStyleInline(cx.allocator, S.sectionTitle(undefined));
    if (result.title.getText()) |old| {
        var text = old;
        text.font_size = 13;
        text.font_weight = 600;
        text.line_height = S.geometry.section_title_line / 13.0;
        text.color = S.theme.current().fg_1;
        result.title.setText(text);
    }
    try heading.appendChild(cx.allocator, result.title);
    const summary_node = try ui.textStyled(cx, S.sectionSummary, try owned(scope, summary));
    summary_node.style.width = .fill();
    summary_node.setStyleInline(cx.allocator, .{ .min_width = 0 });
    summary_node.setDisplay(if (summary.len != 0) .flex else .none);
    summary_node.meta.ownership.meta.test_id = try stableId(scope, id, ".summary");
    try heading.appendChild(cx.allocator, summary_node);
    result.chevron.setStyleInline(cx.allocator, S.sectionChevron(undefined));
    result.chevron.setOpacity(if (expanded) 0 else 1);
    try result.header.appendChild(cx.allocator, result.chevron);
    const owner_scope = result.item.meta.ownership.scope.scope orelse scope;
    const state = try owner_scope.createState(SectionHeading, .{ .cx = cx, .header = result.header, .title = result.title, .summary = summary_node, .chevron = result.chevron, .hovered = try ui.hooks.useHover(owner_scope, result.header), .focused = (try ui.hooks.useFocusState(owner_scope, cx, result.header)).visible });
    try cx.addAfterLayoutHook(state, SectionHeading.afterLayout);
    try owner_scope.onCleanup(SectionHeading, state, SectionHeading.cleanup);
    return state;
}

pub const SectionHeading = struct {
    cx: *ui.Cx,
    header: *ui.Node,
    title: *ui.Node,
    summary: *ui.Node,
    chevron: ?*ui.Node = null,
    hovered: ?*ui.Signal(bool) = null,
    focused: ?*ui.Signal(bool) = null,
    accessory: ?*ui.Node = null,
    trailing: ?*ui.Node = null,

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *SectionHeading = @ptrCast(@alignCast(raw));
        const expanded = if (self.header.behavior.interaction.a11y) |a| (a.expanded orelse true) else true;
        const hovered = if (self.hovered) |h| h.peek() else false;
        const focused = if (self.focused) |f| f.peek() else false;
        const opacity: f32 = if (!expanded or hovered or focused) 1 else 0;
        if (self.chevron) |chev| if (chev.getOpacity() != opacity) chev.setOpacity(opacity);
        var changed = false;
        if (self.accessory) |accessory| {
            const area = accessory.globalRect();
            const top = self.header.style.padding.top + (self.header.globalRect().h - self.header.style.padding.vertical() - area.h) / 2;
            const inset: ui.Inset = .{ .right = .{ .px = 16 }, .top = .{ .px = top } };
            if (!std.meta.eql(accessory.style.ext.?.inset, inset)) {
                accessory.setStyle(self.cx.allocator, .inset, inset);
                changed = true;
            }
            const reserve = area.w + 8;
            if (self.chevron) |chev| if (chev.style.margin.right != reserve) {
                chev.setStyle(self.cx.allocator, .margin, .{ .right = reserve });
                changed = true;
            };
        }
        return if (changed) .needs_layout else .done;
    }
    fn cleanup(self: *SectionHeading) void {
        self.cx.removeAfterLayoutHook(self);
    }
};

pub fn bindHeaderInteraction(cx: *ui.Cx, scope: *ui.Scope, header: *ui.Node) !void {
    const hovered = try ui.hooks.useHover(scope, header);
    const focused = try ui.hooks.useFocusState(scope, cx, header);
    try scope.createEffect(.{ .cx = cx, .scope = scope, .header = header, .hovered = hovered, .focused = focused.visible, .publication = try cx.themeSignal(scope) }, struct {
        fn run(ctx: anytype) void {
            if (ctx.scope.willBeDisposedAfterReactiveCallback()) return;
            _ = ctx.publication.get();
            ctx.header.setStyle(ctx.cx.allocator, .background, if (ctx.hovered.get() or ctx.focused.get()) S.cardHover() else ui.Color.TRANSPARENT);
        }
    }.run);
}

pub fn owned(scope: *ui.Scope, text: []const u8) ![]const u8 {
    const Owner = struct {
        allocator: std.mem.Allocator,
        value: []u8,
        fn cleanup(self: *@This()) void {
            self.allocator.free(self.value);
            self.allocator.destroy(self);
        }
    };
    const owner = try scope.allocator.create(Owner);
    errdefer scope.allocator.destroy(owner);
    owner.* = .{ .allocator = scope.allocator, .value = try scope.allocator.dupe(u8, text) };
    errdefer scope.allocator.free(owner.value);
    try scope.onCleanup(Owner, owner, Owner.cleanup);
    return owner.value;
}

pub fn stableId(scope: *ui.Scope, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const value = try std.fmt.allocPrint(scope.allocator, "{s}{s}", .{ prefix, suffix });
    defer scope.allocator.free(value);
    return owned(scope, value);
}

pub const Page = struct {
    bound: *binding.Binding,
    cx: *ui.Cx,
    root: *ui.Node,
    fields: std.ArrayList(*Field) = .empty,
    sections: std.ArrayList(*Section) = .empty,

    pub fn create(cx: *ui.Cx, bound: *binding.Binding, id: []const u8) !*Page {
        const self = try bound.scope.allocator.create(Page);
        self.* = .{ .bound = bound, .cx = cx, .root = try ui.boxStyled(cx, S.sectionColumn, .{}) };
        try bound.scope.onCleanup(Page, self, Page.cleanup);
        self.root.meta.ownership.meta.test_id = id;
        try cx.addAfterLayoutHook(self, Page.afterLayout);
        try bound.scope.createEffect(.{ .page = self }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.page.bound.saving.get();
                for (ctx.page.fields.items) |field| field.refresh();
                for (ctx.page.sections.items) |item| item.refresh();
            }
        }.run);
        return self;
    }
    fn cleanup(self: *Page) void {
        self.cx.removeAfterLayoutHook(self);
        self.fields.deinit(self.bound.scope.allocator);
        self.sections.deinit(self.bound.scope.allocator);
        self.bound.scope.allocator.destroy(self);
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Page = @ptrCast(@alignCast(raw));
        const wide_width: f32 = if (self.cx.viewport.width <= 900) 168 else S.geometry.control_width;
        var changed = false;
        for (self.fields.items) |field| {
            if (field.checked != null or field.segmented or field.control == null) continue;
            const width: f32 = if (field.compact_width) S.geometry.numeric_control_width else wide_width;
            const outer = field.row.children.items[field.row.children.items.len - 1];
            const inner = if (field.input_result) |input| input.input_container else field.control.?;
            for ([_]*ui.Node{ outer, field.control.?, inner }) |node| {
                if (node.style.width != .px or node.style.width.px != width) {
                    node.setStyleInline(self.cx.allocator, .{ .width = .{ .px = width }, .flex_shrink = 0 });
                    changed = true;
                }
            }
        }
        return if (changed) .needs_layout else .done;
    }
    pub fn refresh(self: *Page) void {
        for (self.fields.items) |field| field.refresh();
        for (self.sections.items) |item| item.refresh();
        self.bound.valuesChanged();
    }
    pub fn footnote(self: *Page, text: []const u8) !void {
        const wrap = try ui.box(self.cx, .{ .width = .fill(), .padding = .{ .left = 8, .right = 8, .top = 0, .bottom = 2 }, .flex_shrink = 0 }, .{});
        const label = try ui.text(self.cx, try owned(self.bound.scope, text), .{ .font_size = 11, .line_height = 16.0 / 11.0, .color = S.secondaryInk(), .wrap = .word });
        S.theme.bindInk(label, "fg_2");
        try wrap.appendChild(self.cx.allocator, label);
        try self.root.appendChild(self.cx.allocator, wrap);
    }
    fn actionState(self: *Page, action: binding.Action) binding.ActionState {
        return if (self.bound.hooks.action_state) |read| read(self.bound.hooks.context, action) else .{};
    }
    pub fn section(self: *Page, title: []const u8, description: []const u8, _: ui.SvgAsset, bit: u6, id: []const u8, summary: ?Summary) !*Section {
        const self_section = try self.bound.scope.allocator.create(Section);
        self_section.* = .{ .page = self, .bit = bit, .root = undefined, .body = undefined, .header = undefined, .expanded = undefined, .summary = summary, .description = description, .title = title, .heading = undefined };
        try self.bound.scope.onCleanup(Section, self_section, Section.cleanup);
        self_section.expanded = try self.bound.scope.createSignal(bool, true);
        const rex = try rexCard(self.cx, self.bound, title, description, id);
        const heading_state = try self.bound.scope.createState(SectionHeading, .{
            .cx = self.cx,
            .header = rex.header,
            .title = rex.title,
            .summary = rex.summary,
            .trailing = rex.trailing,
        });
        self_section.root = rex.card;
        self_section.body = rex.body;
        self_section.header = rex.header;
        self_section.heading = heading_state;
        try self.root.appendChild(self.cx.allocator, rex.root);
        try self.sections.append(self.bound.scope.allocator, self_section);
        self_section.refresh();
        return self_section;
    }
    pub fn finish(self: *Page) !*ui.Node {
        for (self.sections.items) |item| item.refresh();
        if (self.root.children.items.len == 0) try self.root.appendChild(self.cx.allocator, try ui.textStyled(self.cx, S.note, "没有匹配的设置"));
        return self.root;
    }
};

pub const Section = struct {
    page: *Page,
    bit: u6,
    root: *ui.Node,
    body: *ui.Node,
    header: *ui.Node,
    expanded: *ui.Signal(bool),
    summary: ?Summary,
    description: []const u8,
    title: []const u8,
    heading: *SectionHeading,
    fn cleanup(self: *Section) void {
        self.page.bound.scope.allocator.destroy(self);
    }
    fn fold(self: *Section, open: bool) void {
        const bound = self.page.bound;
        if (bound.controller.state() == .saving or bound.controller.search_query.len != 0) return;
        self.expanded.set(open);
        const mask = @as(u64, 1) << self.bit;
        if (open) bound.controller.folded_sections &= ~mask else bound.controller.folded_sections |= mask;
        self.refresh();
        bound.cx.requestRedraw();
    }
    fn refresh(self: *Section) void {
        var buffer: [512]u8 = undefined;
        const text = if (self.summary) |render| render(self.page.bound.controller.model.value, &buffer) catch self.description else self.description;
        self.heading.summary.setTextContent(self.page.cx.allocator, text) catch {};
        self.heading.summary.setDisplay(if (text.len != 0) .flex else .none);
    }
    pub fn matches(self: *Section, terms: []const u8) bool {
        return binding.matches(self.page.bound.controller.search_query, terms);
    }
    fn matchesField(self: *Section, label: []const u8, key: []const u8, help: []const u8) bool {
        const query = self.page.bound.controller.search_query;
        return binding.matches(query, self.title) or binding.matches(query, self.description) or binding.matches(query, label) or binding.matches(query, key) or binding.matches(query, help);
    }
    pub fn addDivider(self: *Section) !void {
        if (self.body.children.items.len == 0) return;
        const div = try ui.boxStyled(self.page.cx, S.rowDivider, .{});
        try self.body.appendChild(self.page.cx.allocator, div);
    }
    pub fn input(self: *Section, key: Key, label: []const u8, help: []const u8, enabled: ?Enabled) !void {
        if (!self.matchesField(label, key.key, help)) return;
        try self.addDivider();
        const presentation = inputPresentation(key, label);
        const field = try Field.create(self.page, key, presentation.label, help, enabled);
        const is_numeric = presentation.unit != null or (schema.find(key.section, key.key) != null and blk: {
            const val = values.read(self.page.bound.controller.model.value, key.section, key.key) orelse break :blk false;
            break :blk val == .unsigned or val == .decimal;
        });
        field.compact_width = is_numeric;
        const ctrl_w: f32 = if (is_numeric) S.geometry.numeric_control_width else S.geometry.control_width;
        var buffer: [512]u8 = undefined;
        const raw = self.page.bound.controller.raw_fields[schema.find(key.section, key.key).?].input;
        field.text = try self.page.bound.scope.createText(raw orelse try valueText(self.page.bound.controller.model.value, key, &buffer), .{});
        field.input_result = try ui.widgets.Input(.{ .value = field.text.?, .append_text = presentation.unit, .disabled = field.disabled, .on_change = self.page.cx.on(Field, field, Field.edit), .on_submit = self.page.cx.on(Field, field, Field.submit) }).mountResult(self.page.bound.scope, self.page.cx);
        @import("../../ui/app_theme.zig").styleSettingsInput(field.input_result.?);
        const result = &field.input_result.?;
        var ctrl_style = S.fieldControl(undefined);
        ctrl_style.width = .{ .px = ctrl_w };
        result.input_container.setStyleInline(self.page.cx.allocator, ctrl_style);
        result.node.style.width = .{ .px = ctrl_w };
        result.node.style.flex_shrink = 0;
        S.tuneInput(result);
        result.input_container.meta.ownership.meta.test_id = try stableId(self.page.bound.scope, "settings.field.", key.key);
        result.input_container.behavior.events.on_event_capture = Field.onEvent;
        result.input_container.behavior.events.capture_context = field;
        try self.page.bound.registerInput(result.state);
        try self.page.bound.registerEscape(result.state, field, Field.escapeFromHost);
        field.control = result.node;
        try field.row.appendChild(self.page.cx.allocator, result.node);
        try self.body.appendChild(self.page.cx.allocator, field.root);
        field.refresh();
    }
    pub fn segmented(self: *Section, key: Key, label: []const u8, help: []const u8, options: []const ui.widgets.SelectOption, enabled: ?Enabled) !void {
        if (!self.matchesField(label, key.key, help)) return;
        try self.addDivider();
        const field = try Field.create(self.page, key, label, help, enabled);
        field.segmented = true;
        const current = values.read(self.page.bound.controller.model.value, key.section, key.key).?.text;
        const dark = S.theme.currentName() == .dark;
        const track = try ui.box(self.page.cx, .{
            .height = .{ .px = 28 },
            .direction = .row,
            .align_items = .center,
            .padding = ui.Padding.all(2),
            .gap = 2,
            .background = if (dark) ui.Color.WHITE.withAlpha(24) else ui.Color.lerp(S.theme.current().well.withAlpha(255), S.theme.current().fg_2.withAlpha(255), 0.12).withAlpha(235),
            .border = .{ .width = 0, .radius = 14 },
            .flex_shrink = 0,
        }, .{});
        track.meta.ownership.meta.test_id = try stableId(self.page.bound.scope, "settings.field.", key.key);
        const SegGroup = struct {
            buttons: [8]?*ui.Node = @splat(null),
            values: [8][]const u8 = undefined,
            count: usize = 0,
        };
        if (options.len > 8) return error.TooManySegments;
        const group = try self.page.bound.scope.createState(SegGroup, .{ .count = options.len });
        const SegChoice = struct {
            field: *Field,
            value: []const u8,
            group: *SegGroup,
            fn choose(ctx: *@This()) void {
                if (ctx.field.disabled.peek()) return;
                ctx.field.page.bound.controller.editKey(ctx.field.key.section, ctx.field.key.key, .{ .text = ctx.value }) catch return;
                const d = S.theme.currentName() == .dark;
                const c = S.theme.current();
                for (ctx.group.buttons[0..ctx.group.count], ctx.group.values[0..ctx.group.count]) |maybe_btn, v| {
                    if (maybe_btn) |b| {
                        const sel = std.mem.eql(u8, v, ctx.value);
                        b.setStyleInline(ctx.field.page.cx.allocator, .{
                            .background = if (sel) (if (d) ui.Color.WHITE.withAlpha(42) else ui.Color.WHITE.withAlpha(250)) else ui.Color.TRANSPARENT,
                            .text_color = if (sel) c.fg_1 else c.fg_2,
                            .border = .{ .width = if (sel) @as(f32, 0.5) else 0, .color = if (d) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(18), .radius = 12 },
                            .font_weight = if (sel) @as(u16, 600) else 450,
                        });
                        if (b.behavior.interaction.a11y) |*a11y| a11y.selected = sel;
                    }
                }
                ctx.field.page.refresh();
            }
        };
        for (options, 0..) |opt, idx| {
            const sel = std.mem.eql(u8, opt.value, current);
            group.values[idx] = try owned(self.page.bound.scope, opt.value);
            const choice = try self.page.bound.scope.createState(SegChoice, .{ .field = field, .value = group.values[idx], .group = group });
            const c = S.theme.current();
            const btn = try ui.widgets.Button(.{
                .label = try owned(self.page.bound.scope, opt.label),
                .variant = .ghost,
                .disabled = field.disabled,
                .base_style = .{
                    .height = .{ .px = 24 },
                    .padding = .{ .left = 12, .right = 12 },
                    .background = if (sel) (if (dark) ui.Color.WHITE.withAlpha(42) else ui.Color.WHITE.withAlpha(250)) else ui.Color.TRANSPARENT,
                    .text_color = if (sel) c.fg_1 else c.fg_2,
                    .corner_radius = 12,
                    .border_width = if (sel) @as(f32, 0.5) else 0,
                    .border_color = if (dark) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(18),
                    .font_size = 11.5,
                    .font_weight = if (sel) @as(u16, 600) else 450,
                    .flex_shrink = 0,
                },
                .on_click = self.page.cx.on(SegChoice, choice, SegChoice.choose),
            }).mount(self.page.bound.scope, self.page.cx);
            if (opt.test_id) |tid| btn.meta.ownership.meta.test_id = try owned(self.page.bound.scope, tid);
            if (btn.behavior.interaction.a11y) |*a11y| a11y.selected = sel;
            group.buttons[idx] = btn;
            try track.appendChild(self.page.cx.allocator, btn);
        }
        field.control = track;
        try field.row.appendChild(self.page.cx.allocator, track);
        try self.body.appendChild(self.page.cx.allocator, field.root);
        field.refresh();
    }
    pub fn toggle(self: *Section, key: Key, label: []const u8, help: []const u8, enabled: ?Enabled) !void {
        if (!self.matchesField(label, key.key, help)) return;
        try self.addDivider();
        const field = try Field.create(self.page, key, label, help, enabled);
        field.checked = try self.page.bound.scope.createSignal(bool, values.read(self.page.bound.controller.model.value, key.section, key.key).?.boolean);
        const node = try S.glassToggle(self.page.cx, self.page.bound.scope, field.checked.?, field.disabled, label, self.page.cx.on(Field, field, Field.toggle));
        const row_height = 42;
        const pad = @max((row_height - node.style.height.px) / 2, 0);
        field.row.setStyleInline(self.page.cx.allocator, .{ .min_height = row_height, .padding = .{ .top = pad, .bottom = pad } });
        node.meta.ownership.meta.test_id = try stableId(self.page.bound.scope, "settings.field.", key.key);
        field.control = node;
        try field.row.appendChild(self.page.cx.allocator, node);
        try self.body.appendChild(self.page.cx.allocator, field.root);
        field.refresh();
    }
    pub fn select(self: *Section, key: Key, label: []const u8, help: []const u8, options: []const ui.widgets.SelectOption, enabled: ?Enabled) !void {
        if (!self.matchesField(label, key.key, help)) return;
        try self.addDivider();
        const field = try Field.create(self.page, key, label, help, enabled);
        field.selected = try self.page.bound.scope.createSignal(?[]const u8, try owned(self.page.bound.scope, values.read(self.page.bound.controller.model.value, key.section, key.key).?.text));
        const result = try ui.widgets.Select(.{ .options = options, .value = field.selected.?, .width = S.geometry.control_width, .disabled = field.disabled, .on_change = self.page.cx.on(Field, field, Field.select) }).mount(self.page.bound.scope, self.page.cx);
        result.wrapper.style.width = .{ .px = S.geometry.control_width };
        result.wrapper.style.flex_shrink = 0;
        result.trigger.setStyleInline(self.page.cx.allocator, S.fieldControl(undefined));
        if (result.trigger.parent) |trigger_owner| trigger_owner.setStyleInline(self.page.cx.allocator, .{ .width = .fill(), .min_width = 0 });
        result.trigger.meta.ownership.meta.test_id = try stableId(self.page.bound.scope, "settings.field.", key.key);
        result.content_slot.setStyleInline(self.page.cx.allocator, .{ .font_size = 11.5, .font_weight = 400 });
        field.control = result.trigger;
        field.select_result = result;
        if (result.open) |open| try self.page.bound.registerTooltip(open);
        try field.row.appendChild(self.page.cx.allocator, result.wrapper);
        try self.body.appendChild(self.page.cx.allocator, field.root);
        try self.page.bound.scope.createEffect(.{ .field = field }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.field.selected.?.get();
                S.tuneSelect(ctx.field.select_result.?);
            }
        }.run);
        field.refresh();
    }
    pub fn button(self: *Section, label: []const u8, value: []const u8, id: []const u8, action: binding.Action) !void {
        if (!self.matchesField(label, id, "")) return;
        try self.addDivider();
        const row = try plainRow(self.page.cx, label);
        const click = try self.page.bound.scope.allocator.create(ActionClick);
        click.* = .{ .page = self.page, .action = action };
        try self.page.bound.scope.onCleanup(ActionClick, click, ActionClick.cleanup);
        const state = self.page.actionState(action);
        const node = try ui.widgets.Button(.{ .label = try owned(self.page.bound.scope, value), .variant = .secondary, .disabled = self.page.bound.controller.state() == .saving or !state.enabled, .on_click = self.page.cx.on(ActionClick, click, ActionClick.run), .base_style = S.actionControl(false), .hover_style = S.buttonHover() }).mount(self.page.bound.scope, self.page.cx);
        node.meta.ownership.meta.test_id = id;
        try row.appendChild(self.page.cx.allocator, node);
        try self.body.appendChild(self.page.cx.allocator, row);
    }
    pub fn iconAction(self: *Section, label: []const u8, action_label: []const u8, icon: ui.SvgAsset, id: []const u8, action: binding.Action) !void {
        return self.iconActionWithValue(label, null, action_label, icon, id, action);
    }
    pub fn iconActionWithValue(self: *Section, label: []const u8, value: ?[]const u8, action_label: []const u8, icon: ui.SvgAsset, id: []const u8, action: binding.Action) !void {
        if (!self.matchesField(label, id, action_label)) return;
        try self.addDivider();
        const row = try plainRowWithSubtitle(self.page.cx, label, value);
        const click = try self.page.bound.scope.allocator.create(ActionClick);
        click.* = .{ .page = self.page, .action = action };
        try self.page.bound.scope.onCleanup(ActionClick, click, ActionClick.cleanup);
        const state = self.page.actionState(action);
        const node = try ui.widgets.Button(.{ .label = action_label, .icon_asset = icon, .icon_size = @as(f32, 14), .a11y_label = state.reason orelse action_label, .variant = .secondary, .disabled = self.page.bound.controller.state() == .saving or !state.enabled, .on_click = self.page.cx.on(ActionClick, click, ActionClick.run), .base_style = S.actionControl(action == .clear_logs or action == .clear_all), .hover_style = S.buttonHover() }).mount(self.page.bound.scope, self.page.cx);
        node.meta.ownership.meta.test_id = id;
        if (state.reason) |reason| {
            const tip = try @import("../../ui/control_hint.zig").mount(self.page.cx, self.page.bound.scope, node, reason, .{ .id = try stableId(self.page.bound.scope, id, ".tooltip") });
            try row.appendChild(self.page.cx.allocator, tip.wrapper);
        } else try row.appendChild(self.page.cx.allocator, node);
        try self.body.appendChild(self.page.cx.allocator, row);
    }
    pub fn iconActionWithSubtitle(self: *Section, label: []const u8, subtitle: []const u8, action_label: []const u8, icon: ui.SvgAsset, id: []const u8, action: binding.Action) !void {
        return self.iconActionWithValue(label, subtitle, action_label, icon, id, action);
    }
    pub fn directory(self: *Section, key: Key, label: []const u8) !void {
        if (!self.matchesField(label, key.key, "")) return;
        try self.addDivider();
        const row = try plainRow(self.page.cx, label);
        const click = try self.page.bound.scope.allocator.create(DirectoryClick);
        click.* = .{ .page = self.page, .key = key };
        try self.page.bound.scope.onCleanup(DirectoryClick, click, DirectoryClick.cleanup);
        const path = values.read(self.page.bound.controller.model.value, key.section, key.key).?.text;
        const full_path = try owned(self.page.bound.scope, path);
        const open = try self.page.bound.scope.createSignal(bool, false);
        const tip = try ui.widgets.Tooltip(.{ .text = full_path, .open = open, .width = @as(f32, S.geometry.help_width), .wrap = .char, .open_delay_ms = 450 }).mount(self.page.bound.scope, self.page.cx);
        const path_text = try ui.text(self.page.cx, full_path, .{ .font_size = 11.5, .line_height = 1.4, .color = S.secondaryInk(), .text_overflow = .ellipsis, .text_align = .end });
        path_text.setStyleInline(self.page.cx.allocator, .{ .max_width = 240, .min_width = 0, .flex_shrink = 1 });
        path_text.meta.ownership.meta.test_id = "settings.directory.label";
        try tip.trigger.appendChild(self.page.cx.allocator, path_text);
        tip.content.meta.ownership.meta.test_id = "settings.directory.tooltip";
        const right_group = try ui.box(self.page.cx, .{ .direction = .row, .align_items = .center, .gap = 10, .flex_shrink = 0, .min_width = 0 }, .{});
        try right_group.appendChild(self.page.cx.allocator, tip.wrapper);
        var btn_style = S.actionControl(false);
        btn_style.height = .{ .px = 28 };
        btn_style.padding = .{ .left = 14, .right = 14 };
        btn_style.corner_radius = 14;
        const node = try ui.widgets.Button(.{ .label = "选择…", .a11y_label = full_path, .variant = .secondary, .disabled = self.page.bound.controller.state() == .saving, .on_click = self.page.cx.on(DirectoryClick, click, DirectoryClick.run), .base_style = btn_style, .hover_style = S.buttonHover() }).mount(self.page.bound.scope, self.page.cx);
        const focus = try self.page.bound.scope.allocator.create(Help);
        focus.* = .{ .page = self.page, .open = open };
        try self.page.bound.scope.onCleanup(Help, focus, Help.cleanup);
        node.behavior.events.on_focus = .{ .callback = Help.focus, .context = focus };
        node.behavior.events.on_blur = .{ .callback = Help.blur, .context = focus };
        try self.page.bound.registerTooltip(open);
        click.node = node;
        node.meta.ownership.meta.test_id = try stableId(self.page.bound.scope, "settings.field.", key.key);
        try right_group.appendChild(self.page.cx.allocator, node);
        try row.appendChild(self.page.cx.allocator, right_group);
        try self.body.appendChild(self.page.cx.allocator, row);
    }
    pub fn readonly(self: *Section, label: []const u8, value: []const u8) !void {
        if (!self.matchesField(label, "", "")) return;
        try self.addDivider();
        const row = try plainRow(self.page.cx, label);
        row.children.items[0].setStyleInline(self.page.cx.allocator, .{
            .width = .{ .fit = .{} },
            .flex = 0,
            .flex_shrink = 0,
        });
        var style = S.value(undefined);
        const is_path = std.mem.startsWith(u8, value, "/") or std.mem.startsWith(u8, value, "~/");
        if (is_path) {
            const full_value = try owned(self.page.bound.scope, value);
            const home = @import("../../platform/account.zig").home(self.page.bound.scope.allocator) catch null;
            defer if (home) |h| self.page.bound.scope.allocator.free(h);
            const abbreviated = try abbreviateHomePath(self.page.bound.scope.allocator, value, home);
            defer self.page.bound.scope.allocator.free(abbreviated);
            const display_value = try owned(self.page.bound.scope, abbreviated);
            style.font_size = 11;
            style.line_height = 17.0 / 11.0;
            style.use_monospace_font = true;
            style.wrap = .none;
            style.text_overflow = .ellipsis;
            style.text_align = .end;
            const text = try ui.text(self.page.cx, display_value, style);
            text.setStyleInline(self.page.cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0, .overflow_hidden = true });
            const tip = try ui.widgets.Tooltip(.{ .text = full_value, .width = @as(f32, S.geometry.help_width), .wrap = .char, .open_delay_ms = 450, .background = S.theme.current().overlay, .text_color = S.theme.current().fg_1 }).mount(self.page.bound.scope, self.page.cx);
            tip.wrapper.setStyleInline(self.page.cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0 });
            tip.trigger.setStyleInline(self.page.cx.allocator, .{ .width = .fill(), .min_width = 0, .direction = .row, .align_items = .center });
            tip.trigger.setFocusable(true);
            tip.trigger.behavior.interaction.a11y = .{ .label = full_value };
            const focus = try self.page.bound.scope.createState(HintFocus, .{ .cx = self.page.cx, .open = tip.open.? });
            tip.trigger.behavior.events.on_focus = .{ .callback = HintFocus.focus, .context = focus };
            tip.trigger.behavior.events.on_blur = .{ .callback = HintFocus.blur, .context = focus };
            try self.page.bound.registerTooltip(tip.open.?);
            const path_id = try stableId(self.page.bound.scope, "settings.path.", label);
            tip.trigger.meta.ownership.meta.test_id = path_id;
            tip.content.meta.ownership.meta.test_id = try stableId(self.page.bound.scope, path_id, ".tooltip");
            try tip.trigger.appendChild(self.page.cx.allocator, text);
            try row.appendChild(self.page.cx.allocator, tip.wrapper);
        } else {
            style.wrap = .word;
            style.text_overflow = .clip;
            style.text_align = .end;
            const text = try ui.text(self.page.cx, try owned(self.page.bound.scope, value), style);
            text.setStyleInline(self.page.cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0 });
            try row.appendChild(self.page.cx.allocator, text);
        }
        try self.body.appendChild(self.page.cx.allocator, row);
    }
};

/// Abbreviate a path under `home` to `~/...` (or `~`) for compact display,
/// keeping paths outside `home` untouched. Callers retain the full path for
/// tooltips and accessibility labels.
pub fn abbreviateHomePath(allocator: std.mem.Allocator, value: []const u8, home: ?[]const u8) ![]u8 {
    if (home) |raw_home| {
        const clean_home = std.mem.trimEnd(u8, raw_home, "/");
        if (clean_home.len > 1 and std.mem.startsWith(u8, value, clean_home)) {
            if (value.len == clean_home.len) return allocator.dupe(u8, "~");
            if (value[clean_home.len] == '/') {
                return std.fmt.allocPrint(allocator, "~{s}", .{value[clean_home.len..]});
            }
        }
    }
    return allocator.dupe(u8, value);
}

fn plainRow(cx: *ui.Cx, label: []const u8) !*ui.Node {
    return plainRowWithSubtitle(cx, label, null);
}

fn plainRowWithSubtitle(cx: *ui.Cx, label: []const u8, subtitle: ?[]const u8) !*ui.Node {
    const row = try ui.boxStyled(cx, S.fieldRow, .{});
    const labels = try ui.boxStyled(cx, S.fieldLabel, .{});
    labels.style.gap = 2;
    try labels.appendChild(cx.allocator, try ui.textStyled(cx, S.label, label));
    if (subtitle) |sub| if (sub.len != 0) {
        const sub_node = try ui.textStyled(cx, S.note, sub);
        sub_node.style.width = .fill();
        try labels.appendChild(cx.allocator, sub_node);
    };
    try row.appendChild(cx.allocator, labels);
    return row;
}

const Field = struct {
    page: *Page,
    key: Key,
    root: *ui.Node,
    row: *ui.Node,
    error_label: *ui.Node,
    disabled: *ui.Signal(bool),
    enabled: ?Enabled,
    compact_width: bool = false,
    segmented: bool = false,
    control: ?*ui.Node = null,
    input_result: ?ui.widgets.input.InputResult = null,
    text: ?*ui.Signal([]const u8) = null,
    checked: ?*ui.Signal(bool) = null,
    selected: ?*ui.Signal(?[]const u8) = null,
    select_result: ?ui.widgets.SelectResult = null,
    fn create(page: *Page, key: Key, label: []const u8, help: []const u8, enabled: ?Enabled) !*Field {
        const self = try page.bound.scope.allocator.create(Field);
        self.* = .{ .page = page, .key = key, .enabled = enabled, .disabled = try page.bound.scope.createSignal(bool, false), .root = try ui.boxStyled(page.cx, S.column, .{}), .row = try ui.boxStyled(page.cx, S.fieldRow, .{}), .error_label = try ui.textStyled(page.cx, S.errorNote, "") };
        try page.bound.scope.onCleanup(Field, self, Field.cleanup);
        self.root.style.gap = 1;
        self.root.meta.ownership.meta.test_id = try stableId(page.bound.scope, "settings.row.", key.key);
        self.error_label.meta.ownership.meta.test_id = try stableId(page.bound.scope, "settings.error.", key.key);
        if (help.len != 0) self.row.setStyleInline(page.cx.allocator, .{ .min_height = 54, .padding = .{ .top = 9, .bottom = 9 } });
        const labels = try ui.boxStyled(page.cx, S.fieldLabel, .{});
        labels.style.gap = 2;
        try labels.appendChild(page.cx.allocator, try ui.textStyled(page.cx, S.label, label));
        if (help.len != 0) {
            var note_style = S.note(undefined);
            note_style.wrap = .word;
            const detail = try ui.text(page.cx, try owned(page.bound.scope, help), note_style);
            detail.style.width = .fill();
            detail.setStyleInline(page.cx.allocator, .{ .max_width = 400 });
            detail.meta.ownership.meta.test_id = try stableId(page.bound.scope, "settings.help.content.", key.key);
            try labels.appendChild(page.cx.allocator, detail);
        }
        try self.row.appendChild(page.cx.allocator, labels);
        try self.root.appendChild(page.cx.allocator, self.row);
        try self.root.appendChild(page.cx.allocator, self.error_label);
        try page.fields.append(page.bound.scope.allocator, self);
        return self;
    }
    fn cleanup(self: *Field) void {
        self.page.bound.scope.allocator.destroy(self);
    }
    fn refresh(self: *Field) void {
        const controller = self.page.bound.controller;
        const unavailable = controller.state() == .saving or if (self.enabled) |enabled| !enabled(controller.model.value) else false;
        self.disabled.set(unavailable);
        const problem = controller.fieldProblem(schema.find(self.key.section, self.key.key).?);
        self.error_label.setDisplay(if (problem != null) .flex else .none);
        self.error_label.setTextContent(self.page.cx.allocator, if (problem) |err| problemText(self.key, err) else "") catch {};
        if (self.input_result) |input| {
            S.theme.paintSettingsInputValidation(input, problem != null);
        }
    }
    fn edit(self: *Field, text: []const u8) void {
        if (self.disabled.peek()) return;
        self.page.bound.controller.editRaw(self.key.section, self.key.key, text) catch {};
        self.page.refresh();
    }
    fn submit(self: *Field, text: []const u8) void {
        if (self.input_result.?.state.imeIsComposing()) return;
        self.edit(text);
    }
    fn toggle(self: *Field, checked: bool) void {
        if (self.disabled.peek()) return;
        if (self.page.bound.hooks.edit) |edit_hook| edit_hook(self.page.bound.hooks.context, self.key, .{ .boolean = checked }) else self.page.bound.controller.editKey(self.key.section, self.key.key, .{ .boolean = checked }) catch {};
        self.page.refresh();
    }
    fn select(self: *Field, selected: ?[]const u8) void {
        if (self.disabled.peek()) return;
        const text = selected orelse return;
        if (std.mem.eql(u8, text, "__custom")) {
            self.selected.?.set(owned(self.page.bound.scope, values.read(self.page.bound.controller.model.value, self.key.section, self.key.key).?.text) catch return);
            self.page.bound.hooks.request_edit(self.page.bound.hooks.context, self.key, self.control.?);
            return;
        }
        self.page.bound.controller.editKey(self.key.section, self.key.key, .{ .text = text }) catch {};
        self.page.refresh();
    }
    fn escape(self: *Field) void {
        const current = values.read(self.page.bound.controller.model.value, self.key.section, self.key.key) orelse return;
        var buffer: [512]u8 = undefined;
        const text = valueText(self.page.bound.controller.model.value, self.key, &buffer) catch return;
        self.page.bound.controller.editKey(self.key.section, self.key.key, if (std.mem.eql(u8, self.key.key, "reconnect_backoff")) .{ .text = text } else current) catch return;
        self.text.?.set(text);
        self.page.refresh();
    }
    fn escapeFromHost(raw: *anyopaque) void {
        const self: *Field = @ptrCast(@alignCast(raw));
        self.escape();
    }
    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Field = @ptrCast(@alignCast(raw orelse return .ignored));
        if (event != .key_down or self.input_result.?.state.imeIsComposing()) return .ignored;
        if (event.key_down.key == .escape) {
            self.escape();
            return .stop;
        }
        return .ignored;
    }
};

pub fn valueText(value: config.Config, key: Key, buffer: []u8) ![]const u8 {
    if (std.mem.eql(u8, key.section, "ssh") and std.mem.eql(u8, key.key, "reconnect_backoff")) {
        const sequence = value.ssh.reconnect_backoff;
        return std.fmt.bufPrint(buffer, "{d}, {d}, {d}, {d}, {d}", .{ sequence[0], sequence[1], sequence[2], sequence[3], sequence[4] });
    }
    return switch (values.read(value, key.section, key.key) orelse return error.UnknownKey) {
        .text => |text| text,
        .unsigned => |number| std.fmt.bufPrint(buffer, "{d}", .{number}),
        .decimal => |number| std.fmt.bufPrint(buffer, "{d}", .{number}),
        .boolean => error.InvalidType,
    };
}
fn problemText(key: Key, problem: anyerror) []const u8 {
    if (problem == error.TransferWindowBudgetExceeded) return std.fmt.comptimePrint("单任务窗口超过 {d} MiB，请减小分块大小或窗口分块数", .{window_policy.max_job_window_bytes / (1024 * 1024)});
    if (problem == error.TransferGlobalWindowBudgetExceeded) return std.fmt.comptimePrint("并发窗口总量超过 {d} MiB，请减小分块大小、窗口分块数或并发任务数", .{window_policy.max_global_window_bytes / (1024 * 1024)});
    if (problem == error.TransferWindowOverflow) return "传输窗口总量溢出，请减小分块大小、窗口分块数或并发任务数";
    if (std.mem.eql(u8, key.key, "reconnect_backoff")) return "请输入 5 个 0–255 整数，例如 [1,2,4,8,16]";
    if (std.mem.eql(u8, key.key, "reconnect_max")) return "请输入 0–5 的整数";
    if (std.mem.eql(u8, key.key, "quiet_hours")) return "请输入有效时段，例如 22:00-08:00";
    if (std.mem.eql(u8, key.key, "shared_pacing_kbps")) return "请输入 0–4294967295 的整数";
    if (std.mem.eql(u8, key.key, "window_chunks") or std.mem.eql(u8, key.key, "max_tasks")) return "请输入 1–255 的整数";
    if (std.mem.eql(u8, key.key, "term")) return "终端类型不能为空";
    return "请输入 1–65535 的整数";
}
const Help = struct {
    page: *Page,
    open: *ui.Signal(bool),
    fn cleanup(self: *Help) void {
        self.page.bound.scope.allocator.destroy(self);
    }
    fn focus(raw: *anyopaque) void {
        const self: *Help = @ptrCast(@alignCast(raw));
        if (@import("../../ui/control_hint.zig").keyboardFocusOpens(self.page.cx)) self.open.set(true);
    }
    fn blur(raw: *anyopaque) void {
        const self: *Help = @ptrCast(@alignCast(raw));
        self.open.set(false);
    }
};
fn helpButton(page: *Page, key: Key, text: []const u8) !*ui.Node {
    return inlineHint(page.cx, page.bound, try stableId(page.bound.scope, "settings.help.", key.key), text, ui.icons.circle_help, S.theme.current().fg_2);
}

/// Shared explanatory/state marker for all settings pages. Full text stays
/// available on hover, focus and click; Escape is handled by the settings host.
pub fn inlineHint(cx: *ui.Cx, bound: *binding.Binding, id: []const u8, text: []const u8, asset: ui.SvgAsset, color: ui.Color) !*ui.Node {
    const open = try bound.scope.createSignal(bool, false);
    const tip = try ui.widgets.Tooltip(.{ .text = try owned(bound.scope, text), .open = open, .width = @as(f32, S.geometry.help_width), .wrap = .word, .position = .top, .open_delay_ms = 450, .background = S.theme.current().overlay, .text_color = S.theme.current().fg_1, .font_size = 11 }).mount(bound.scope, cx);
    tip.content.meta.ownership.meta.test_id = try stableId(bound.scope, id, ".tooltip");
    const state = try bound.scope.createState(HintFocus, .{ .cx = cx, .open = open });
    var style = S.fieldHelpButton();
    style.width = .{ .px = 20 };
    style.height = .{ .px = 20 };
    style.text_color = color;
    const node = try ui.widgets.Button(.{ .icon_asset = asset, .icon_only = true, .icon_size = @as(f32, 14), .a11y_label = try owned(bound.scope, text), .variant = .ghost, .disabled = bound.controller.state() == .saving, .base_style = style, .hover_style = S.buttonHover(), .on_click = cx.on(HintFocus, state, HintFocus.show) }).mount(bound.scope, cx);
    node.meta.ownership.meta.test_id = id;
    node.behavior.events.on_focus = .{ .callback = HintFocus.focus, .context = state };
    node.behavior.events.on_blur = .{ .callback = HintFocus.blur, .context = state };
    try bound.registerTooltip(open);
    try tip.trigger.appendChild(cx.allocator, node);
    return tip.wrapper;
}
const HintFocus = struct {
    cx: *ui.Cx,
    open: *ui.Signal(bool),
    fn show(self: *@This()) void {
        self.open.set(true);
    }
    fn focus(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (@import("../../ui/control_hint.zig").keyboardFocusOpens(self.cx)) self.open.set(true);
    }
    fn blur(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.open.set(false);
    }
};
const ActionClick = struct {
    page: *Page,
    action: binding.Action,
    fn cleanup(self: *ActionClick) void {
        self.page.bound.scope.allocator.destroy(self);
    }
    fn run(self: *ActionClick) void {
        if (self.page.bound.controller.state() == .saving or !self.page.actionState(self.action).enabled) return;
        self.page.bound.hooks.action(self.page.bound.hooks.context, self.action);
    }
};
const DirectoryClick = struct {
    page: *Page,
    key: Key,
    node: *ui.Node = undefined,
    fn cleanup(self: *DirectoryClick) void {
        self.page.bound.scope.allocator.destroy(self);
    }
    fn run(self: *DirectoryClick) void {
        if (self.page.bound.controller.state() == .saving) return;
        self.page.bound.hooks.request_edit(self.page.bound.hooks.context, self.key, self.node);
    }
};
