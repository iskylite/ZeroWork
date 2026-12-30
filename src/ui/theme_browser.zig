//! Search and filter controls shared by the status popover and Settings.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const shell = @import("shell_styles.zig");
const search_glass = @import("search_glass.zig");
const themes = @import("../config/theme_registry.zig");

pub const Group = enum {
    all,
    favorites,
    imported,
    zerowork,
    rex,
    classic,

    fn source(self: Group) themes.Filter {
        return switch (self) {
            .favorites => .favorites,
            .imported => .imported,
            else => .all,
        };
    }

    fn category(self: Group) ?themes.Category {
        return switch (self) {
            .zerowork => .zerowork,
            .rex => .rex,
            .classic => .classic,
            else => null,
        };
    }
};

pub const Filter = struct {
    group: Group = .all,
    appearance: ?themes.Appearance = null,

    pub fn load(library: *const themes.LibraryState) Filter {
        return .{ .appearance = library.appearance, .group = switch (library.filter) {
            .favorites => .favorites,
            .imported => .imported,
            .all => if (library.category) |category| switch (category) {
                .zerowork => .zerowork,
                .rex => .rex,
                .classic => .classic,
                .imported => .imported,
            } else .all,
        } };
    }

    pub fn store(self: Filter, library: *themes.LibraryState) void {
        library.filter = self.group.source();
        library.category = self.group.category();
        library.appearance = self.appearance;
    }

    pub fn matches(self: Filter, record: themes.Record, query: []const u8) bool {
        if (self.appearance) |appearance| if (record.appearance() != appearance) return false;
        if (self.group.category()) |category| if (record.category() != category) return false;
        return themes.Registry.matches(record, self.group.source(), std.mem.trim(u8, query, " \r\n\t"));
    }
};

pub fn appearanceLabel(appearance: themes.Appearance) []const u8 {
    return switch (appearance) {
        .dark => "深色",
        .light => "浅色",
    };
}

pub fn swatches(record: *const themes.Record) [6]ui.Color {
    const t = record.theme;
    const values = [_]u32{ t.bg, t.fg, t.cursor, t.ansi[1], t.ansi[2], t.ansi[4] };
    var colors: [values.len]ui.Color = undefined;
    for (values, &colors) |value, *color| {
        color.* = ui.Color.rgba(@truncate(value >> 24), @truncate(value >> 16), @truncate(value >> 8), @truncate(value));
    }
    return colors;
}

const group_labels = [_][]const u8{ "全部", "收藏", "已导入", "ZeroWork", "Rex", "经典" };
const tones = [_]?themes.Appearance{ null, .dark, .light };
const tone_keys = [_][]const u8{ "all", "dark", "light" };
pub const search_height: f32 = 30;
pub const filter_height: f32 = 26;
pub const chip_height: f32 = filter_height - 4;
pub const gap: f32 = 6;
pub const fixed_height: f32 = search_height + filter_height + gap;

pub fn segmentTrack() ui.BoxStyle {
    return .{
        .background = search_glass.readableCoat(theme.states().control, 96),
        .border = .{ .radius = filter_height / 2, .width = theme.glassRimWidth(), .color = theme.glassRim() },
    };
}

pub fn paintSegment(node: *ui.Node, allocator: std.mem.Allocator, selected: bool) void {
    const fill = if (selected) search_glass.readableCoat(theme.popupSelection(), 225) else ui.Color.TRANSPARENT;
    const rim = if (selected) theme.glassRim() else ui.Color.TRANSPARENT;
    const width = if (selected) theme.glassRimWidth() else 0;
    const radius = if (node.style.height == .px) node.style.height.px / 2 else filter_height / 2;
    if (node.style.effectiveRadius() != radius or node.style.border.width != width or !ui.Color.eql(node.style.border.color, rim)) {
        node.setStyleInline(allocator, .{ .border = .{ .width = width, .radius = radius, .color = rim }, .corner_radius = radius });
    }
    if (!ui.Color.eql(node.getBackground(), fill)) node.setBackground(fill);
    shell.applyGlass(allocator, node, null);
    const shadow: ui.Shadow = if (selected and theme.windowActive() and !search_glass.matte())
        .{ .blur = 3.5, .offset_y = 1.5, .color = theme.current().shadow }
    else
        .{ .color = ui.Color.TRANSPARENT };
    if (!std.meta.eql(node.style.shadow() orelse ui.Shadow{ .color = ui.Color.TRANSPARENT }, shadow)) {
        node.setStyleInline(allocator, .{ .shadow = shadow });
    }
}

pub const Controls = struct {
    scope: *ui.Scope,
    root: *ui.Node,
    input: ui.widgets.input.InputResult = undefined,
    filter: Filter,
    on_filter: ui.Handler(Filter),
    choices: [group_labels.len + tones.len]Chip = undefined,
    tracks: [2]*ui.Node = undefined,

    pub fn mount(
        cx: *ui.Cx,
        scope: *ui.Scope,
        comptime prefix: []const u8,
        query: []const u8,
        filter: Filter,
        on_filter: ui.Handler(Filter),
        on_query: ui.Handler([]const u8),
    ) !*Controls {
        const root = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = gap, .flex_shrink = 0, .min_width = 0 }, .{});
        const self = try scope.createState(Controls, .{ .scope = scope, .root = root, .filter = filter, .on_filter = on_filter });
        const search_row = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = search_height }, .direction = .row, .align_items = .center, .gap = gap, .flex_shrink = 0, .min_width = 0 }, .{});
        self.input = try ui.widgets.Input(.{ .value = query, .placeholder = "搜索主题", .append_icon_asset = ui.icons.search, .size = .sm, .on_change = on_query }).mountResult(scope, cx);
        self.input.node.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0 });
        self.input.input_container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = search_height }, .min_width = 0 });
        self.input.input_container.meta.ownership.meta.test_id = prefix ++ ".search";
        search_glass.bindInput(self.input);
        try search_row.appendChild(cx.allocator, self.input.node);
        const tone_track = try ui.box(cx, .{ .height = .{ .px = filter_height }, .direction = .row, .align_items = .center, .padding = ui.Padding.all(2), .gap = 2, .flex_shrink = 0 }, .{});
        inline for (tones, tone_keys, 0..) |appearance, key, i| {
            const label = if (appearance) |tone| appearanceLabel(tone) else "不限明暗";
            try self.mountChip(cx, tone_track, i, .{ .appearance = appearance }, label, prefix ++ ".appearance." ++ key);
        }
        try search_row.appendChild(cx.allocator, tone_track);
        try root.appendChild(cx.allocator, search_row);
        const groups = try ui.box(cx, .{ .width = .{ .fit = .{} }, .direction = .row, .align_items = .center, .flex_wrap = .wrap, .padding = ui.Padding.all(2), .gap = 2, .flex_shrink = 0, .min_width = 0 }, .{});
        inline for (std.enums.values(Group), group_labels, tones.len..) |group, label, i| {
            try self.mountChip(cx, groups, i, .{ .group = group }, label, prefix ++ ".filter." ++ @tagName(group));
        }
        try root.appendChild(cx.allocator, groups);
        self.tracks = .{ tone_track, groups };
        try scope.createEffect(.{
            .controls = self,
            .theme = try cx.themeSignal(scope),
            .preferences = try cx.a11yPreferencesSignal(scope),
        }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.theme.get();
                _ = ctx.preferences.get();
                ctx.controls.paint();
            }
        }.run);
        return self;
    }

    pub fn paint(self: *Controls) void {
        const track = segmentTrack();
        for (self.tracks) |node| {
            if (!ui.Color.eql(node.getBackground(), track.background.?)) node.setBackground(track.background.?);
            if (!std.meta.eql(node.style.border, track.border.?)) node.setStyleInline(self.scope.allocator, .{ .border = track.border });
        }
        for (&self.choices) |*chip| {
            const selected = switch (chip.choice) {
                .group => |group| self.filter.group == group,
                .appearance => |appearance| self.filter.appearance == appearance,
            };
            if (chip.base_signal) |sig| sig.set(chipStyle(selected));
            if (chip.hover_signal) |sig| sig.set(.{ .background = if (selected) theme.states().selected_hover else theme.states().hover });
            shell.applyGlass(self.scope.allocator, chip.button, null);
            const shadow: ui.Shadow = if (selected and theme.windowActive() and !search_glass.matte())
                .{ .blur = 3.5, .offset_y = 1.5, .color = theme.current().shadow }
            else
                .{ .color = ui.Color.TRANSPARENT };
            if (!std.meta.eql(chip.button.style.shadow() orelse ui.Shadow{ .color = ui.Color.TRANSPARENT }, shadow)) {
                chip.button.setStyleInline(self.scope.allocator, .{ .shadow = shadow });
            }
            if (chip.button.behavior.interaction.a11y) |*access| {
                access.selected = selected;
                access.pressed = selected;
            }
        }
    }

    fn chipStyle(selected: bool) ui.BoxStyle {
        return .{
            .height = .{ .px = chip_height },
            .padding = .{ .left = 7, .right = 7 },
            .flex_shrink = 0,
            .background = if (selected) search_glass.readableCoat(theme.popupSelection(), 225) else ui.Color.TRANSPARENT,
            .corner_radius = chip_height / 2,
            .border_width = if (selected) theme.glassRimWidth() else 0,
            .border_color = if (selected) theme.glassRim() else ui.Color.TRANSPARENT,
            .font_size = 10.5,
            .font_weight = if (selected) 600 else 450,
            .text_color = if (selected) theme.current().fg_1 else theme.current().fg_2,
        };
    }

    fn mountChip(self: *Controls, cx: *ui.Cx, parent: *ui.Node, index: usize, choice: Chip.Choice, label: []const u8, test_id: []const u8) !void {
        const chip = &self.choices[index];
        const selected = switch (choice) {
            .group => |group| self.filter.group == group,
            .appearance => |appearance| self.filter.appearance == appearance,
        };
        const base_signal = try self.scope.createSignal(ui.BoxStyle, chipStyle(selected));
        const hover_signal = try self.scope.createSignal(?ui.BoxStyle, .{ .background = if (selected) theme.states().selected_hover else theme.states().hover });
        chip.* = .{ .controls = self, .choice = choice, .button = undefined, .base_signal = base_signal, .hover_signal = hover_signal };
        chip.button = try ui.widgets.Button(.{
            .label = label,
            .variant = .ghost,
            .base_style = base_signal,
            .hover_style = hover_signal,
            .on_click = cx.on(Chip, chip, Chip.activate),
        }).mount(self.scope, cx);
        chip.button.meta.ownership.meta.test_id = test_id;
        try parent.appendChild(cx.allocator, chip.button);
    }
};

const Chip = struct {
    const Choice = union(enum) { group: Group, appearance: ?themes.Appearance };
    controls: *Controls,
    choice: Choice,
    button: *ui.Node,
    base_signal: ?*ui.Signal(ui.BoxStyle) = null,
    hover_signal: ?*ui.Signal(?ui.BoxStyle) = null,

    fn activate(self: *Chip) void {
        switch (self.choice) {
            .group => |group| self.controls.filter.group = group,
            .appearance => |appearance| self.controls.filter.appearance = appearance,
        }
        self.controls.paint();
        self.controls.on_filter.call(self.controls.filter);
    }
};

test "theme browser combines Rex category, appearance, and case-insensitive name or ID" {
    const a = std.testing.allocator;
    var registry = try themes.Registry.init(a);
    defer registry.deinit();
    const all_rex: Filter = .{ .group = .rex };
    const light_rex: Filter = .{ .group = .rex, .appearance = .light };
    const dark_rex: Filter = .{ .group = .rex, .appearance = .dark };
    var rex_count: usize = 0;
    var light_count: usize = 0;
    var dark_count: usize = 0;
    for (registry.records.items) |record| {
        if (all_rex.matches(record, "")) rex_count += 1;
        if (light_rex.matches(record, "")) light_count += 1;
        if (dark_rex.matches(record, "")) dark_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 41), rex_count);
    try std.testing.expectEqual(@as(usize, 14), light_count);
    try std.testing.expectEqual(@as(usize, 27), dark_count);
    const alpine = registry.get("alpine-milk").?;
    try std.testing.expect(light_rex.matches(alpine.*, " ALPINE-MILK "));
    try std.testing.expect(light_rex.matches(alpine.*, "alpine Milk"));
    try std.testing.expect(!dark_rex.matches(alpine.*, ""));
    try std.testing.expect(!light_rex.matches(registry.get("light").?.*, ""));
    try std.testing.expect(!(@as(Filter, .{ .group = .favorites })).matches(alpine.*, ""));
}
