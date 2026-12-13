const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const Context = @import("../appearance_ui_context.zig").Context;
const themes = @import("../theme_registry.zig");
const values = @import("../settings_values.zig");
const schema = @import("../settings_schema.zig");
const S = @import("appearance_styles.zig");
const controls = @import("settings_controls.zig");
const browser = @import("../../ui/theme_browser.zig");
const terminal_surface = @import("../../ui/terminal_surface.zig");
const terminal_colors = @import("../../ui/terminal_colors.zig");
const appearance_font = @import("../appearance_font.zig");

fn disabled(bound: *binding.Binding) bool {
    return bound.controller.state() == .saving or if (bound.hooks.appearance) |host| host.isBusy() else false;
}
fn changed(bound: *binding.Binding) void {
    bound.refreshFooter();
    bound.hooks.changed(bound.hooks.context);
}
fn owned(scope: *ui.Scope, text: []const u8) ![]const u8 {
    const Text = struct {
        allocator: std.mem.Allocator,
        value: []u8,
        fn release(self: *@This()) void {
            self.allocator.free(self.value);
            self.allocator.destroy(self);
        }
    };
    const holder = try scope.allocator.create(Text);
    errdefer scope.allocator.destroy(holder);
    holder.* = .{ .allocator = scope.allocator, .value = try scope.allocator.dupe(u8, text) };
    errdefer scope.allocator.free(holder.value);
    try scope.onCleanup(Text, holder, Text.release);
    return holder.value;
}
fn id(scope: *ui.Scope, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const text = try std.fmt.allocPrint(scope.allocator, "{s}{s}", .{ prefix, suffix });
    defer scope.allocator.free(text);
    return owned(scope, text);
}
fn icon(cx: *ui.Cx, asset: ui.SvgAsset, color: ui.Color) !*ui.Node {
    return ui.iconTint(cx, asset, color, .{ .width = .{ .px = S.g.icon }, .height = .{ .px = S.g.icon } });
}
fn textFill(node: *ui.Node) void {
    node.style.width = .fill();
    node.style.flex = 1;
}

const Card = struct { root: *ui.Node, body: *ui.Node, header: *ui.Node, heading: *controls.SectionHeading, fold: *Fold };
fn card(cx: *ui.Cx, bound: *binding.Binding, title: []const u8, summary: []const u8, asset: ui.SvgAsset, bit: u6, test_id: []const u8) !Card {
    const fold = try bound.scope.allocator.create(Fold);
    fold.* = .{ .bound = bound, .bit = bit };
    try bound.scope.onCleanup(Fold, fold, Fold.cleanup);
    const expanded = bound.controller.search_query.len != 0 or bound.controller.folded_sections & (@as(u64, 1) << bit) == 0;
    const result = try @import("../settings_accordion.zig").item(.{ .title = title, .expanded = expanded, .variant = .ghost, .on_change = cx.on(Fold, fold, Fold.change) }).mount(bound.scope, cx);
    const heading = try controls.sectionHeader(cx, bound.scope, result, asset, expanded, summary, test_id);
    result.item.meta.ownership.meta.test_id = test_id;
    result.header.meta.ownership.meta.test_id = try id(bound.scope, test_id, ".header");
    if (disabled(bound) or bound.controller.search_query.len != 0) {
        result.header.behavior.events.on_event = null;
        result.header.setFocusable(false);
    }
    result.body.setStyleInline(cx.allocator, S.column(undefined));
    result.body.style.padding = .{ .left = 16, .right = 16, .bottom = 16 };
    result.body.style.gap = 0;
    fold.heading = heading;
    return .{ .root = result.item, .body = result.body, .header = result.header, .heading = heading, .fold = fold };
}
const Fold = struct {
    bound: *binding.Binding,
    bit: u6,
    heading: ?*controls.SectionHeading = null,
    expanded_summary: []const u8 = "",
    collapsed_summary: ?[]const u8 = null,
    fn cleanup(self: *Fold) void {
        self.bound.scope.allocator.destroy(self);
    }
    fn change(self: *Fold, open: bool) void {
        if (disabled(self.bound) or self.bound.controller.search_query.len != 0) return;
        const mask = @as(u64, 1) << self.bit;
        if (open) self.bound.controller.folded_sections &= ~mask else self.bound.controller.folded_sections |= mask;
        if (self.heading) |heading| if (self.collapsed_summary) |summary| {
            heading.summary.setTextContent(self.bound.cx.allocator, if (open) self.expanded_summary else summary) catch {};
        };
        self.bound.cx.requestRedraw();
    }
};

const Click = struct {
    bound: *binding.Binding,
    scope: *ui.Scope,
    kind: Kind,
    text: []const u8 = "",
    key: binding.Key = .{ .section = "ui", .key = "theme" },
    close: ?ui.Handler(void) = null,
    const Kind = enum { open_library, close_library, select_theme, favorite, remove_theme, import_theme, choose_image, remove_image, choice, custom_font, preview_material, return_material, restore_material };
    fn create(scope: *ui.Scope, bound: *binding.Binding, kind: Kind, text: []const u8) !*Click {
        const self = try scope.allocator.create(Click);
        self.* = .{ .bound = bound, .scope = scope, .kind = kind, .text = try owned(scope, text) };
        try scope.onCleanup(Click, self, cleanup);
        return self;
    }
    fn cleanup(self: *Click) void {
        self.scope.allocator.destroy(self);
    }
    fn activate(self: *Click) void {
        const bound = self.bound;
        const c = bound.controller;
        const host = bound.hooks.appearance;
        if (disabled(bound) and self.kind != .close_library and self.kind != .return_material) return;
        if (self.close) |close| close.invoke();
        switch (self.kind) {
            .open_library => {
                c.theme_library.open = true;
                if (host) |h| h.library_dismissed = false;
                changed(bound);
            },
            .close_library => {
                c.theme_library.open = false;
                if (host) |h| h.library_dismissed = true;
                changed(bound);
            },
            .select_theme => {
                const h = host orelse return;
                c.selectTheme(h.registry, self.text) catch return;
                changed(bound);
            },
            .favorite => {
                const h = host orelse return;
                const record = h.registry.get(self.text) orelse return;
                h.send(.{ .favorite = .{ .id = record.id, .registry_revision = h.registry.revision, .enabled = !record.favorite } });
            },
            .remove_theme => {
                const h = host orelse return;
                h.send(.{ .remove_theme = .{ .id = self.text, .registry_revision = h.registry.revision } });
            },
            .import_theme => {
                const h = host orelse return;
                const request = c.requestThemeImport() catch return;
                h.send(.{ .pick_theme = request });
            },
            .choose_image => {
                const h = host orelse return;
                h.send(.{ .pick_background = .{ .draft_id = c.draft_id, .asset_revision = c.background.asset_revision } });
            },
            .remove_image => {
                c.editKey("ui.materials.background", "path", .{ .text = "" }) catch return;
                bound.valuesChanged();
                changed(bound);
            },
            .choice => {
                const next: values.Value = if (std.mem.eql(u8, self.key.section, "ui.materials.background") and std.mem.eql(u8, self.key.key, "interval_minutes")) .{ .unsigned = std.fmt.parseInt(u32, self.text, 10) catch return } else .{ .text = self.text };
                c.editKey(self.key.section, self.key.key, next) catch return;
                if (host) |h| if (std.mem.eql(u8, self.key.section, "ui") and (std.mem.eql(u8, self.key.key, "font_family") or std.mem.eql(u8, self.key.key, "font_weight"))) h.send(.validate_font);
                bound.valuesChanged();
                changed(bound);
            },
            .custom_font => {
                const h = host orelse return;
                h.custom_font_edit = true;
                h.focus_custom_font = true;
                changed(bound);
            },
            .preview_material => if (host) |h| h.send(.{ .preview_material = true }),
            .return_material => if (host) |h| h.send(.{ .preview_material = false }),
            .restore_material => if (host) |h| h.send(.restore_materials),
        }
    }
};
fn iconButton(cx: *ui.Cx, scope: *ui.Scope, bound: *binding.Binding, kind: Click.Kind, stable_id: []const u8, asset: ui.SvgAsset, label: []const u8, test_id: []const u8, size: f32, is_disabled: bool) !*ui.Node {
    const click = try Click.create(scope, bound, kind, stable_id);
    const tip = try ui.widgets.Tooltip(.{ .text = label, .open_delay_ms = 450 }).mount(scope, cx);
    const favorite = if (kind == .favorite) if (bound.hooks.appearance) |h| if (h.registry.get(stable_id)) |record| record.favorite else false else false else false;
    var button_style = S.plainButton(size, size, favorite);
    if (kind == .remove_image) button_style.background = S.theme.current().well;
    const button = try ui.widgets.Button(.{ .a11y_label = label, .icon_only = true, .icon_asset = asset, .icon_size = @as(f32, 16), .icon_tint = if (favorite) S.theme.current().accent_ink else S.theme.current().fg_2, .variant = .ghost, .disabled = is_disabled, .on_click = cx.on(Click, click, Click.activate), .base_style = button_style, .hover_style = S.base.buttonHover() }).mount(scope, cx);
    button.meta.ownership.meta.test_id = test_id;
    try tip.trigger.appendChild(cx.allocator, button);
    return tip.wrapper;
}
fn textActionStyle(danger: bool, is_disabled: bool) ui.BoxStyle {
    return .{ .height = .{ .px = 28 }, .padding = .{ .left = 12, .right = 12 }, .background = S.theme.current().well, .font_size = 11, .font_weight = 400, .text_color = if (is_disabled) S.theme.current().fg_3 else if (danger) S.theme.current().danger_ink else S.theme.current().fg_1, .border = .{ .width = 0, .radius = 8 }, .opacity = 1 };
}
fn previewActionStyle(danger: bool, is_disabled: bool) ui.BoxStyle {
    var style = textActionStyle(danger, is_disabled);
    style.height = .{ .px = 26 };
    style.background = S.theme.current().overlay;
    return style;
}
fn textActionWithStyle(cx: *ui.Cx, bound: *binding.Binding, kind: Click.Kind, stable_id: []const u8, label: []const u8, tooltip: []const u8, test_id: []const u8, danger: bool, is_disabled: bool, comptime style_fn: fn (bool, bool) ui.BoxStyle) !*ui.Node {
    const action = try Click.create(bound.scope, bound, kind, stable_id);
    const button = try ui.widgets.Button(.{ .label = label, .variant = .secondary, .disabled = is_disabled, .on_click = cx.on(Click, action, Click.activate), .base_style = try S.theme.paintSignal(ui.BoxStyle, cx, bound.scope, style_fn, .{ danger, is_disabled }) }).mount(bound.scope, cx);
    button.meta.ownership.meta.test_id = test_id;
    if (is_disabled) button.setStyleInline(cx.allocator, .{ .opacity = 1 });
    button.addBeforeRender(explanationOpacity);
    if (tooltip.len == 0 or std.mem.eql(u8, label, tooltip)) return button;
    const tip = try ui.widgets.Tooltip(.{ .text = tooltip, .open_delay_ms = 450 }).mount(bound.scope, cx);
    try tip.trigger.appendChild(cx.allocator, button);
    return tip.wrapper;
}
fn textAction(cx: *ui.Cx, bound: *binding.Binding, kind: Click.Kind, stable_id: []const u8, label: []const u8, tooltip: []const u8, test_id: []const u8, danger: bool, is_disabled: bool) !*ui.Node {
    return textActionWithStyle(cx, bound, kind, stable_id, label, tooltip, test_id, danger, is_disabled, textActionStyle);
}
fn thumbnail(cx: *ui.Cx, record: *const themes.Record) !*ui.Node {
    const root = try ui.box(cx, S.thumbnail(rgba(record.theme.bg)), .{});
    for (browser.swatches(record)) |color| try root.appendChild(cx.allocator, try ui.box(cx, .{ .width = .{ .px = 4 }, .height = .{ .px = 16 }, .background = color, .border = .{ .radius = 1 }, .flex_shrink = 0 }, .{}));
    return root;
}
fn rgba(value: u32) ui.Color {
    return ui.Color.rgba(@intCast(value >> 24), @intCast((value >> 16) & 255), @intCast((value >> 8) & 255), @intCast(value & 255));
}

/// 外观主题：应用图标、主题与背景。
pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const root = try ui.boxStyled(cx, S.base.sectionColumn, .{});
    root.meta.ownership.meta.test_id = "settings.appearance";
    const query = bound.controller.search_query;
    if (query.len == 0 or binding.matches(query, surface_preferences_terms)) try root.appendChild(cx.allocator, try surfacePreferences(cx, bound));
    if (query.len == 0 or binding.matches(query, "应用图标 透明背景 黑底 白底 Dock icon_background")) try root.appendChild(cx.allocator, try appIconSection(cx, bound));
    if (query.len == 0 or binding.matches(query, "外观 主题 theme 主题库")) try root.appendChild(cx.allocator, try themeSection(cx, bound));
    if (query.len == 0 or binding.matches(query, "背景 图片 目录 轮播 顺序 随机 间隔 source order interval_minutes 材质 模糊 透明度 fit 对齐 blur_px background enabled path alignment_x alignment_y transparency")) try root.appendChild(cx.allocator, try materialSection(cx, bound));
    if (root.children.items.len == 0) try root.appendChild(cx.allocator, try ui.textStyled(cx, S.note, "没有匹配的设置"));
    return root;
}

/// 终端配置：字体与排版、终端与工作区。
pub fn mountTerminalContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const root = try ui.boxStyled(cx, S.base.sectionColumn, .{});
    root.meta.ownership.meta.test_id = "settings.terminal";
    const query = bound.controller.search_query;
    if (query.len == 0 or binding.matches(query, "字体 字号 行高 光标 font cursor font_family font_size font_weight line_height cursor_style 字体平滑 线性抗锯齿校正 字距 字体连字 增强文本对比度 强制主题色板 Display P3 广色域 终端字体与全局同步 font_sync_terminal font_smoothing text_linear_correction letter_spacing font_ligatures minimum_contrast force_theme_palette use_display_p3")) try root.appendChild(cx.allocator, try fontSection(cx, bound));
    if (query.len == 0 or binding.matches(query, "终端 工作区 最大显示行数 回滚 scrollback_limit 时间戳 侧栏 高亮 补全 timestamp_gutter sidebar_collapsed input_line_highlight command_info 命令信息 AI 返回码 耗时 completion enabled 内边距填充 复制闪光 平滑滚动 padding_fill copy_pulse smooth_scroll")) try root.appendChild(cx.allocator, try aidsSection(cx, bound));
    if (root.children.items.len == 0) try root.appendChild(cx.allocator, try ui.textStyled(cx, S.note, "没有匹配的设置"));
    return root;
}

fn themeSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const host = bound.hooks.appearance;
    const c = bound.controller;
    const record = if (host) |h| h.registry.get(c.model.value.ui.theme) else null;
    const selected_name = if (record) |r| r.theme.name else c.model.value.ui.theme;
    const description = "选择应用与终端配色方案";
    const section = try card(cx, bound, "主题", description, ui.icons.palette, 0, "settings.appearance.themes");
    section.fold.expanded_summary = description;
    section.fold.collapsed_summary = try owned(bound.scope, selected_name);
    if (!section.header.behavior.interaction.a11y.?.expanded.?) try section.heading.summary.setTextContent(cx.allocator, selected_name);
    const row = try ui.boxStyled(cx, S.materialRow, .{});
    row.setStyleInline(cx.allocator, .{ .height = .{ .px = 38 }, .min_height = 38, .padding = .{ .top = 2, .bottom = 8 } });
    row.style.gap = 8;
    row.meta.ownership.meta.test_id = "settings.theme.current";
    var count_buffer: [64]u8 = undefined;
    const name = try ui.textStyled(cx, S.note, if (host) |h| try std.fmt.bufPrint(&count_buffer, "{d} 个主题 · 左右滚动浏览", .{h.registry.counts().all}) else selected_name);
    textFill(name);
    try row.appendChild(cx.allocator, name);
    if (!std.mem.eql(u8, c.model.value.ui.theme, c.original.value.ui.theme)) try row.appendChild(cx.allocator, try previewBadge(cx, "预览中"));
    var remove_reason: []const u8 = "删除当前主题";
    const protected = blk: {
        const h = host orelse break :blk true;
        h.registry.checkRemove(c.model.value.ui.theme, h.registry.revision, .{ .saved = h.runtime.value.ui.theme, .draft = c.model.value.ui.theme }) catch |err| {
            remove_reason = themeProblem(err);
            break :blk true;
        };
        break :blk false;
    };
    const current_builtin = if (record) |current_record| current_record.source_kind == .builtin else false;
    try row.appendChild(cx.allocator, try textAction(cx, bound, .remove_theme, c.model.value.ui.theme, if (current_builtin) "内置主题不可删除" else "删除当前主题", remove_reason, "settings.theme.remove.current", !current_builtin, protected or disabled(bound)));
    try row.appendChild(cx.allocator, try textAction(cx, bound, .import_theme, "", "导入 .itermcolors", "仅支持 iTerm2 .itermcolors 主题文件", "settings.theme.import", false, host == null or disabled(bound)));
    if (host) |h| try section.body.appendChild(cx.allocator, try themeStrip(cx, bound, h));
    try section.body.appendChild(cx.allocator, row);
    if (record) |selected| try section.body.appendChild(cx.allocator, try terminalPalette(cx, selected));
    if (c.theme_library.problem) |problem| try section.body.appendChild(cx.allocator, try notice(cx, themeProblem(problem), true));
    return section.root;
}

fn terminalPalette(cx: *ui.Cx, record: *const themes.Record) !*ui.Node {
    const root = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 6, .padding = ui.Padding.all(8), .background = S.theme.current().well, .border = .{ .radius = 8 }, .flex_shrink = 0 }, .{});
    root.meta.ownership.meta.test_id = "settings.theme.ansi";
    try root.appendChild(cx.allocator, try ui.text(cx, "终端配色 · ANSI 16", .{ .font_size = 10.5, .font_weight = 500, .line_height = 15.0 / 10.5, .color = S.theme.current().fg_2 }));
    const strip = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 12 }, .direction = .row, .gap = 4, .flex_shrink = 0 }, .{});
    for (record.theme.ansi) |color| try strip.appendChild(cx.allocator, try ui.box(cx, .{ .width = .fill(), .flex = 1, .min_width = 0, .height = .fill(), .background = rgba(color), .border = .{ .radius = 2 } }, .{}));
    try root.appendChild(cx.allocator, strip);
    return root;
}

/// Settings keeps theme choices inline and updates the retained strip on search.
fn themeStrip(cx: *ui.Cx, bound: *binding.Binding, host: *Context) !*ui.Node {
    const scroll = try ui.widgets.ScrollArea(.{ .direction = .horizontal, .rubber_band_x = false }).mount(bound.scope, cx);
    scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = 85 }, .min_width = 0, .flex_shrink = 0 });
    scroll.container.meta.ownership.meta.test_id = "settings.theme.strip";
    scroll.content.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .height = .{ .px = 85 }, .direction = .row, .gap = 8, .padding = .{ .top = 4, .bottom = 8 } });
    const empty = try ui.textStyled(cx, S.label, "没有匹配主题");
    empty.meta.ownership.meta.test_id = "settings.theme.empty";
    empty.setStyleInline(cx.allocator, .{ .height = .{ .px = 73 }, .padding = .{ .top = 26, .left = 8 }, .flex_shrink = 0 });
    const entries = try cx.allocator.alloc(ThemeStrip.Entry, host.registry.records.items.len);
    var adopted = false;
    errdefer if (!adopted) cx.allocator.free(entries);
    const strip = try cx.allocator.create(ThemeStrip);
    errdefer if (!adopted) cx.allocator.destroy(strip);
    strip.* = .{ .cx = cx, .bound = bound, .host = host, .scroll = scroll, .entries = entries, .empty = empty };
    try bound.scope.onCleanup(ThemeStrip, strip, ThemeStrip.cleanup);
    adopted = true;
    const library = &bound.controller.theme_library;
    const filters = try browser.Controls.mount(cx, bound.scope, "settings.theme", library.query, browser.Filter.load(library), cx.on(ThemeStrip, strip, ThemeStrip.filterChanged), cx.on(ThemeStrip, strip, ThemeStrip.queryChanged));
    try bound.registerInput(filters.input.state);
    const root = try ui.boxStyled(cx, S.column, .{ filters.root, scroll.container });
    for (host.registry.records.items, entries) |*record, *entry| {
        const selected = std.mem.eql(u8, bound.controller.model.value.ui.theme, record.id);
        const choose = try Click.create(bound.scope, bound, .select_theme, record.id);
        const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = record.theme.name, .disabled = disabled(bound), .on_click = cx.on(Click, choose, Click.activate), .base_style = .{ .width = .{ .px = 151 }, .height = .{ .px = 73 }, .padding = ui.Padding.all(6), .background = if (selected) S.base.selectionBackground(false) else S.theme.current().well, .corner_radius = 8, .border_width = 0 }, .hover_style = S.base.selectionHover(selected), .pressed_style = S.base.selectionHover(selected) }).mount(bound.scope, cx);
        button.setStyleInline(cx.allocator, .{ .direction = .column, .align_items = .stretch, .justify = .start, .gap = 5, .flex_shrink = 0 });
        button.meta.ownership.meta.test_id = try id(bound.scope, "settings.theme.", record.id);
        if (button.behavior.interaction.a11y) |*access| {
            access.selected = selected;
            access.pressed = selected;
        }
        const preview = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 6 }, .top = .{ .px = 6 } }, .width = .{ .px = 139 }, .height = .{ .px = 40 }, .direction = .row, .padding = ui.Padding.all(5), .gap = 4, .background = rgba(record.theme.bg), .border = .{ .radius = 5 }, .flex_shrink = 0 }, .{});
        try preview.appendChild(cx.allocator, try ui.box(cx, .{ .width = .{ .px = 16 }, .height = .fill(), .background = rgba(record.ui_tokens.surface_2), .border = .{ .radius = 3 } }, .{}));
        const colors = try ui.box(cx, S.stripSwatches(), .{});
        for (browser.swatches(record)) |color| try colors.appendChild(cx.allocator, try ui.box(cx, S.stripSwatch(color), .{}));
        try preview.appendChild(cx.allocator, colors);
        try button.appendChild(cx.allocator, preview);
        const caption = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 6 }, .top = .{ .px = 51 } }, .width = .{ .px = 139 }, .height = .{ .px = 16 }, .direction = .row, .align_items = .center, .gap = 4 }, .{});
        const name = try ui.text(cx, record.theme.name, .{ .font_size = 11, .font_weight = 500, .color = S.theme.current().fg_1, .text_overflow = .ellipsis, .selectable = false });
        name.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .min_width = 0, .overflow_hidden = true });
        try caption.appendChild(cx.allocator, name);
        try caption.appendChild(cx.allocator, try ui.textStyled(cx, S.tileIdentity, browser.appearanceLabel(record.appearance())));
        if (selected) try caption.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.check, S.theme.current().accent_ink, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
        try button.appendChild(cx.allocator, caption);
        if (record.source_kind == .imported) {
            var reason: []const u8 = "删除导入主题";
            const protected = blk: {
                host.registry.checkRemove(record.id, host.registry.revision, .{ .saved = host.runtime.value.ui.theme, .draft = bound.controller.model.value.ui.theme }) catch |err| {
                    reason = switch (err) {
                        error.CurrentThemeProtected => "使用中 · 请先切换并保存",
                        error.DraftThemeProtected => "预览中 · 请先切换待选主题",
                        else => themeProblem(err),
                    };
                    break :blk true;
                };
                break :blk false;
            };
            const remove = try Click.create(bound.scope, bound, .remove_theme, record.id);
            const open = try bound.scope.createSignal(bool, false);
            const menu = try ui.widgets.Menu(.{
                .trigger = .manual,
                .open = open,
                .width = @as(f32, 210),
                .items = &[_]ui.widgets.MenuItem{.{ .id = "remove", .label = reason, .icon_asset = ui.icons.trash, .danger = true, .disabled = protected or disabled(bound), .on_click = cx.on(Click, remove, Click.activate) }},
            }).mount(bound.scope, cx);
            menu.wrapper.setStyleInline(cx.allocator, .{ .width = .{ .px = 151 }, .height = .{ .px = 73 }, .flex_shrink = 0 });
            menu.wrapper.meta.ownership.meta.test_id = try id(bound.scope, "settings.theme.menu.", record.id);
            const trigger = try bound.scope.allocator.create(ThemeContextMenu);
            trigger.* = .{ .scope = bound.scope, .open = open };
            try bound.scope.onCleanup(ThemeContextMenu, trigger, ThemeContextMenu.cleanup);
            if (button.behavior.interaction.a11y) |*access| access.has_popup = .menu;
            button.behavior.events.on_event_capture = ThemeContextMenu.event;
            button.behavior.events.capture_context = trigger;
            try menu.trigger.appendChild(cx.allocator, button);
            entry.* = .{ .id = choose.text, .node = menu.wrapper };
        } else entry.* = .{ .id = choose.text, .node = button };
        const tile = try ui.box(cx, .{ .width = .{ .px = 151 }, .height = .{ .px = 73 }, .flex_shrink = 0 }, .{});
        try tile.appendChild(cx.allocator, entry.node);
        const favorite = try Click.create(bound.scope, bound, .favorite, record.id);
        const favorite_button = try ui.widgets.Button(.{
            .a11y_label = if (record.favorite) "取消收藏" else "收藏主题",
            .icon_only = true,
            .icon_asset = ui.icons.star,
            .icon_size = @as(f32, 12),
            .icon_tint = if (record.favorite) S.theme.current().accent_ink else S.theme.current().fg_2,
            .variant = .ghost,
            .disabled = disabled(bound),
            .on_click = cx.on(Click, favorite, Click.activate),
            .base_style = S.stripFavorite(record.favorite),
            .hover_style = S.base.buttonHover(),
        }).mount(bound.scope, cx);
        favorite_button.meta.ownership.meta.test_id = try id(bound.scope, "settings.theme.favorite.", record.id);
        if (favorite_button.behavior.interaction.a11y) |*access| access.pressed = record.favorite;
        // The hint wrapper owns the absolute slot so the star keeps its corner.
        favorite_button.setStyleInline(cx.allocator, .{ .position = .relative, .inset = .{} });
        try tile.appendChild(cx.allocator, favorite_button);
        _ = try @import("../../ui/control_hint.zig").attach(cx, bound.scope, favorite_button, if (record.favorite) "取消收藏" else "收藏主题", .{ .layout = .{
            .position = .absolute,
            .inset = .{ .right = .{ .px = 8 }, .top = .{ .px = 8 } },
            .width = .{ .px = 18 },
            .height = .{ .px = 18 },
            .flex_shrink = 0,
        } });
        entry.node = tile;
        try scroll.content.appendChild(cx.allocator, tile);
    }
    try scroll.content.appendChild(cx.allocator, empty);
    strip.filterEntries();
    try cx.addAfterLayoutHook(strip, ThemeStrip.afterLayout);
    return root;
}

const ThemeContextMenu = struct {
    scope: *ui.Scope,
    open: *ui.Signal(bool),
    fn cleanup(self: *ThemeContextMenu) void {
        self.scope.allocator.destroy(self);
    }
    fn event(e: ui.events.Event, context: ?*anyopaque) ui.events.EventResult {
        const self: *ThemeContextMenu = @ptrCast(@alignCast(context orelse return .ignored));
        if (e == .mouse_down and e.mouse_down.button == .right) {
            self.open.set(true);
            return .stop;
        }
        if (e == .key_down and e.key_down.key == .f10 and e.key_down.modifiers.shift and !e.key_down.modifiers.ctrl and !e.key_down.modifiers.alt and !e.key_down.modifiers.super) {
            self.open.set(true);
            return .stop;
        }
        return .ignored;
    }
};

const ThemeStrip = struct {
    const Entry = struct { id: []const u8, node: *ui.Node };

    cx: *ui.Cx,
    bound: *binding.Binding,
    host: *Context,
    scroll: ui.widgets.scroll_area.ScrollAreaResult,
    entries: []Entry,
    empty: *ui.Node,
    pending: bool = false,
    reveal_selected: bool = true,

    fn cleanup(self: *ThemeStrip) void {
        self.cx.removeAfterLayoutHook(self);
        self.cx.allocator.free(self.entries);
        self.cx.allocator.destroy(self);
    }

    fn filterChanged(self: *ThemeStrip, filter: browser.Filter) void {
        filter.store(&self.bound.controller.theme_library);
        self.pending = true;
        self.cx.requestRedraw();
    }

    fn queryChanged(self: *ThemeStrip, query: []const u8) void {
        const controller = self.bound.controller;
        controller.theme_library.setQuery(controller.allocator, query) catch return;
        self.pending = true;
        self.cx.requestRedraw();
    }

    fn filterEntries(self: *ThemeStrip) void {
        const library = &self.bound.controller.theme_library;
        const filter = browser.Filter.load(library);
        var any = false;
        for (self.entries) |entry| {
            const record = self.host.registry.get(entry.id);
            const visible = if (record) |item| filter.matches(item.*, library.query) else false;
            entry.node.setDisplay(if (visible) .flex else .none);
            any = any or visible;
        }
        self.empty.setDisplay(if (any) .none else .flex);
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *ThemeStrip = @ptrCast(@alignCast(raw));
        const width = self.scroll.container.globalRect().w;
        if (width <= 0) return .done;
        if (self.pending) {
            self.pending = false;
            self.reveal_selected = false;
            self.filterEntries();
            self.scroll.state.scroll_x = 0;
            self.scroll.content.setStyle(self.cx.allocator, .translate_x, self.scroll.state.contentTranslateX());
            return .needs_layout;
        }
        if (!self.reveal_selected) return .done;
        self.reveal_selected = false;
        // Reveal the selected card once after a page remount. User scrolling
        // and filtering then remain in control.
        var index: usize = 0;
        for (self.entries) |entry| {
            if (entry.node.style.display == .none) continue;
            if (std.mem.eql(u8, self.bound.controller.model.value.ui.theme, entry.id)) {
                const selected_right = @as(f32, @floatFromInt(index)) * 159 + 151;
                self.scroll.state.scroll_x = @max(0, selected_right - width);
                self.scroll.content.setStyle(self.cx.allocator, .translate_x, self.scroll.state.contentTranslateX());
                break;
            }
            index += 1;
        }
        return .done;
    }
};

fn previewBadge(cx: *ui.Cx, label: []const u8) !*ui.Node {
    return ui.boxStyled(cx, S.previewBadge, .{try ui.text(cx, label, .{ .font_size = 10.5, .font_weight = 500, .line_height = 15.0 / 10.5, .color = S.theme.current().accent_ink })});
}
fn dismissedTheme(cx: *ui.Cx, bound: *binding.Binding, host: *Context) !*ui.Node {
    const root = try ui.boxStyled(cx, S.column, .{});
    const row = try ui.boxStyled(cx, S.dismissedTheme, .{});
    row.meta.ownership.meta.test_id = "settings.theme.dismissed";
    const c = bound.controller;
    const record = host.registry.get(c.model.value.ui.theme) orelse return root;
    try row.appendChild(cx.allocator, try thumbnail(cx, record));
    const title = try ui.textStyled(cx, S.label, record.theme.name);
    textFill(title);
    try row.appendChild(cx.allocator, title);
    if (!std.mem.eql(u8, c.model.value.ui.theme, c.original.value.ui.theme)) try row.appendChild(cx.allocator, try previewBadge(cx, "预览中"));
    try row.appendChild(cx.allocator, try iconButton(cx, bound.scope, bound, .open_library, "", ui.icons.palette, "重新打开主题库，保留选择与查询", "settings.theme.library.open", 28, disabled(bound)));
    try root.appendChild(cx.allocator, row);
    const preview = try card(cx, bound, "主题预览", record.theme.name, ui.icons.palette, 0, "settings.theme.preview");
    try preview.body.appendChild(cx.allocator, try miniPreview(cx, record, c.model.value.ui.timestamp_gutter, c.model.value.ui.input_line_highlight, c.model.value.ui.sidebar_collapsed));
    try root.appendChild(cx.allocator, preview.root);
    return root;
}

fn themeProblem(problem: anyerror) []const u8 {
    return switch (problem) {
        error.MissingColors => "导入失败 · 缺少 ANSI 0–15 或必要颜色",
        error.ThemeTooLarge, error.StreamTooLong => "导入失败 · 文件超过 2 MiB",
        error.InvalidPlist, error.InvalidComponent => "导入失败 · 主题格式或颜色无效",
        error.BuiltinThemeProtected => "内置主题不可删除",
        error.CurrentThemeProtected => "先选择其他主题并保存，再移除此主题",
        error.DraftThemeProtected => "先切换待选主题，再移除此主题",
        error.FileNotFound => "文件已移动或不存在，原草稿已保留",
        error.AccessDenied => "权限不足，原草稿已保留",
        else => @errorName(problem),
    };
}
fn notice(cx: *ui.Cx, message: []const u8, is_error: bool) !*ui.Node {
    const row = try ui.boxStyled(cx, S.notice, .{});
    try row.appendChild(cx.allocator, try icon(cx, if (is_error) ui.icons.circle_alert else ui.icons.info, if (is_error) S.theme.current().danger_ink else S.theme.current().fg_2));
    const text = if (is_error) try ui.textStyled(cx, S.errorNote, message) else try ui.textStyled(cx, S.note, message);
    textFill(text);
    try row.appendChild(cx.allocator, text);
    return row;
}

fn miniPreview(cx: *ui.Cx, record: *const themes.Record, timestamps: bool, highlight: bool, collapsed: bool) !*ui.Node {
    const p = record.ui_tokens;
    const root = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 76 }, .background = rgba(p.app), .border = .{ .radius = 8 }, .direction = .column, .gap = 6, .padding = ui.Padding.all(8), .flex_shrink = 0 }, .{});
    root.meta.ownership.meta.test_id = "settings.appearance.mini_preview";
    const top = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 14 }, .direction = .row, .align_items = .center, .gap = 5, .flex_shrink = 0 }, .{});
    try top.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.terminal, rgba(p.fg_2), .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
    try top.appendChild(cx.allocator, try ui.text(cx, "ZeroWork", .{ .font_size = 10, .line_height = 1.4, .color = rgba(p.fg_2) }));
    try top.appendChild(cx.allocator, try ui.spacer(cx));
    try top.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.settings, rgba(p.fg_2), .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
    try root.appendChild(cx.allocator, top);
    const body = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 40 }, .direction = .row, .gap = 6, .flex_shrink = 0 }, .{});
    if (!collapsed) {
        const sidebar = try ui.box(cx, .{ .width = .{ .px = 44 }, .height = .fill(), .padding = .{ .left = 6, .top = 6 }, .background = rgba(p.surface_1), .border = .{ .radius = 4 }, .flex_shrink = 0 }, .{});
        try sidebar.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.server, rgba(p.accent), .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
        try body.appendChild(cx.allocator, sidebar);
    }
    const terminal = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column, .gap = 2, .background = rgba(record.theme.bg), .padding = ui.Padding.all(5), .border = .{ .radius = 4 } }, .{});
    for ([_][]const u8{ "api   Running", "$ ssh prod-01" }, 0..) |line, i| {
        const row = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 14 }, .direction = .row, .align_items = .center, .gap = 6, .background = if (highlight and i == 1) rgba(p.selection) else ui.Color.TRANSPARENT, .flex_shrink = 0 }, .{});
        if (timestamps) try row.appendChild(cx.allocator, try ui.text(cx, if (i == 0) "14:20:01" else "14:20:02", .{ .font_size = 6.65, .line_height = 9.8 / 6.65, .color = rgba(p.fg_3), .use_monospace_font = true }));
        try row.appendChild(cx.allocator, try ui.text(cx, line, .{ .font_size = 9.5, .line_height = 14.0 / 9.5, .color = if (i == 0) rgba(record.theme.ansi[2]) else rgba(record.theme.fg), .use_monospace_font = true }));
        try terminal.appendChild(cx.allocator, row);
    }
    try body.appendChild(cx.allocator, terminal);
    try root.appendChild(cx.allocator, body);
    return root;
}

const ThemeGrid = struct {
    cx: *ui.Cx,
    bound: *binding.Binding,
    host: *Context,
    root: *ui.Node,
    grid: *ui.Node,
    filters: *browser.Controls,
    row_scope: ?*ui.Scope = null,
    pending: bool = true,
    last_width: f32 = 0,
    fn mount(cx: *ui.Cx, bound: *binding.Binding, host: *Context) !*ThemeGrid {
        const self = try bound.scope.allocator.create(ThemeGrid);
        const root = try ui.boxStyled(cx, S.column, .{});
        self.* = .{ .cx = cx, .bound = bound, .host = host, .root = root, .grid = undefined, .filters = undefined };
        try bound.scope.onCleanup(ThemeGrid, self, cleanup);
        const library = &bound.controller.theme_library;
        self.filters = try browser.Controls.mount(cx, bound.scope, "settings.theme", library.query, browser.Filter.load(library), cx.on(ThemeGrid, self, filterChanged), cx.on(ThemeGrid, self, queryChanged));
        try bound.registerInput(self.filters.input.state);
        try root.appendChild(cx.allocator, self.filters.root);
        self.grid = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .row, .flex_wrap = .wrap, .gap = 6, .flex_shrink = 0, .min_width = 0 }, .{});
        self.grid.meta.ownership.meta.test_id = "settings.theme.grid";
        try root.appendChild(cx.allocator, self.grid);
        try cx.addAfterLayoutHook(self, afterLayout);
        try self.flush(580);
        return self;
    }
    fn cleanup(self: *ThemeGrid) void {
        self.cx.removeAfterLayoutHook(self);
        self.row_scope = null;
        self.bound.scope.allocator.destroy(self);
    }
    fn filterChanged(self: *ThemeGrid, filter: browser.Filter) void {
        filter.store(&self.bound.controller.theme_library);
        self.pending = true;
        self.cx.requestRedraw();
    }
    fn queryChanged(self: *ThemeGrid, text: []const u8) void {
        self.bound.controller.theme_library.setQuery(self.bound.controller.allocator, text) catch return;
        self.pending = true;
        self.cx.requestRedraw();
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *ThemeGrid = @ptrCast(@alignCast(raw));
        const width = self.grid.globalRect().w;
        if (width <= 0) return .done;
        if (!self.pending and @abs(width - self.last_width) < 0.5) return .done;
        self.flush(width) catch return .done;
        return .needs_layout;
    }
    fn flush(self: *ThemeGrid, width: f32) !void {
        self.pending = false;
        self.last_width = width;
        while (self.grid.children.items.len > 0) {
            const old = self.grid.children.items[0];
            self.cx.detachChild(self.grid, old);
            self.cx.destroyDetached(old);
        }
        if (self.row_scope) |old| old.dispose();
        self.row_scope = null;
        const scope = try self.bound.scope.childScope();
        self.row_scope = scope;
        const columns: usize = if (width >= 552) 3 else if (width >= 366) 2 else 1;
        const tile_width = @floor((width - 6 * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns)));
        var matches: usize = 0;
        const library = &self.bound.controller.theme_library;
        const filter = browser.Filter.load(library);
        for (self.host.registry.records.items) |*record| {
            if (!filter.matches(record.*, library.query)) continue;
            matches += 1;
            try self.grid.appendChild(self.cx.allocator, try self.tile(scope, record, tile_width));
        }
        if (matches == 0) {
            const empty = try ui.box(self.cx, .{ .width = .{ .px = width }, .height = .{ .px = 108 }, .padding = .{ .left = 12, .top = 42 }, .background = S.theme.current().well, .border = .{ .radius = 8 } }, .{try ui.textStyled(self.cx, S.label, "没有匹配主题")});
            empty.meta.ownership.meta.test_id = "settings.theme.empty";
            try self.grid.appendChild(self.cx.allocator, empty);
        }
    }
    fn tile(self: *ThemeGrid, scope: *ui.Scope, record: *const themes.Record, width: f32) !*ui.Node {
        const cx = self.cx;
        const c = self.bound.controller;
        const wrapper = try ui.box(cx, .{ .width = .{ .px = width }, .height = .{ .px = 56 }, .flex_shrink = 0 }, .{});
        const choose = try Click.create(scope, self.bound, .select_theme, record.id);
        const selected = std.mem.eql(u8, c.model.value.ui.theme, record.id);
        const button = try ui.widgets.Button(.{ .a11y_label = record.theme.name, .variant = .ghost, .disabled = disabled(self.bound), .on_click = cx.on(Click, choose, Click.activate), .base_style = S.tile(width, selected), .hover_style = S.base.selectionHover(selected), .pressed_style = S.base.selectionHover(selected) }).mount(scope, cx);
        var layout = S.tile(width, selected);
        layout.background = null;
        button.setStyleInline(cx.allocator, layout);
        if (button.behavior.interaction.a11y) |*access| {
            access.selected = selected;
            access.pressed = selected;
        }
        button.meta.ownership.meta.test_id = try id(scope, "settings.theme.", record.id);
        try button.appendChild(cx.allocator, try thumbnail(cx, record));
        const text = try ui.boxStyled(cx, S.column, .{});
        text.style.gap = 5;
        text.style.margin.bottom = 2;
        textFill(text);
        try text.appendChild(cx.allocator, try ui.textStyled(cx, S.tileTitle, record.theme.name));
        const identity = if (std.mem.eql(u8, self.host.runtime.value.ui.theme, record.id)) "使用中" else if (selected) "预览中" else if (record.source_kind == .builtin) "内置" else if (record.staged_for != null) "已导入 · 未保存" else "已导入";
        const tone = browser.appearanceLabel(record.appearance());
        var status: [80]u8 = undefined;
        try text.appendChild(cx.allocator, try ui.textStyled(cx, S.tileIdentity, try std.fmt.bufPrint(&status, "{s} · {s}", .{ tone, identity })));
        try button.appendChild(cx.allocator, text);
        try wrapper.appendChild(cx.allocator, button);
        const favorite = try iconButton(cx, scope, self.bound, .favorite, record.id, ui.icons.star, if (record.favorite) "取消收藏" else "收藏主题", try id(scope, "settings.theme.favorite.", record.id), 24, disabled(self.bound));
        favorite.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .right = .{ .px = 4 }, .top = .{ .px = 2 } }, .width = .{ .px = 24 }, .height = .{ .px = 24 } });
        try wrapper.appendChild(cx.allocator, favorite);
        var reason: []const u8 = "移除导入主题";
        const protected = blk: {
            self.host.registry.checkRemove(record.id, self.host.registry.revision, .{ .saved = self.host.runtime.value.ui.theme, .draft = c.model.value.ui.theme }) catch |err| {
                reason = themeProblem(err);
                break :blk true;
            };
            break :blk false;
        };
        const remove = try iconButton(cx, scope, self.bound, .remove_theme, record.id, if (record.source_kind == .builtin) ui.icons.lock else ui.icons.trash, reason, try id(scope, "settings.theme.remove.", record.id), 24, protected or disabled(self.bound));
        remove.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .right = .{ .px = 4 }, .top = .{ .px = 30 } }, .width = .{ .px = 24 }, .height = .{ .px = 24 } });
        try wrapper.appendChild(cx.allocator, remove);
        if (selected) {
            const check = try icon(cx, ui.icons.check, S.theme.current().accent_ink);
            check.setStyleInline(cx.allocator, .{ .position = .absolute, .width = .{ .px = 12 }, .height = .{ .px = 12 }, .inset = .{ .right = .{ .px = 31 }, .top = .{ .px = 32 } }, .hit_behavior = .pass_through });
            check.meta.ownership.meta.test_id = try id(scope, "settings.theme.selected.", record.id);
            try wrapper.appendChild(cx.allocator, check);
        }
        return wrapper;
    }
};
const Field = struct {
    bound: *binding.Binding,
    cx: *ui.Cx,
    key: binding.Key,
    text: *ui.Signal([]const u8),
    input: ui.widgets.input.InputResult = undefined,
    slider: ?*ui.Signal(f32) = null,
    error_box: *ui.Node = undefined,
    error_label: *ui.Node = undefined,
    edited: bool = false,
    fn create(cx: *ui.Cx, bound: *binding.Binding, key: binding.Key, width: f32, height: f32) !*Field {
        var buffer: [512]u8 = undefined;
        const current = values.read(bound.controller.model.value, key.section, key.key) orelse return error.UnknownKey;
        const raw = bound.controller.raw_fields[schema.find(key.section, key.key).?].input;
        const weight_name = std.mem.eql(u8, key.key, "font_weight") and raw != null and std.meta.stringToEnum(@import("../appearance_font.zig").Weight, raw.?) != null;
        const text = try bound.scope.createText(if (weight_name) try fieldDisplay(&buffer, current, key) else raw orelse try fieldDisplay(&buffer, current, key), .{});
        const self = try bound.scope.allocator.create(Field);
        self.* = .{ .bound = bound, .cx = cx, .key = key, .text = text };
        try bound.scope.onCleanup(Field, self, cleanup);
        const unit: ?[]const u8 = if (std.mem.eql(u8, key.key, "transparency")) "%" else if (std.mem.eql(u8, key.key, "blur_px")) "px" else if (std.mem.eql(u8, key.key, "font_size")) "pt" else null;
        self.input = try ui.widgets.Input(.{ .value = text, .append_text = unit, .on_change = cx.on(Field, self, edit), .on_submit = cx.on(Field, self, submit), .disabled = disabled(bound) }).mountResult(bound.scope, cx);
        @import("../../ui/app_theme.zig").styleInput(self.input);
        self.input.input_container.setStyleInline(cx.allocator, S.field(width, height));
        if (unit != null) self.input.input_container.style.padding = .{ .left = 8, .right = 10 };
        self.input.node.style.width = .{ .px = width };
        self.input.node.style.flex_shrink = 0;
        S.tuneInput(&self.input);
        self.input.input_container.meta.ownership.meta.test_id = try id(bound.scope, "settings.field.", key.key);
        self.input.node.behavior.events.on_event_capture = onEvent;
        self.input.node.behavior.events.capture_context = self;
        self.input.input_container.behavior.events.on_event_capture = onEvent;
        self.input.input_container.behavior.events.capture_context = self;
        try bound.registerInput(self.input.state);
        try bound.registerEscape(self.input.state, self, escapeFromHost);
        self.error_box = try ui.boxStyled(cx, S.notice, .{});
        self.error_box.meta.ownership.meta.test_id = try id(bound.scope, "settings.error.", key.key);
        self.error_label = try ui.textStyled(cx, S.errorNote, "");
        textFill(self.error_label);
        try self.error_box.appendChild(cx.allocator, self.error_label);
        self.refresh();
        return self;
    }
    fn cleanup(self: *Field) void {
        self.bound.scope.allocator.destroy(self);
    }
    fn edit(self: *Field, text: []const u8) void {
        self.edited = true;
        self.bound.controller.editRaw(self.key.section, self.key.key, text) catch {};
        self.refresh();
        self.syncSlider();
        self.bound.valuesChanged();
    }
    fn submit(self: *Field, _: []const u8) void {
        if (self.input.state.imeIsComposing()) return;
        // Display rounding must not change a saved value on Enter without an edit.
        if (self.edited or !std.mem.eql(u8, self.key.key, "line_height")) self.bound.controller.editRaw(self.key.section, self.key.key, self.text.peek()) catch {};
        if (std.mem.eql(u8, self.key.key, "transparency") and self.bound.controller.raw_fields[schema.find(self.key.section, self.key.key).?].problem == null) {
            const current = self.bound.controller.model.value.ui.materials.background.transparency;
            const rounded = @round(current * 10) / 10;
            self.bound.controller.editKey(self.key.section, self.key.key, .{ .decimal = rounded }) catch return;
            var buffer: [64]u8 = undefined;
            self.text.set(fieldDisplay(&buffer, .{ .decimal = rounded }, self.key) catch return);
        }
        if (self.bound.hooks.appearance) |h| if (std.mem.eql(u8, self.key.section, "ui")) h.send(.validate_font);
        self.refresh();
        self.syncSlider();
        self.bound.valuesChanged();
        self.finishEdit();
    }
    fn finishEdit(self: *Field) void {
        if (!self.edited) return;
        self.edited = false;
        // Only the family can change the shape of the neighboring weight
        // control. Schedule that rebuild after text entry has finished.
        if (std.mem.eql(u8, self.key.section, "ui") and std.mem.eql(u8, self.key.key, "font_family")) changed(self.bound);
    }
    fn syncSlider(self: *Field) void {
        if (self.slider) |slider| if (values.read(self.bound.controller.model.value, self.key.section, self.key.key)) |value| switch (value) {
            .unsigned => |n| slider.set(@floatFromInt(n)),
            .decimal => |n| slider.set(n),
            .text => |text| if (std.mem.eql(u8, self.key.key, "font_weight")) {
                if (@import("../appearance_font.zig").parseWeight(text)) |weight| slider.set(@floatFromInt(@backingInt(weight)));
            },
            else => {},
        };
    }
    fn refresh(self: *Field) void {
        const problem = self.bound.controller.raw_fields[schema.find(self.key.section, self.key.key).?].problem;
        self.error_box.setDisplay(if (problem != null) .flex else .none);
        S.theme.paintInputValidation(self.input, problem != null);
        var buffer: [128]u8 = undefined;
        const message = if (problem) |err| if (std.mem.eql(u8, self.key.key, "font_weight")) blk: {
            const supported = @import("../appearance_font.zig").supportedWeights(self.bound.controller.model.value.ui.font_family);
            break :blk if (supported.variable) |range| std.fmt.bufPrint(&buffer, "请输入 {d}–{d} 的整数。", .{ range.min, range.max }) catch "字重数值无效。" else fieldProblem(self.key, err);
        } else fieldProblem(self.key, err) else "";
        self.error_label.setTextContent(self.cx.allocator, message) catch {};
    }
    fn escape(self: *Field) void {
        const current = values.read(self.bound.controller.model.value, self.key.section, self.key.key) orelse return;
        var buffer: [512]u8 = undefined;
        const text = fieldDisplay(&buffer, current, self.key) catch return;
        self.edited = false;
        self.bound.controller.editKey(self.key.section, self.key.key, current) catch return;
        self.text.set(text);
        self.refresh();
        self.bound.valuesChanged();
    }
    fn escapeFromHost(raw: *anyopaque) void {
        const self: *Field = @ptrCast(@alignCast(raw));
        self.escape();
    }
    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Field = @ptrCast(@alignCast(raw orelse return .ignored));
        if (self.input.state.imeIsComposing()) return .ignored;
        if (event == .blur) {
            self.finishEdit();
            return .ignored;
        }
        if (event != .key_down) return .ignored;
        if (event.key_down.key == .escape) {
            self.escape();
            return .stop;
        }
        return .ignored;
    }
};
fn fieldDisplay(buffer: []u8, value: values.Value, key: binding.Key) ![]const u8 {
    if (std.mem.eql(u8, key.key, "font_weight") and value == .text) return std.fmt.bufPrint(buffer, "{d}", .{@backingInt(@import("../appearance_font.zig").parseWeight(value.text) orelse .regular)});
    if (std.mem.eql(u8, key.key, "transparency") and value == .decimal) return std.fmt.bufPrint(buffer, "{d:.1}", .{value.decimal});
    if (std.mem.eql(u8, key.key, "line_height") and value == .decimal) return std.fmt.bufPrint(buffer, "{d:.2}", .{value.decimal});
    return valueText(buffer, value);
}
fn valueText(buffer: []u8, value: values.Value) ![]const u8 {
    return switch (value) {
        .text => |t| t,
        .unsigned => |n| std.fmt.bufPrint(buffer, "{d}", .{n}),
        .decimal => |n| std.fmt.bufPrint(buffer, "{d}", .{n}),
        .boolean => |b| if (b) "true" else "false",
    };
}
fn fieldProblem(key: binding.Key, problem: anyerror) []const u8 {
    if (std.mem.eql(u8, key.key, "blur_px")) return "请输入 0–96 的整数；有效草稿保留，Esc 撤销本次输入。";
    if (std.mem.eql(u8, key.key, "transparency")) return "请输入 0–100 的有限数值；有效草稿保留，Esc 撤销本次输入。";
    if (std.mem.eql(u8, key.key, "font_size")) return "请输入 8–48 的整数。";
    if (std.mem.eql(u8, key.key, "font_family")) return @import("../appearance_font.zig").problemMessage(error.InvalidFamily);
    if (std.mem.eql(u8, key.key, "font_weight")) return @import("../appearance_font.zig").problemMessage(problem);
    if (std.mem.eql(u8, key.key, "line_height")) return "请输入 1.0–3.0 的有限数值，不含单位。";
    if (std.mem.eql(u8, key.key, "letter_spacing")) return "请输入 −1.0–4.0 的有限数值，不含单位。";
    return @errorName(problem);
}

fn fieldRow(cx: *ui.Cx, bound: *binding.Binding, label: []const u8, help: ?[]const u8, control: *ui.Node) !*ui.Node {
    const row = try ui.boxStyled(cx, S.row, .{});
    const left = try ui.boxStyled(cx, S.labelGroup, .{});
    left.setStyleInline(cx.allocator, .{ .direction = .row, .align_items = .center, .gap = 4 });
    try left.appendChild(cx.allocator, try ui.textStyled(cx, S.label, label));
    if (help) |message| try left.appendChild(cx.allocator, try controls.inlineHint(cx, bound, try id(bound.scope, "settings.appearance.help.", label), message, ui.icons.circle_help, S.theme.current().fg_2));
    try row.appendChild(cx.allocator, left);
    try row.appendChild(cx.allocator, control);
    if (control.style.width == .px and control.style.width.px > 100) {
        const width = control.style.width.px;
        try Responsive.mount(cx, bound.scope, control, width, @min(width, 210));
    }
    return row;
}

const BackgroundPair = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    root: *ui.Node,
    fn mount(cx: *ui.Cx, scope: *ui.Scope) !*ui.Node {
        const root = try ui.boxStyled(cx, S.backgroundPair, .{});
        const self = try scope.allocator.create(BackgroundPair);
        self.* = .{ .cx = cx, .scope = scope, .root = root };
        try scope.onCleanup(BackgroundPair, self, cleanup);
        try cx.addAfterLayoutHook(self, afterLayout);
        return root;
    }
    fn cleanup(self: *BackgroundPair) void {
        self.cx.removeAfterLayoutHook(self);
        self.scope.allocator.destroy(self);
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *BackgroundPair = @ptrCast(@alignCast(raw));
        const available = self.root.globalRect().w;
        if (available <= 0) return .done;
        const width = if (available >= 576) (available - 16) / 2 else available;
        var changed_width = false;
        for (self.root.children.items) |child| if (child.style.width != .px or @abs(child.style.width.px - width) > 0.01) {
            child.setStyleInline(self.cx.allocator, .{ .width = .{ .px = width } });
            changed_width = true;
        };
        return if (changed_width) .needs_layout else .done;
    }
};

// Stretch only the trigger and its ancestors; portal menu dimensions stay intact.
fn stretchBackgroundChoice(cx: *ui.Cx, node: *ui.Node) bool {
    var contains = if (node.meta.ownership.meta.test_id) |test_id| std.mem.startsWith(u8, test_id, "settings.field.") else false;
    for (node.children.items) |child| contains = stretchBackgroundChoice(cx, child) or contains;
    if (contains) node.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
    return contains;
}
fn backgroundField(cx: *ui.Cx, bound: *binding.Binding, label: []const u8, help: ?[]const u8, control: *ui.Node) !*ui.Node {
    const row = try ui.boxStyled(cx, S.backgroundField, .{});
    const left = try ui.box(cx, .{ .width = .{ .px = 118 }, .height = .{ .fit = .{} }, .direction = .row, .align_items = .center, .gap = 4, .flex_shrink = 0 }, .{});
    try left.appendChild(cx.allocator, try ui.textStyled(cx, S.label, label));
    if (help) |message| try left.appendChild(cx.allocator, try controls.inlineHint(cx, bound, try id(bound.scope, "settings.appearance.help.", label), message, ui.icons.circle_help, S.theme.current().fg_2));
    _ = stretchBackgroundChoice(cx, control);
    control.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .flex_shrink = 1, .min_width = 0 });
    try row.appendChild(cx.allocator, left);
    try row.appendChild(cx.allocator, control);
    return row;
}

const Responsive = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    node: *ui.Node,
    standard: f32,
    compact: f32,
    fn mount(cx: *ui.Cx, scope: *ui.Scope, node: *ui.Node, standard: f32, compact: f32) !void {
        const self = try scope.allocator.create(Responsive);
        self.* = .{ .cx = cx, .scope = scope, .node = node, .standard = standard, .compact = compact };
        try scope.onCleanup(Responsive, self, cleanup);
        try cx.addAfterLayoutHook(self, afterLayout);
    }
    fn cleanup(self: *Responsive) void {
        self.cx.removeAfterLayoutHook(self);
        self.scope.allocator.destroy(self);
    }
    fn resize(self: *Responsive, node: *ui.Node, width: f32, root: bool) bool {
        var changed_width = false;
        const target = root or (self.standard <= 220 and if (node.meta.ownership.meta.test_id) |test_id| std.mem.startsWith(u8, test_id, "settings.field.") else false);
        if (target and (node.style.width != .px or node.style.width.px != width)) {
            node.setStyleInline(self.cx.allocator, .{ .width = .{ .px = width }, .flex_shrink = 0 });
            changed_width = true;
        }
        for (node.children.items) |child| changed_width = self.resize(child, width, false) or changed_width;
        return changed_width;
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Responsive = @ptrCast(@alignCast(raw));
        return if (self.resize(self.node, if (self.cx.viewport.width < 900) self.compact else self.standard, true)) .needs_layout else .done;
    }
};

const Option = struct { label: []const u8, value: []const u8 };
fn choiceTrigger(cx: *ui.Cx, bound: *binding.Binding, label: []const u8, width: f32, height: f32, unavailable: bool) !*ui.Node {
    const button = try ui.widgets.Button(.{ .a11y_label = label, .variant = .ghost, .disabled = disabled(bound) or unavailable, .base_style = S.control(width, height) }).mount(bound.scope, cx);
    button.setStyleInline(cx.allocator, .{ .width = .{ .px = width }, .height = .{ .px = height }, .direction = .row, .align_items = .center, .justify = .start, .gap = 6, .padding = .{ .left = 10, .right = 8 }, .background = S.theme.current().well, .border = .{ .radius = 8, .width = 0 }, .flex_shrink = 0 });
    const text = try ui.textStyled(cx, S.value, label);
    textFill(text);
    try button.appendChild(cx.allocator, text);
    const arrow = try icon(cx, ui.icons.chevron_down, S.theme.current().fg_2);
    arrow.style.width = .{ .px = 14 };
    arrow.style.height = .{ .px = 14 };
    try button.appendChild(cx.allocator, arrow);
    return button;
}
fn chooser(cx: *ui.Cx, bound: *binding.Binding, key: binding.Key, shown: []const u8, options: []const Option, width: f32, height: f32, padding: f32, gap: f32, row_height: f32) !*ui.Node {
    const popover = try ui.widgets.Popover(.{ .position = .bottom_start, .width = width, .max_width = width, .max_height = height, .offset = .{ .static = 4 }, .viewport_padding = 8, .constrain_width_to_viewport = true, .shift_main_axis = true, .size_policy = .fit_content }).mount(bound.scope, cx);
    try bound.registerPopover(popover);
    popover.chrome.setStyleInline(cx.allocator, S.menu(width, padding, gap));
    popover.chrome.meta.ownership.meta.test_id = try id(bound.scope, "settings.chooser.", key.key);
    const control_width: f32 = 220;
    const button = try choiceTrigger(cx, bound, shown, control_width, 32, options.len == 0);
    popover.wrapper.style.width = .{ .px = control_width };
    popover.wrapper.style.flex_shrink = 0;
    button.meta.ownership.meta.test_id = try id(bound.scope, "settings.field.", key.key);
    try popover.trigger.appendChild(cx.allocator, button);
    for (options) |option| {
        const click = try Click.create(popover.scope, bound, if (std.mem.eql(u8, option.value, "custom")) .custom_font else .choice, option.value);
        click.key = key;
        click.close = popover.close;
        const current = values.read(bound.controller.model.value, key.section, key.key);
        const selected = if (current) |value| switch (value) {
            .text => |text| std.mem.eql(u8, text, option.value) or (std.mem.eql(u8, key.key, "font_weight") and @import("../appearance_font.zig").parseWeight(text) == @import("../appearance_font.zig").parseWeight(option.value)),
            .unsigned => |number| number == (std.fmt.parseInt(u32, option.value, 10) catch 0),
            else => false,
        } else false;
        const item = try ui.widgets.Button(.{ .label = option.label, .variant = .ghost, .disabled = disabled(bound), .base_style = S.menuRow(row_height, selected), .on_click = cx.on(Click, click, Click.activate) }).mount(popover.scope, cx);
        item.setStyleInline(cx.allocator, S.menuRow(row_height, selected));
        item.meta.ownership.meta.test_id = try id(popover.scope, try id(popover.scope, "settings.option.", key.key), try id(popover.scope, ".", option.value));
        try popover.content.appendChild(cx.allocator, item);
    }
    return popover.wrapper;
}

fn matchesFontField(query: []const u8, key: []const u8, label: []const u8, help: []const u8) bool {
    return binding.matches(query, "字体与排版") or binding.matches(query, "终端字体、行距与光标") or binding.matches(query, key) or binding.matches(query, label) or binding.matches(query, help);
}
fn fontSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const c = bound.controller;
    var buffer: [256]u8 = undefined;
    const section = try card(cx, bound, "字体与排版", try std.fmt.bufPrint(&buffer, "{s} · {d} pt", .{ c.model.value.ui.font_family, c.model.value.ui.font_size }), ui.icons.type, 2, "settings.appearance.font");
    const query = c.search_query;
    if (matchesFontField(query, "font_family", "字体族", "未安装的字体使用系统替代字体。")) {
        const custom = if (bound.hooks.appearance) |h| h.custom_font_edit else false;
        if (custom) {
            const field = try Field.create(cx, bound, .{ .section = "ui", .key = "font_family" }, 220, 32);
            try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "字体族", "未安装所选字体时将使用替代字体；缺失字符由系统补足。", field.input.node));
            try section.body.appendChild(cx.allocator, field.error_box);
            if (bound.hooks.appearance) |h| {
                if (h.focus_custom_font) {
                    h.focus_custom_font = false;
                    cx.setFocus(field.input.input_container);
                }
            }
        } else {
            const control = try fontChooser(cx, bound);
            try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "字体族", "方盒图标：内置字体；显示器图标：系统已安装；警告图标：已保存但未安装。缺失字体使用替代字体。", control));
        }
    }
    if (matchesFontField(query, "font_size", "字体大小", "")) {
        // A smooth slider replaces the numeric box: 8-48pt is a continuous
        // range and typing integers made the preview feel coarse.
        const size = try sliderRow(cx, bound, "字体大小", .{ .section = "ui", .key = "font_size" }, @floatFromInt(c.model.value.ui.font_size), 8, 48, 1);
        try section.body.appendChild(cx.allocator, size.row);
        try section.body.appendChild(cx.allocator, size.field.error_box);
    }
    if (matchesFontField(query, "font_sync_terminal", "终端字体与全局同步", "关闭后终端可使用独立字体设置。")) {
        const control = try toggle(cx, bound, .{ .section = "ui", .key = "font_sync_terminal" }, "终端字体与全局同步", true);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "终端字体与全局同步", "开启时终端跟随上面的全局字体、字号与渲染设置。", control));
    }
    if (matchesFontField(query, "font_weight", "基准字重", "仅显示当前字体支持的字重；切换字体时保留可用字重，否则自动使用常规字重或首个可用字重。")) {
        const supported = @import("../appearance_font.zig").supportedWeights(c.model.value.ui.font_family);
        if (supported.variable) |range| {
            const current = @backingInt(@import("../appearance_font.zig").parseWeight(c.model.value.ui.font_weight) orelse .regular);
            const weight = try sliderRow(cx, bound, "基准字重", .{ .section = "ui", .key = "font_weight" }, @floatFromInt(current), @floatFromInt(range.min), @floatFromInt(range.max), 1);
            try section.body.appendChild(cx.allocator, weight.row);
            try section.body.appendChild(cx.allocator, weight.field.error_box);
            var range_buffer: [128]u8 = undefined;
            try section.body.appendChild(cx.allocator, try ui.textStyled(cx, S.note, try owned(bound.scope, try std.fmt.bufPrint(&range_buffer, "支持连续字重 · {d}–{d}", .{ range.min, range.max }))));
        } else {
            var options: [9]Option = undefined;
            for (supported.slice(), 0..) |weight, i| {
                options[i] = .{ .label = weight.label(), .value = @tagName(weight) };
            }
            const selected_weight: @import("../appearance_font.zig").Weight = @import("../appearance_font.zig").parseWeight(c.model.value.ui.font_weight) orelse .regular;
            const weight_label = selected_weight.label();
            const weight = try chooser(cx, bound, .{ .section = "ui", .key = "font_weight" }, if (supported.len == 0) "暂无可用字重" else weight_label, options[0..supported.len], 220, 320, 10, 6, 30);
            try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "基准字重", "仅显示当前字体支持的字重；切换字体时保留可用字重，否则自动使用常规字重或首个可用字重。", weight));
        }
    }
    if (matchesFontField(query, "line_height", "行高倍率", "")) {
        const line = try Field.create(cx, bound, .{ .section = "ui", .key = "line_height" }, 220, 32);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "行高倍率", null, line.input.node));
        try section.body.appendChild(cx.allocator, line.error_box);
    }
    if (matchesFontField(query, "letter_spacing", "字距", "")) {
        const spacing = try sliderRow(cx, bound, "字距", .{ .section = "ui", .key = "letter_spacing" }, c.model.value.ui.letter_spacing, -1, 4, 0.25);
        try section.body.appendChild(cx.allocator, spacing.row);
        try section.body.appendChild(cx.allocator, spacing.field.error_box);
    }
    for ([_]struct { key: []const u8, label: []const u8 }{
        .{ .key = "font_smoothing", .label = "字体平滑" },
        .{ .key = "text_linear_correction", .label = "线性抗锯齿校正" },
        .{ .key = "font_ligatures", .label = "字体连字" },
        .{ .key = "minimum_contrast", .label = "增强文本对比度" },
        .{ .key = "force_theme_palette", .label = "强制主题色板" },
        .{ .key = "use_display_p3", .label = "Display P3 广色域" },
    }) |field| {
        if (matchesFontField(query, field.key, field.label, "")) {
            const control = try toggle(cx, bound, .{ .section = "ui", .key = field.key }, field.label, false);
            try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, field.label, null, control));
        }
    }
    try section.body.appendChild(cx.allocator, try cursorField(cx, bound));
    try section.body.appendChild(cx.allocator, try FontPreview.mount(cx, bound, section.heading.summary));
    const status = try ui.textStyled(cx, S.errorNote, "");
    status.meta.ownership.meta.test_id = "settings.font.status";
    status.setDisplay(.none);
    bound.font_status_label = status;
    try section.body.appendChild(cx.allocator, status);
    bound.refreshFooter();
    return section.root;
}

const FontChoice = struct {
    bound: *binding.Binding,
    selected: *ui.Signal(?[]const u8),
    options: []ui.widgets.SelectOption = &.{},
    fn cleanup(self: *FontChoice) void {
        self.bound.scope.allocator.free(self.options);
        self.bound.scope.allocator.destroy(self);
    }
    fn propose(self: *FontChoice, value: ?[]const u8) void {
        // Search clearing is a proposal, not a font change. Keeping the saved
        // choice here lets Escape restore the selected label without a rebuild.
        if (value != null) self.selected.set(value);
    }
    fn change(self: *FontChoice, selected: ?[]const u8) void {
        const family = selected orelse return; // Typing only filters; it does not edit the draft.
        if (disabled(self.bound)) return;
        if (std.mem.eql(u8, family, "custom")) {
            if (self.bound.hooks.appearance) |host| {
                host.custom_font_edit = true;
                host.focus_custom_font = true;
            }
        } else {
            self.bound.controller.editKey("ui", "font_family", .{ .text = family }) catch return;
            if (self.bound.hooks.appearance) |host| host.send(.validate_font);
            self.bound.valuesChanged();
        }
        changed(self.bound);
    }
};

fn fontSourceIcon(family: []const u8) ui.SvgAsset {
    const fonts = @import("../appearance_font.zig");
    return if (fonts.isBundled(family)) ui.icons.package else if (fonts.isInstalled(family)) ui.icons.monitor else ui.icons.triangle_alert;
}

fn fontChooser(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const fonts = @import("../appearance_font.zig");
    // Any valid edit replaces the controller's snapshot while this Select can
    // remain mounted. Optional-slice Signals and Select options borrow bytes.
    const selected = try owned(bound.scope, bound.controller.model.value.ui.font_family);
    const state = try bound.scope.allocator.create(FontChoice);
    state.* = .{ .bound = bound, .selected = try bound.scope.createSignal(?[]const u8, selected) };
    try bound.scope.onCleanup(FontChoice, state, FontChoice.cleanup);
    var installed = try fonts.installedMonospaceFamilies(bound.scope.allocator);
    defer installed.deinit();
    state.options = try bound.scope.allocator.alloc(ui.widgets.SelectOption, fonts.families.len + installed.names.len + 2);
    var found = false;
    var count: usize = 0;
    for (fonts.families) |family| {
        // Suggestions only establish ordering; unavailable fonts are not choices.
        if (!fonts.isBundled(family) and !fonts.isInstalled(family)) continue;
        found = found or std.mem.eql(u8, selected, family);
        state.options[count] = .{ .value = family, .label = family, .icon = fontSourceIcon(family), .test_id = try id(bound.scope, "settings.option.font_family.", family) };
        count += 1;
    }
    for (installed.names) |family| {
        var duplicate = false;
        for (state.options[0..count]) |option| duplicate = duplicate or std.mem.eql(u8, family, option.value);
        if (duplicate) continue;
        const name = try owned(bound.scope, family);
        state.options[count] = .{ .value = name, .label = name, .icon = fontSourceIcon(name), .test_id = try id(bound.scope, "settings.option.font_family.", name) };
        found = found or std.mem.eql(u8, selected, family);
        count += 1;
    }
    // Retain a saved/custom family even after uninstalling it, so its identity
    // and explicit preview fallback stay visible until the user changes it.
    if (!found) {
        state.options[count] = .{ .value = selected, .label = selected, .icon = fontSourceIcon(selected), .test_id = try id(bound.scope, "settings.option.font_family.", selected) };
        count += 1;
    }
    state.options[count] = .{ .value = "custom", .label = "自定义字体…", .icon = ui.icons.plus, .test_id = "settings.option.font_family.custom" };
    count += 1;
    const result = try ui.widgets.Select(.{ .options = state.options[0..count], .value = ui.split(state.selected, cx.on(FontChoice, state, FontChoice.propose)), .width = S.g.font_control_width, .max_dropdown_height = @as(f32, 240), .searchable = true, .virtualize = true, .placeholder = "搜索字体…", .disabled = disabled(bound), .on_change = cx.on(FontChoice, state, FontChoice.change) }).mount(bound.scope, cx);
    // Keep the font selector wider than the other input fields.
    result.wrapper.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .flex_shrink = 0, .min_width = 0 });
    var trigger_style = S.base.fieldControl(undefined);
    trigger_style.width = .{ .px = S.g.font_control_width };
    result.trigger.setStyleInline(cx.allocator, trigger_style);
    result.trigger.meta.ownership.meta.test_id = "settings.field.font_family";
    result.panel.meta.ownership.meta.test_id = "settings.font.options";
    if (result.search_input) |input| input.meta.ownership.meta.test_id = "settings.font.search";
    S.base.tuneSelect(result);
    try result.scope.createEffect(.{ .chrome = result.chrome, .publication = try cx.themeSignal(bound.scope) }, struct {
        fn paint(args: anytype) void {
            _ = args.publication.get();
            args.chrome.setBackground(S.theme.current().overlay);
        }
    }.paint);
    if (result.open) |open| try bound.registerTooltip(open);
    return result.wrapper;
}

const cursor_options = [_]ui.widgets.checkbox.RadioOption{
    .{ .value = "block", .label = "方块", .test_id = "settings.option.cursor_style.block" },
    .{ .value = "bar", .label = "竖线", .test_id = "settings.option.cursor_style.bar" },
    .{ .value = "underline", .label = "下划线", .test_id = "settings.option.cursor_style.underline" },
};
const CursorSelect = struct {
    bound: *binding.Binding,
    fn cleanup(self: *CursorSelect) void {
        self.bound.scope.allocator.destroy(self);
    }
    fn change(self: *CursorSelect, value: []const u8) void {
        if (disabled(self.bound)) return;
        self.bound.controller.editKey("ui", "cursor_style", .{ .text = value }) catch return;
        self.bound.valuesChanged();
        changed(self.bound);
    }
};
fn cursorShape(cx: *ui.Cx, value: []const u8) !*ui.Node {
    return ui.box(cx, .{ .width = .{ .px = if (std.mem.eql(u8, value, "bar")) 2 else 9 }, .height = .{ .px = if (std.mem.eql(u8, value, "underline")) 2 else 16 }, .background = S.theme.current().accent_ink, .flex_shrink = 0, .align_self = if (std.mem.eql(u8, value, "underline")) .end else .center }, .{});
}
fn cursorField(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const row = try ui.boxStyled(cx, S.row, .{});
    row.setStyleInline(cx.allocator, .{ .min_height = 38, .padding = ui.Padding.ZERO });
    const labels = try ui.boxStyled(cx, S.labelGroup, .{});
    try labels.appendChild(cx.allocator, try ui.textStyled(cx, S.label, "光标样式"));
    labels.setStyleInline(cx.allocator, .{ .direction = .row, .align_items = .center, .gap = 4 });
    try labels.appendChild(cx.allocator, try controls.inlineHint(cx, bound, "settings.appearance.help.cursor_style", "选择形状，在下方终端中查看。", ui.icons.circle_help, S.theme.current().fg_2));
    try row.appendChild(cx.allocator, labels);
    const select = try bound.scope.allocator.create(CursorSelect);
    select.* = .{ .bound = bound };
    try bound.scope.onCleanup(CursorSelect, select, CursorSelect.cleanup);
    const group = try ui.widgets.RadioGroup(.{ .options = &cursor_options, .value = @as(?[]const u8, bound.controller.model.value.ui.cursor_style), .horizontal = true, .disabled = disabled(bound), .on_change = cx.on(CursorSelect, select, CursorSelect.change) }).mount(bound.scope, cx);
    group.setStyleInline(cx.allocator, .{ .width = .{ .px = 220 }, .height = .{ .px = 38 }, .direction = .row, .gap = 12, .align_items = .center, .flex_shrink = 0 });
    group.meta.ownership.meta.test_id = "settings.field.cursor_style";
    for (group.children.items, cursor_options) |radio, option| {
        const selected = std.mem.eql(u8, option.value, bound.controller.model.value.ui.cursor_style);
        radio.setStyleInline(cx.allocator, .{ .height = .{ .px = 38 }, .gap = 8, .align_items = .center, .flex_shrink = 0 });
        const circle = radio.children.items[0];
        circle.setStyleInline(cx.allocator, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .background = if (selected) S.theme.current().action_accent else S.theme.current().well, .border = .{ .width = if (selected) 0 else 1, .color = S.theme.current().well_border, .radius = 9 } });
        const label = radio.children.items[1];
        if (label.getText()) |old| {
            var props = old;
            props.font_size = 11;
            props.color = S.theme.current().fg_1;
            label.setText(props);
        }
    }
    try Responsive.mount(cx, bound.scope, group, 220, 210);
    try row.appendChild(cx.allocator, group);
    return row;
}
const FontPreview = struct {
    const Ink = union(enum) { foreground, ansi: u4, rgb: ui.Color };
    const Run = struct {
        text: []const u8,
        id: []const u8,
        ink: Ink = .foreground,
        bold: bool = false,
        italic: bool = false,
    };
    const samples = .{
        [_]Run{
            .{ .text = "~/zerowork main $ ", .id = "prompt", .ink = .{ .ansi = 6 } },
            .{ .text = "zig build test", .id = "command" },
        },
        [_]Run{
            .{ .text = "warning: ", .id = "warning", .ink = .{ .ansi = 3 }, .italic = true },
            .{ .text = "deprecated => ", .id = "diagnostic", .ink = .{ .rgb = ui.Color.rgb(116, 123, 141) } },
            .{ .text = "exit 1", .id = "error", .ink = .{ .ansi = 1 }, .bold = true },
        },
        [_]Run{
            .{ .text = "All 80 themes passed!", .id = "success", .ink = .{ .ansi = 2 }, .bold = true },
            .{ .text = " (1.24 sec) · 中文", .id = "multilingual" },
        },
    };
    const run_count = samples[0].len + samples[1].len + samples[2].len;
    const PreviewPalette = struct {
        background: ui.Color,
        border: ui.Color,
        foreground: ui.Color,
        cursor: ui.Color,
        ansi: [16]ui.Color,
        p3: bool,

        fn init(record: ?*const themes.Record, p3_enabled: bool) PreviewPalette {
            const c = S.theme.baseColors();
            const fallback_ansi = [16]ui.Color{
                c.terminal, c.danger,     c.ok,     c.warn,     c.accent, c.accent, c.accent_ink, c.fg_2,
                c.fg_3,     c.danger_ink, c.ok_ink, c.warn_ink, c.accent, c.accent, c.accent_ink, c.fg_1,
            };
            const current = record orelse return .{ .background = c.terminal, .border = c.border, .foreground = c.fg_1, .cursor = c.accent_ink, .ansi = fallback_ansi, .p3 = false };
            const source = current.theme;
            if (p3_enabled) if (source.display_p3) |wide| {
                var ansi: [16]ui.Color = undefined;
                for (&ansi, wide.ansi) |*color, value| color.* = terminal_surface.p3Color(value, 255);
                return .{
                    .background = terminal_surface.p3Color(wide.bg, 255),
                    .border = terminal_colors.toDisplayP3(rgba(current.ui_tokens.border)).withAlpha(255),
                    .foreground = terminal_surface.p3Color(wide.fg, 255),
                    .cursor = terminal_surface.p3Color(wide.cursor, 255),
                    .ansi = ansi,
                    .p3 = true,
                };
            };
            var ansi: [16]ui.Color = undefined;
            for (&ansi, source.ansi) |*color, value| color.* = rgba(value).withAlpha(255);
            return .{
                .background = rgba(source.bg).withAlpha(255),
                .border = rgba(current.ui_tokens.border).withAlpha(255),
                .foreground = rgba(source.fg).withAlpha(255),
                .cursor = rgba(source.cursor).withAlpha(255),
                .ansi = ansi,
                .p3 = false,
            };
        }
    };
    const PaintState = struct {
        palette: PreviewPalette,
        rendering: terminal_surface.TextRendering,
        font_size: f32,
        line_height: f32,
        spacing: f32,
        weight: u16,
        family: u16,
        width: f32,
        scale: f32,
        cursor: enum { block, bar, underline },
    };

    bound: *binding.Binding,
    root: *ui.Node,
    summary: *ui.Node,
    rows: [samples.len]*ui.Node = undefined,
    runs: [run_count]*ui.Node = undefined,
    caret: *ui.Node = undefined,
    previous: ?PaintState = null,
    target_p3: bool = false,
    epoch_ms: f64,
    cursor_visible: bool = true,

    fn mount(cx: *ui.Cx, bound: *binding.Binding, summary: *ui.Node) !*ui.Node {
        const root = try ui.box(cx, S.terminalPreview(), .{});
        root.meta.ownership.meta.test_id = "settings.font.preview";
        const scroll = try ui.widgets.ScrollArea(.{ .direction = .both, .rubber_band_x = false, .rubber_band_y = false, .padding = ui.Padding.all(10) }).mount(bound.scope, cx);
        scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0 });
        scroll.content.setStyleInline(cx.allocator, .{ .min_width = 0, .gap = 0, .direction = .column });
        try root.appendChild(cx.allocator, scroll.container);
        const self = try bound.scope.createState(FontPreview, .{ .bound = bound, .root = root, .summary = summary, .epoch_ms = cx.eventTimeMs() });
        var n: usize = 0;
        inline for (samples, 0..) |line, i| {
            const row = try ui.box(cx, .{ .width = .{ .fit = .{} }, .direction = .row, .align_items = .center, .flex_shrink = 0 }, .{});
            row.meta.ownership.meta.test_id = "settings.font.preview.line." ++ std.fmt.comptimePrint("{d}", .{i});
            self.rows[i] = row;
            inline for (line) |run| {
                const text = try ui.text(cx, run.text, .{});
                text.style.flex_shrink = 0;
                text.meta.ownership.meta.test_id = "settings.font.preview." ++ run.id;
                try row.appendChild(cx.allocator, text);
                self.runs[n] = text;
                n += 1;
            }
            if (i == 0) {
                self.caret = try ui.box(cx, .{ .flex_shrink = 0 }, .{});
                self.caret.meta.ownership.meta.test_id = "settings.font.preview.caret";
                try row.appendChild(cx.allocator, self.caret);
            }
            try scroll.content.appendChild(cx.allocator, row);
        }
        try cx.addAfterLayoutHook(self, afterLayout);
        errdefer cx.removeAfterLayoutHook(self);
        try bound.scope.onCleanup(FontPreview, self, unregister);
        bound.refresh_font_preview = cx.on(FontPreview, self, refresh);
        self.refresh();
        return root;
    }

    fn unregister(self: *FontPreview) void {
        self.bound.cx.removeAfterLayoutHook(self);
    }

    fn refresh(self: *FontPreview) void {
        const cx = self.bound.cx;
        const setting = self.bound.controller.model.value.ui;
        const host = self.bound.hooks.appearance;
        const record = if (host) |h| h.registry.get(setting.theme) else null;
        const status: @import("../appearance_ui_context.zig").FontStatus = if (host) |h| if (h.font_status) |read| read(h.context) else .{} else .{};
        const size: f32 = @floatFromInt(setting.font_size);
        const next: PaintState = .{
            .palette = .init(record, setting.use_display_p3 and cx.window_display_p3),
            .rendering = terminal_surface.TextRendering.fromSettings(setting),
            .font_size = size,
            .line_height = setting.line_height,
            .spacing = setting.letter_spacing,
            .weight = @backingInt(appearance_font.parseWeight(setting.font_weight) orelse .regular),
            .family = status.family_id,
            .width = status.cell_width,
            .scale = cx.window_scale,
            .cursor = std.meta.stringToEnum(@FieldType(PaintState, "cursor"), setting.cursor_style) orelse .bar,
        };
        self.target_p3 = cx.window_display_p3;
        var label_buffer: [256]u8 = undefined;
        if (std.fmt.bufPrint(&label_buffer, "{s} · {d} pt", .{ setting.font_family, setting.font_size })) |summary| {
            if (self.summary.getText()) |text| if (!std.mem.eql(u8, text.content, summary)) self.summary.setTextContent(cx.allocator, summary) catch {};
        } else |_| {}
        if (self.previous) |prev| if (std.meta.eql(prev, next)) return;
        self.previous = next;

        const measured = if (next.width > 0) next.width else blk: {
            const run = cx.text.shapeText(.{ .text = "M", .font_family = status.actual_family, .font_family_id = next.family, .font_size = size, .font_weight = next.weight, .use_monospace = next.family == 0 }) catch break :blk size * 0.6;
            break :blk run.total_advance;
        };
        const advance = terminal_surface.snapToPhysicalPixel(appearance_font.cellAdvance(measured, next.spacing), next.scale);
        const pitch = terminal_surface.snapToPhysicalPixel(size * next.line_height, next.scale);
        const p = next.palette;
        const nearest: ?terminal_colors.Palette = if (!next.rendering.force_theme_palette) null else if (p.p3) .initDisplayP3(p.ansi) else .init(p.ansi);
        self.root.setPaintDisplayP3(p.p3);
        self.root.setBackground(p.background);
        self.root.setBorderColor(p.border);
        var n: usize = 0;
        inline for (samples, 0..) |line, i| {
            self.rows[i].setStyleInline(cx.allocator, .{ .height = .{ .px = pitch } });
            inline for (line) |run| {
                const node = self.runs[n];
                var props = node.getText().?;
                props.font_size = size;
                props.line_height = pitch / size;
                props.font_weight = if (run.bold) @min(@as(u16, 900), next.weight +| 300) else next.weight;
                props.font_family = next.family;
                props.use_monospace_font = next.family == 0;
                props.use_italic_font = run.italic;
                props.monospace_char_width = advance;
                props.display_p3 = p.p3;
                props.selectable = false;
                const raw = switch (run.ink) {
                    .foreground => p.foreground,
                    .ansi => |index| p.ansi[index],
                    .rgb => |color| if (p.p3) terminal_colors.toDisplayP3(color) else color,
                };
                const mapped = if (run.ink != .foreground and nearest != null) nearest.?.closest(raw) else raw;
                props.color = terminal_colors.ensureContrast(mapped, p.background, next.rendering.minimum_contrast, p.p3);
                next.rendering.apply(&props, p.background);
                node.setText(props);
                n += 1;
            }
        }
        self.caret.setPaintDisplayP3(p.p3);
        self.caret.setBackground(p.cursor);
        self.caret.setStyleInline(cx.allocator, .{
            .width = .{ .px = if (next.cursor == .bar) 2 else advance },
            .height = .{ .px = if (next.cursor == .underline) 2 else pitch },
            .align_self = if (next.cursor == .underline) .end else .center,
        });
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *FontPreview = @ptrCast(@alignCast(raw));
        const cx = self.bound.cx;
        if (self.target_p3 != cx.window_display_p3 or self.previous.?.scale != cx.window_scale) {
            self.refresh();
            return .needs_layout;
        }
        const visible_bounds = self.root.globalRect();
        var ancestor: ?*ui.Node = self.root;
        while (ancestor) |node| : (ancestor = node.parent) {
            if (node.style.display == .none) return .done;
            if (node.style.overflow_hidden or node.style.overflow == .hidden) {
                const clip = node.globalRect();
                if (visible_bounds.x >= clip.x + clip.w or visible_bounds.x + visible_bounds.w <= clip.x or visible_bounds.y >= clip.y + clip.h or visible_bounds.y + visible_bounds.h <= clip.y) return .done;
            }
        }
        const elapsed = @max(@as(f64, 0), cx.eventTimeMs() - self.epoch_ms);
        const steady = cx.reduced_motion or ui.a11y.preferences.reduceMotion();
        const visible = steady or @mod(@floor(elapsed / 550), 2) == 0;
        if (visible != self.cursor_visible) {
            self.cursor_visible = visible;
            self.caret.setOpacity(if (visible) 1 else 0);
        }
        if (!steady) cx.scheduleRedrawAfterNs(@intFromFloat(@max(@as(f64, 1), 550 - @mod(elapsed, 550)) * std.time.ns_per_ms));
        return .done;
    }
};

const ToggleEdit = struct {
    bound: *binding.Binding,
    key: binding.Key,
    checked: *ui.Signal(bool),
    rebuild: bool,

    fn change(self: *ToggleEdit, next: bool) void {
        const c = self.bound.controller;
        if (disabled(self.bound)) {
            self.checked.set(!next);
            return;
        }
        const current = values.read(c.model.value, self.key.section, self.key.key).?;
        const value: values.Value = if (current == .decimal) .{ .decimal = if (next) 4.5 else 1 } else .{ .boolean = next };
        c.editKey(self.key.section, self.key.key, value) catch {
            self.checked.set(isChecked(current));
            return;
        };
        self.bound.valuesChanged();
        if (self.rebuild) changed(self.bound);
    }
    fn isChecked(value: values.Value) bool {
        return switch (value) {
            .decimal => |ratio| ratio > 1,
            .boolean => |checked| checked,
            else => unreachable,
        };
    }
};

fn toggle(cx: *ui.Cx, bound: *binding.Binding, key: binding.Key, label: []const u8, rebuild: bool) !*ui.Node {
    const value = values.read(bound.controller.model.value, key.section, key.key).?;
    const checked = try bound.scope.createSignal(bool, ToggleEdit.isChecked(value));
    const action = try bound.scope.createState(ToggleEdit, .{ .bound = bound, .key = key, .checked = checked, .rebuild = rebuild });
    const node = try S.base.glassToggle(cx, bound.scope, checked, bound.appearance_disabled, label, cx.on(ToggleEdit, action, ToggleEdit.change));
    node.meta.ownership.meta.test_id = try id(bound.scope, "settings.toggle.", key.key);
    return node;
}

fn aidsSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const section = try card(cx, bound, "终端与工作区", "辅助显示、回滚缓冲与侧栏", ui.icons.terminal, 3, "settings.appearance.aids");
    for ([_]struct { label: []const u8, key: binding.Key, help: ?[]const u8 }{
        .{ .label = "时间戳侧栏", .key = .{ .section = "ui", .key = "timestamp_gutter" }, .help = "显示输出时间，不包含在复制的终端内容中。" },
        .{ .label = "命令信息", .key = .{ .section = "ui", .key = "command_info" }, .help = "在命令首行右缘显示 AI、返回码和运行时间；鼠标悬停在命令上时隐藏，不会包含在复制的内容中。仅本地终端和 SSH，主机高级选项可覆盖。" },
        .{ .label = "应用命令补全", .key = .{ .section = "completion", .key = "enabled" }, .help = null },
        .{ .label = "输入行相对高亮", .key = .{ .section = "ui", .key = "input_line_highlight" }, .help = null },
        .{ .label = "默认隐藏侧栏", .key = .{ .section = "ui", .key = "sidebar_collapsed" }, .help = "保存侧栏显示偏好；⌘B 随时显示或隐藏。" },
        .{ .label = "内边距填充", .key = .{ .section = "ui", .key = "padding_fill" }, .help = null },
        .{ .label = "复制闪光", .key = .{ .section = "ui", .key = "copy_pulse" }, .help = null },
        .{ .label = "平滑滚动", .key = .{ .section = "ui", .key = "smooth_scroll" }, .help = null },
    }) |field| {
        const control = try ui.box(cx, .{ .width = .{ .fit = .{} }, .height = .{ .fit = .{} }, .direction = .row, .align_items = .center, .justify = .end, .flex_shrink = 0 }, .{});
        try control.appendChild(cx.allocator, try toggle(cx, bound, field.key, field.label, true));
        const row = try fieldRow(cx, bound, field.label, field.help, control);
        row.setStyleInline(cx.allocator, .{ .min_height = 42 });
        try section.body.appendChild(cx.allocator, row);
    }
    const limit = try Field.create(cx, bound, .{ .section = "ui", .key = "scrollback_limit" }, 120, 32);
    try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "终端最大显示行数", "默认 25000 行；0 表示不限制。同步应用到已打开的本地终端和继承全局配置的 SSH 终端。", limit.input.node));
    try section.body.appendChild(cx.allocator, limit.error_box);
    if (bound.hooks.appearance) |h| if (h.registry.get(bound.controller.model.value.ui.theme)) |record| try section.body.appendChild(cx.allocator, try miniPreview(cx, record, bound.controller.model.value.ui.timestamp_gutter, bound.controller.model.value.ui.input_line_highlight, bound.controller.model.value.ui.sidebar_collapsed));
    return section.root;
}

const surface_preferences_terms = @import("../settings_search.zig").surface_preferences_terms ++ " 顶栏工具 常驻 悬停显示 toolbar_behavior";
const Segment = struct { label: []const u8, value: []const u8 };
const PreferenceGroup = struct {
    choices: [4]?*PreferenceChoice = .{ null, null, null, null },
    count: usize = 0,
};
const PreferenceChoice = struct {
    bound: *binding.Binding,
    key: binding.Key,
    value: []const u8,
    button: *ui.Node = undefined,
    base_signal: ?*ui.Signal(S.ButtonStyle) = null,
    hover_signal: ?*ui.Signal(?ui.BoxStyle) = null,
    group: ?*PreferenceGroup = null,

    fn activate(self: *PreferenceChoice) void {
        if (disabled(self.bound)) return;
        const track = self.button.parent orelse return;
        self.bound.controller.editKey(self.key.section, self.key.key, .{ .text = self.value }) catch return;
        const material = std.mem.eql(u8, self.key.key, "surface_style");
        if (self.group) |group| {
            for (group.choices[0..group.count]) |maybe_choice| {
                const choice = maybe_choice orelse continue;
                const selected = choice == self;
                paintPreferenceChoice(choice.button, self.bound.cx.allocator, selected, material);
                if (choice.base_signal) |sig| sig.set(preferenceSegmentStyle(selected));
                if (choice.hover_signal) |sig| sig.set(preferenceSegmentHover(selected));
            }
        } else {
            for (track.children.items) |child| paintPreferenceChoice(child, self.bound.cx.allocator, child == self.button, material);
        }
        self.bound.valuesChanged();
    }
};

fn preferenceSegmentStyle(selected: bool) S.ButtonStyle {
    return .{
        .width = .{ .grow = .{} },
        .height = .{ .px = browser.filter_height },
        .padding = .{ .left = 3, .right = 3 },
        // Same coat as paintSegment paints: a theme replay re-applies this base
        // style, so a raw selection fill would drop the glass thumb.
        .background = if (selected) @import("../../ui/search_glass.zig").readableCoat(S.theme.popupSelection(), 225) else ui.Color.TRANSPARENT,
        .font_size = 11,
        .font_weight = if (selected) 600 else 400,
        .text_color = if (selected) S.theme.current().fg_1 else S.theme.current().fg_2,
        .corner_radius = browser.filter_height / 2,
        .border_width = if (selected) S.theme.glassRimWidth() else 0,
        .border_color = if (selected) S.theme.glassRim() else ui.Color.TRANSPARENT,
    };
}

fn preferenceSegmentHover(selected: bool) ?ui.BoxStyle {
    return .{ .background = if (selected) S.theme.states().selected_hover else S.theme.states().hover };
}

fn paintPreferenceChoice(button: *ui.Node, allocator: std.mem.Allocator, selected: bool, material: bool) void {
    if (button.behavior.interaction.a11y) |*access| {
        access.selected = selected;
        access.pressed = selected;
    }
    if (material) {
        button.setStyleInline(allocator, S.materialChoicePaint(selected));
    } else {
        browser.paintSegment(button, allocator, selected);
    }
}

fn surfacePreferences(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    // These preferences live in the same card as every other settings section:
    // a bare column made this block read as ungrouped chrome above the cards.
    const section = try card(cx, bound, "外观材质", "", ui.icons.palette, 4, "settings.appearance.surface");
    section.header.setStyleInline(cx.allocator, .{ .min_height = 50 });
    try section.body.appendChild(cx.allocator, try materialChoices(cx, bound));
    try section.body.appendChild(cx.allocator, try preferenceRow(cx, bound, "界面密度", .{ .section = "ui", .key = "density" }, &.{
        .{ .label = "舒展", .value = "comfortable" },
        .{ .label = "紧凑", .value = "compact" },
    }));
    try section.body.appendChild(cx.allocator, try preferenceRow(cx, bound, "顶栏工具", .{ .section = "ui", .key = "toolbar_behavior" }, &.{
        .{ .label = "常驻", .value = "always" },
        .{ .label = "悬停显示", .value = "on_hover" },
    }));
    return section.root;
}

fn materialChoices(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const settings = bound.controller.model.value.ui;
    const group = try ui.boxStyled(cx, S.column, .{});
    try group.appendChild(cx.allocator, try ui.textStyled(cx, S.label, "材质风格"));
    const track = try ui.box(cx, .{ .width = .fill(), .min_width = 0, .direction = .row, .gap = 8, .flex_shrink = 0 }, .{});
    track.meta.ownership.meta.test_id = "settings.field.surface_style";
    const tokens = if (bound.hooks.appearance) |host| if (host.registry.get(settings.theme)) |record| record.ui_tokens else themes.builtinTokens(settings.theme) else themes.builtinTokens(settings.theme);
    inline for ([_]S.theme.SurfaceStyle{ .modern, .blend_theme, .use_theme }, [_][]const u8{ "现代玻璃", "融合主题", "原始主题" }) |style, label| {
        const action = try bound.scope.createState(PreferenceChoice, .{ .bound = bound, .key = .{ .section = "ui.materials", .key = "surface_style" }, .value = @tagName(style) });
        const btn = try ui.widgets.Button(.{
            .a11y_label = label,
            .variant = .ghost,
            .disabled = bound.appearance_disabled,
            .on_click = cx.on(PreferenceChoice, action, PreferenceChoice.activate),
            .base_style = S.materialChoice(),
        }).mount(bound.scope, cx);
        btn.meta.ownership.meta.test_id = "settings.segment.surface_style." ++ @tagName(style);
        action.button = btn;
        for (btn.children.items) |child| child.setDisplay(.none);
        btn.setStyleInline(cx.allocator, .{ .direction = .column, .align_items = .stretch, .justify = .center, .gap = 6, .min_width = 0 });
        const sample = try materialThumbnail(cx, tokens, style);
        sample.meta.ownership.meta.test_id = "settings.material.sample." ++ @tagName(style);
        try btn.appendChild(cx.allocator, sample);
        const caption = try ui.textStyled(cx, S.label, label);
        caption.style.width = .fill();
        if (caption.getText()) |props| {
            var centered = props;
            centered.text_align = .center;
            caption.setText(centered);
        }
        try btn.appendChild(cx.allocator, caption);
        paintPreferenceChoice(btn, cx.allocator, settings.materials.surface_style == style, true);
        try track.appendChild(cx.allocator, btn);
    }
    try group.appendChild(cx.allocator, track);
    return group;
}

fn materialThumbnail(cx: *ui.Cx, tokens: themes.UiTokens, mode: S.theme.SurfaceStyle) !*ui.Node {
    const palette = S.materialPreviewColors(tokens, mode);
    const window = try ui.box(cx, .{
        .width = .fill(),
        .height = .{ .px = 52 },
        .flex_shrink = 0,
        .direction = .column,
        .padding = ui.Padding.all(5),
        .gap = 4,
        .background = palette.window,
        .border = .{ .width = 1, .radius = 6, .color = palette.edge },
        .overflow = .hidden,
    }, .{});
    const toolbar = try ui.box(cx, .{
        .width = .fill(),
        .height = .{ .px = 9 },
        .direction = .row,
        .gap = 3,
        .align_items = .center,
        .padding = .{ .left = 3 },
        .background = palette.toolbar,
        .border = .{ .radius = palette.radius },
    }, .{});
    try toolbar.appendChild(cx.allocator, try ui.box(cx, .{ .width = .{ .px = 4 }, .height = .{ .px = 4 }, .background = palette.ink, .border = .{ .radius = 2 } }, .{}));
    try toolbar.appendChild(cx.allocator, try ui.box(cx, .{ .width = .pct(34), .height = .{ .px = 3 }, .background = palette.accent, .border = .{ .radius = 1.5 } }, .{}));
    try window.appendChild(cx.allocator, toolbar);

    const body = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = 4 }, .{});
    for ([_]bool{ true, false }) |sidebar| {
        const panel = try ui.box(cx, .{
            .width = if (sidebar) .pct(30) else .{ .grow = .{} },
            .height = .fill(),
            .direction = .column,
            .gap = 3,
            .padding = ui.Padding.all(4),
            .background = if (sidebar) palette.sidebar else palette.terminal,
            .border = .{ .radius = palette.radius, .width = if (mode == .use_theme) 0 else 0.75, .color = palette.edge },
        }, .{});
        for ([_]f32{ 66, 47, 55 }, 0..) |width, i| {
            try panel.appendChild(cx.allocator, try ui.box(cx, .{
                .width = .pct(width),
                .height = .{ .px = 2 },
                .background = if (i == 0 and !sidebar) palette.accent else palette.ink,
                .border = .{ .radius = 1 },
            }, .{}));
        }
        try body.appendChild(cx.allocator, panel);
    }
    try window.appendChild(cx.allocator, body);
    return window;
}

fn preferenceRow(cx: *ui.Cx, bound: *binding.Binding, label: []const u8, comptime key: binding.Key, comptime options: []const Segment) !*ui.Node {
    const chosen = values.read(bound.controller.model.value, key.section, key.key).?.text;
    const height = browser.filter_height + 4;
    var track_style = browser.segmentTrack();
    track_style.border.?.radius = height / 2;
    const track = try ui.box(cx, track_style.merge(.{
        .width = .{ .px = 220 },
        .height = .{ .px = height },
        .direction = .row,
        .align_items = .center,
        .padding = ui.Padding.all(2),
        .gap = 2,
        .flex_shrink = 0,
    }), .{});
    track.meta.ownership.meta.test_id = "settings.field." ++ key.key;
    const group = try bound.scope.createState(PreferenceGroup, .{ .count = options.len });
    inline for (options, 0..) |option, idx| {
        const selected = std.mem.eql(u8, option.value, chosen);
        const base_sig = try bound.scope.createSignal(S.ButtonStyle, preferenceSegmentStyle(selected));
        const hover_sig = try bound.scope.createSignal(?ui.BoxStyle, preferenceSegmentHover(selected));
        const action = try bound.scope.createState(PreferenceChoice, .{
            .bound = bound,
            .key = key,
            .value = option.value,
            .base_signal = base_sig,
            .hover_signal = hover_sig,
            .group = group,
        });
        group.choices[idx] = action;
        const btn = try ui.widgets.Button(.{
            .label = option.label,
            .variant = .ghost,
            .disabled = bound.appearance_disabled,
            .on_click = cx.on(PreferenceChoice, action, PreferenceChoice.activate),
            .base_style = base_sig,
            .hover_style = hover_sig,
        }).mount(bound.scope, cx);
        btn.meta.ownership.meta.test_id = "settings.segment." ++ key.key ++ "." ++ option.value;
        action.button = btn;
        paintPreferenceChoice(btn, cx.allocator, selected, false);
        try track.appendChild(cx.allocator, btn);
    }
    return fieldRow(cx, bound, label, null, track);
}

fn materialSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const c = bound.controller;
    const background = c.model.value.ui.materials.background;
    const summary = try std.fmt.allocPrint(bound.scope.allocator, "{s} · {s}", .{ if (background.enabled) @as([]const u8, "已开启") else "已关闭", if (background.path.len == 0) @as([]const u8, "未选择图片") else background.path });
    defer bound.scope.allocator.free(summary);
    const section = try card(cx, bound, "背景图片", summary, ui.icons.image, 1, "settings.appearance.materials");
    section.header.meta.ownership.meta.test_id = "settings.materials.header";
    const toggle_node = try toggle(cx, bound, .{ .section = "ui.materials.background", .key = "enabled" }, "开启背景图片", true);
    // The enable control is a sibling of the Accordion trigger. Its click must
    // not bubble into folding; both controls keep their stock keyboard handling.
    section.root.setStyleInline(cx.allocator, .{ .position = .relative });
    toggle_node.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .right = .{ .px = 16 }, .top = .{ .px = if (bound.controller.search_query.len != 0 or bound.controller.folded_sections & (@as(u64, 1) << 1) == 0) @as(f32, 15) else 22 } } });
    section.heading.accessory = toggle_node;
    try section.root.appendChild(cx.allocator, toggle_node);
    const root = section.body;
    if (!background.enabled) try root.appendChild(cx.allocator, try notice(cx, "背景图片已关闭。透明度和模糊仍对界面生效。", false));
    const image = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 62 }, .direction = .row, .align_items = .center, .gap = 10, .padding = .{ .top = 4, .bottom = 10 }, .flex_shrink = 0, .min_width = 0 }, .{});
    image.meta.ownership.meta.test_id = "settings.background.identity";
    const preview = try Click.create(bound.scope, bound, .preview_material, "");
    const preview_button = try ui.widgets.Button(.{ .a11y_label = "材质预览", .variant = .ghost, .disabled = bound.hooks.appearance == null or disabled(bound), .on_click = cx.on(Click, preview, Click.activate), .base_style = S.plainButton(72, 48, false) }).mount(bound.scope, cx);
    preview_button.setStyleInline(cx.allocator, .{ .width = .{ .px = 72 }, .height = .{ .px = 48 }, .padding = ui.Padding.ZERO, .flex_shrink = 0 });
    preview_button.meta.ownership.meta.test_id = "settings.materials.preview.open";
    // Retained last-good resources still serve failed replacements and the
    // committed window background; an explicitly removed draft has no thumbnail.
    if (background.path.len == 0) {
        try preview_button.appendChild(cx.allocator, try icon(cx, ui.icons.image, S.theme.current().fg_3));
    } else if (bound.hooks.appearance) |h| {
        if (h.mount_image) |mount| {
            try preview_button.appendChild(cx.allocator, try mount(h.context, cx, bound.scope, 72, 48));
        } else try preview_button.appendChild(cx.allocator, try icon(cx, ui.icons.image, S.theme.current().fg_3));
    } else try preview_button.appendChild(cx.allocator, try icon(cx, ui.icons.image, S.theme.current().fg_3));
    try image.appendChild(cx.allocator, preview_button);
    const identity = try ui.boxStyled(cx, S.column, .{});
    identity.style.gap = 2;
    identity.style.padding.right = 12;
    textFill(identity);
    const path = if (bound.hooks.appearance) |h| if (h.selected_image_path.len != 0) h.selected_image_path else background.path else background.path;
    const full_path = try owned(bound.scope, path);
    const tip = try ui.widgets.Tooltip(.{ .text = full_path, .open_delay_ms = 450 }).mount(bound.scope, cx);
    const name = try ui.text(cx, if (path.len == 0) if (background.source == .directory) "尚未选择目录" else "尚未选择图片" else std.fs.path.basename(path), .{ .font_size = 11.5, .font_weight = 500, .line_height = 18.0 / 11.5, .color = S.theme.current().fg_1 });
    textFill(name);
    name.meta.ownership.meta.test_id = "settings.background.filename";
    try tip.trigger.appendChild(cx.allocator, name);
    tip.wrapper.style.width = .fill();
    tip.trigger.style.width = .fill();
    try identity.appendChild(cx.allocator, tip.wrapper);
    var status_buffer: [512]u8 = undefined;
    const status: []const u8 = switch (c.background.state) {
        .loading => if (background.source == .directory) "正在准备首张图片…" else "正在读取与解码…",
        .missing => "文件已移动 · 草稿保留",
        .denied => "权限不足 · 草稿保留",
        .invalid => "图片无法解码 · 草稿保留",
        .failed => if (c.background.problem != null and c.background.problem.? == error.NoUsableImages) "目录中没有可用图片 · 草稿保留" else "图片准备失败 · 草稿保留",
        .empty => if (background.source == .directory) "选择图片或目录，目录仅使用当前层级" else if (path.len == 0) "选择一张图片或一个目录" else "等待准备图片",
        .ready => if (c.background.last_good) |good| if (good.playlist != null) try std.fmt.bufPrint(&status_buffer, "目录轮播 · {s}", .{std.fs.path.basename(if (bound.hooks.appearance) |h| if (!h.preview_active and h.runtime_image_path.len != 0 and good.matches(h.runtime.value.ui.materials.background)) h.runtime_image_path else good.selectedPath() else good.selectedPath())}) else try std.fmt.bufPrint(&status_buffer, "本地 · {d} × {d}", .{ good.image.width, good.image.height }) else "等待准备图片",
    };
    const status_text = try ui.text(cx, status, if (c.background.problem != null) S.errorNote(undefined) else S.note(undefined));
    status_text.meta.ownership.meta.test_id = "settings.background.state";
    try identity.appendChild(cx.allocator, status_text);
    try image.appendChild(cx.allocator, identity);
    const choose = try Click.create(bound.scope, bound, .choose_image, "");
    const choose_button = try ui.widgets.Button(.{ .label = if (path.len == 0) "选择背景" else "更换背景", .icon_asset = ui.icons.folder_open, .icon_size = @as(f32, 14), .variant = .secondary, .disabled = bound.hooks.appearance == null or disabled(bound), .on_click = cx.on(Click, choose, Click.activate), .base_style = S.control(93, 32), .hover_style = S.base.buttonHover() }).mount(bound.scope, cx);
    choose_button.meta.ownership.meta.test_id = "settings.background.choose";
    try image.appendChild(cx.allocator, choose_button);
    try image.appendChild(cx.allocator, try iconButton(cx, bound.scope, bound, .remove_image, "", ui.icons.trash, "移除背景图片", "settings.background.remove", 32, background.path.len == 0 or disabled(bound)));
    try root.appendChild(cx.allocator, image);
    if (background.source == .directory) {
        const rotation = try BackgroundPair.mount(cx, bound.scope);
        rotation.meta.ownership.meta.test_id = "settings.background.rotation_fields";
        const order = try chooser(cx, bound, .{ .section = "ui.materials.background", .key = "order" }, if (background.order == .random) "随机" else "顺序", &.{ .{ .label = "顺序", .value = "sequential" }, .{ .label = "随机", .value = "random" } }, 220, 100, 8, 4, 30);
        try rotation.appendChild(cx.allocator, try backgroundField(cx, bound, "轮播方式", "顺序按文件名排列；随机一轮内不重复。", order));
        var interval_buffer: [32]u8 = undefined;
        const interval = try chooser(cx, bound, .{ .section = "ui.materials.background", .key = "interval_minutes" }, try std.fmt.bufPrint(&interval_buffer, "{d} 分钟", .{background.interval_minutes}), &.{ .{ .label = "1 分钟", .value = "1" }, .{ .label = "5 分钟", .value = "5" }, .{ .label = "15 分钟", .value = "15" }, .{ .label = "30 分钟", .value = "30" }, .{ .label = "60 分钟", .value = "60" } }, 220, 200, 8, 4, 30);
        try rotation.appendChild(cx.allocator, try backgroundField(cx, bound, "切换间隔", null, interval));
        try root.appendChild(cx.allocator, rotation);
    }
    const positioning = try BackgroundPair.mount(cx, bound.scope);
    positioning.meta.ownership.meta.test_id = "settings.background.position_fields";
    const fit = try chooser(cx, bound, .{ .section = "ui.materials.background", .key = "fit" }, switch (background.fit) {
        .fill => "填充 · Fill",
        .fit => "适应 · Fit",
        .center => "居中 · Center",
        .tile => "平铺 · Tile",
    }, &.{ .{ .label = "填充 · Fill", .value = "fill" }, .{ .label = "适应 · Fit", .value = "fit" }, .{ .label = "居中 · Center", .value = "center" }, .{ .label = "平铺 · Tile", .value = "tile" } }, 176, 148, 8, 4, 30);
    try positioning.appendChild(cx.allocator, try backgroundField(cx, bound, "图片适配", null, fit));
    try positioning.appendChild(cx.allocator, try backgroundField(cx, bound, "图片对齐", null, try alignmentChooser(cx, bound)));
    try root.appendChild(cx.allocator, positioning);
    const sliders = try ui.boxStyled(cx, S.column, .{});
    sliders.style.gap = 0;
    const transparency = try sliderRow(cx, bound, "全局透明度", .{ .section = "ui.materials.background", .key = "transparency" }, background.transparency, 0, 100, 0.1);
    const blur = try sliderRow(cx, bound, "背景与浮层模糊", .{ .section = "ui.materials", .key = "blur_px" }, @floatFromInt(c.model.value.ui.materials.blur_px), 0, 96, 1);
    try sliders.appendChild(cx.allocator, transparency.row);
    try sliders.appendChild(cx.allocator, blur.row);
    try root.appendChild(cx.allocator, sliders);
    try root.appendChild(cx.allocator, transparency.field.error_box);
    try root.appendChild(cx.allocator, blur.field.error_box);
    if (background.path.len != 0) try root.appendChild(cx.allocator, try materialInlinePreview(cx, bound));
    return section.root;
}

fn materialInlinePreview(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const root = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 102 }, .position = .relative, .background = S.theme.current().well, .border = .{ .radius = 8 }, .overflow = .hidden, .overflow_hidden = true, .flex_shrink = 0 }, .{});
    root.meta.ownership.meta.test_id = "settings.background.preview";
    if (bound.hooks.appearance) |h| if (h.mount_material_preview) |mount| {
        const material = try mount(h.context, cx, bound.scope, 0, 102);
        material.meta.ownership.meta.test_id = "settings.background.preview.image";
        try root.appendChild(cx.allocator, material);
    };
    const title = try ui.textStyled(cx, S.note, "背景预览");
    title.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .left = .{ .px = 11 }, .top = .{ .px = 9 } }, .background = S.theme.current().overlay, .padding = .{ .left = 4, .right = 4 }, .border = .{ .radius = 4 } });
    try root.appendChild(cx.allocator, title);
    const code = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 10 }, .bottom = .{ .px = 10 } }, .direction = .column, .gap = 2, .background = S.theme.current().overlay, .padding = .{ .left = 8, .right = 8, .top = 6, .bottom = 6 }, .border = .{ .radius = 6 } }, .{});
    for ([_][]const u8{ "user@ZeroWork ~", "$ ssh prod-web-01" }) |line| try code.appendChild(cx.allocator, try ui.text(cx, line, .{ .font_size = 11.5, .use_monospace_font = true, .line_height = 17.0 / 11.5, .color = S.theme.current().fg_1 }));
    try root.appendChild(cx.allocator, code);
    // The tooltip wrapper is only a positioning shell: styling it would move the
    // button itself off the preview corner, so the shell stays transparent and
    // the button keeps its own reactive overlay chrome via previewActionStyle.
    const preview = try textActionWithStyle(cx, bound, .preview_material, "", "全窗口预览", "使用整个工作区预览当前材质草稿", "settings.materials.preview.full", false, disabled(bound), previewActionStyle);
    preview.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .right = .{ .px = 10 }, .top = .{ .px = 10 } }, .width = .{ .fit = .{} }, .height = .{ .fit = .{} }, .padding = .{}, .background = ui.Color.TRANSPARENT });
    try root.appendChild(cx.allocator, preview);
    return root;
}

fn sliderRow(cx: *ui.Cx, bound: *binding.Binding, label: []const u8, key: binding.Key, value: f32, min: f32, max: f32, step: f32) !struct { row: *ui.Node, field: *Field } {
    const row = try ui.boxStyled(cx, S.row, .{});
    const labels = try ui.boxStyled(cx, S.labelGroup, .{});
    try labels.appendChild(cx.allocator, try ui.textStyled(cx, S.label, label));
    if (std.mem.eql(u8, key.key, "transparency")) {
        labels.setStyleInline(cx.allocator, .{ .direction = .row, .align_items = .center, .gap = 4 });
        try labels.appendChild(cx.allocator, try controls.inlineHint(cx, bound, "settings.appearance.help.transparency", "数值越大，界面越透明，背景图片越明显；0% 隐藏图片，100% 完整显示图片。", ui.icons.circle_help, S.theme.current().fg_2));
    }
    try row.appendChild(cx.allocator, labels);
    const controls_group = try ui.box(cx, .{ .width = .{ .px = 320 }, .height = .{ .px = 32 }, .direction = .row, .gap = 4, .align_items = .center, .flex_shrink = 0 }, .{});
    try Responsive.mount(cx, bound.scope, controls_group, 320, 250);
    try row.appendChild(cx.allocator, controls_group);
    const signal = try bound.scope.createSignal(f32, value);
    const number = try Field.create(cx, bound, key, 90, 32);
    number.slider = signal;
    const slider = try bound.scope.allocator.create(SliderEdit);
    slider.* = .{ .field = number, .min = min, .max = max, .step = step };
    try bound.scope.onCleanup(SliderEdit, slider, SliderEdit.cleanup);
    const result = try ui.widgets.GlassSlider(.{ .value = signal, .min = min, .max = max, .step = step, .width = @as(f32, 220), .disabled = bound.appearance_disabled, .a11y_label = label, .on_change = cx.on(SliderEdit, slider, SliderEdit.change), .test_id = try id(bound.scope, "settings.slider.", key.key) }).mount(bound.scope, cx);
    try S.base.styleGlassSlider(cx, bound.scope, result);
    result.wrapper.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .height = .{ .px = 32 }, .min_width = 0, .align_items = .center });
    try controls_group.appendChild(cx.allocator, try slider.button(cx, label, false));
    try controls_group.appendChild(cx.allocator, result.wrapper);
    try controls_group.appendChild(cx.allocator, try slider.button(cx, label, true));
    try controls_group.appendChild(cx.allocator, number.input.node);
    return .{ .row = row, .field = number };
}
const SliderEdit = struct {
    field: *Field,
    min: f32,
    max: f32,
    step: f32,

    fn button(self: *SliderEdit, cx: *ui.Cx, label: []const u8, comptime increase: bool) !*ui.Node {
        const bound = self.field.bound;
        const scope = bound.scope;
        const inactive = try scope.createSignal(bool, false);
        try scope.createEffect(.{ .value = self.field.slider.?, .locked = bound.appearance_disabled, .inactive = inactive, .limit = if (increase) self.max else self.min }, struct {
            fn update(args: anytype) void {
                const value = args.value.get();
                args.inactive.set(args.locked.get() or (if (increase) value >= args.limit else value <= args.limit));
            }
        }.update);
        const node = try ui.widgets.Button(.{
            .a11y_label = try id(scope, if (increase) "增加" else "减少", label),
            .icon_only = true,
            .icon_asset = if (increase) ui.icons.plus else ui.icons.minus,
            .icon_size = @as(f32, 15),
            .icon_tint = S.theme.current().fg_2,
            .variant = .ghost,
            .disabled = inactive,
            .base_style = S.plainButton(26, 26, false),
            .hover_style = S.base.buttonHover(),
            .on_click = cx.on(SliderEdit, self, struct {
                fn click(edit: *SliderEdit) void {
                    const signal = edit.field.slider.?;
                    const index = @round((signal.peek() - edit.min) / edit.step);
                    const next = std.math.clamp(edit.min + (index + @as(f32, if (increase) 1 else -1)) * edit.step, edit.min, edit.max);
                    if (next == signal.peek() or disabled(edit.field.bound)) return;
                    signal.set(next);
                    edit.change(next);
                }
            }.click),
        }).mount(scope, cx);
        node.meta.ownership.meta.test_id = try id(scope, if (increase) "settings.slider.increase." else "settings.slider.decrease.", self.field.key.key);
        return node;
    }

    fn cleanup(self: *SliderEdit) void {
        self.field.bound.scope.allocator.destroy(self);
    }
    fn change(self: *SliderEdit, value: f32) void {
        const field = self.field;
        var buffer: [64]u8 = undefined;
        const font_weight = std.mem.eql(u8, field.key.key, "font_weight");
        const next: values.Value = if (font_weight) .{ .text = std.fmt.bufPrint(&buffer, "{d}", .{@as(u16, @intFromFloat(@round(value)))}) catch return } else if (self.step >= 1) .{ .unsigned = @intFromFloat(@round(value)) } else .{ .decimal = value };
        if (disabled(field.bound)) {
            field.syncSlider();
            return;
        }
        field.bound.controller.editKey(field.key.section, field.key.key, next) catch return;
        const text = fieldDisplay(&buffer, values.read(field.bound.controller.model.value, field.key.section, field.key.key).?, field.key) catch return;
        field.text.set(text);
        field.refresh();
        field.bound.valuesChanged();
    }
};

fn alignmentChooser(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const background = bound.controller.model.value.ui.materials.background;
    const popover = try ui.widgets.Popover(.{ .position = .bottom_start, .width = @as(f32, 120), .max_width = @as(f32, 120), .max_height = @as(f32, 120), .size_policy = .fit_content, .offset = .{ .static = 4 }, .viewport_padding = @as(f32, 8) }).mount(bound.scope, cx);
    try bound.registerPopover(popover);
    popover.chrome.setStyleInline(cx.allocator, S.menu(120, 8, 4));
    popover.chrome.meta.ownership.meta.test_id = "settings.chooser.alignment";
    const names = [3][3][]const u8{ .{ "左上", "顶部居中", "右上" }, .{ "左侧居中", "居中", "右侧居中" }, .{ "左下", "底部居中", "右下" } };
    const x: @import("../background_asset.zig").Horizontal = background.alignment_x;
    const y: @import("../background_asset.zig").Vertical = background.alignment_y;
    const label = names[@backingInt(y)][@backingInt(x)];
    const trigger = try choiceTrigger(cx, bound, label, 220, 32, false);
    popover.wrapper.style.width = .{ .px = 220 };
    popover.wrapper.style.flex_shrink = 0;
    trigger.meta.ownership.meta.test_id = "settings.field.alignment";
    try popover.trigger.appendChild(cx.allocator, trigger);
    for (0..3) |vertical| {
        const row = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 32 }, .direction = .row, .gap = 4, .flex_shrink = 0 }, .{});
        for (0..3) |horizontal| {
            const choice = try popover.scope.allocator.create(AlignmentClick);
            choice.* = .{ .bound = bound, .scope = popover.scope, .horizontal = @fromBackingInt(@intCast(horizontal)), .vertical = @fromBackingInt(@intCast(vertical)), .close = popover.close };
            try popover.scope.onCleanup(AlignmentClick, choice, AlignmentClick.cleanup);
            const chosen = horizontal == @backingInt(x) and vertical == @backingInt(y);
            const button = try ui.widgets.Button(.{ .a11y_label = names[vertical][horizontal], .icon_only = true, .icon_asset = ui.icons.circle, .icon_size = @as(f32, 6), .variant = .ghost, .disabled = disabled(bound), .base_style = S.plainButton(32, 32, chosen), .on_click = cx.on(AlignmentClick, choice, AlignmentClick.activate) }).mount(popover.scope, cx);
            button.meta.ownership.meta.test_id = try id(popover.scope, "settings.alignment.", names[vertical][horizontal]);
            try row.appendChild(cx.allocator, button);
            _ = try @import("../../ui/control_hint.zig").attach(cx, popover.scope, button, names[vertical][horizontal], .{});
        }
        try popover.content.appendChild(cx.allocator, row);
    }
    return popover.wrapper;
}
const AlignmentClick = struct {
    bound: *binding.Binding,
    scope: *ui.Scope,
    horizontal: @import("../background_asset.zig").Horizontal,
    vertical: @import("../background_asset.zig").Vertical,
    close: ui.Handler(void),
    fn cleanup(self: *AlignmentClick) void {
        self.scope.allocator.destroy(self);
    }
    fn activate(self: *AlignmentClick) void {
        self.bound.controller.editBackgroundAlignment(self.horizontal, self.vertical) catch return;
        self.close.invoke();
        self.bound.valuesChanged();
        changed(self.bound);
    }
};

pub fn mountMaterialPreviewActions(cx: *ui.Cx, scope: *ui.Scope, bound: *binding.Binding) !*ui.Node {
    const root = try ui.boxStyled(cx, S.previewBar, .{});
    root.meta.ownership.meta.test_id = "settings.materials.preview.actions";
    try root.appendChild(cx.allocator, try icon(cx, ui.icons.eye, S.theme.current().fg_2));
    const label = try ui.textStyled(cx, S.label, "背景预览");
    label.style.width = .{ .px = 120 };
    try root.appendChild(cx.allocator, label);
    var buffer: [64]u8 = undefined;
    const materials = bound.controller.model.value.ui.materials;
    const status = try ui.textStyled(cx, S.value, try std.fmt.bufPrint(&buffer, "{d:.1}% · {d}px", .{ materials.background.transparency, materials.blur_px }));
    status.style.width = .{ .px = 120 };
    try root.appendChild(cx.allocator, status);
    try root.appendChild(cx.allocator, try ui.spacer(cx));
    try root.appendChild(cx.allocator, try iconButton(cx, scope, bound, .restore_material, "", ui.icons.rotate_ccw, "恢复已保存的背景", "settings.materials.preview.restore", 32, disabled(bound)));
    try root.appendChild(cx.allocator, try iconButton(cx, scope, bound, .return_material, "", ui.icons.arrow_left, "返回设置", "settings.materials.preview.return", 32, false));
    const save = try bound.actionButton(cx, .save, ui.icons.save, "保存全部设置", "settings.materials.preview.save", true);
    save.button.setStyleInline(cx.allocator, .{ .width = .{ .px = 128 }, .height = .{ .px = 32 }, .flex_shrink = 0 });
    try root.appendChild(cx.allocator, save.wrapper);
    return root;
}

const app_icon_options = [_]ui.widgets.checkbox.RadioOption{
    .{ .value = "transparent", .label = "透明背景", .test_id = "settings.option.icon_background.transparent" },
    .{ .value = "dark", .label = "黑底", .test_id = "settings.option.icon_background.dark" },
    .{ .value = "light", .label = "白底", .test_id = "settings.option.icon_background.light" },
};
const AppIconSelect = struct {
    bound: *binding.Binding,
    fn cleanup(self: *AppIconSelect) void {
        self.bound.scope.allocator.destroy(self);
    }
    fn change(self: *AppIconSelect, value: []const u8) void {
        if (disabled(self.bound)) return;
        self.bound.controller.editKey("ui", "icon_background", .{ .text = value }) catch return;
        self.bound.valuesChanged();
        changed(self.bound);
    }
};
fn appIconSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const section = try card(cx, bound, "应用图标", "", ui.icons.terminal, 6, "settings.appearance.app_icon");
    section.header.setStyleInline(cx.allocator, .{ .min_height = 50 });
    const row = try ui.box(cx, .{ .width = .fill(), .min_height = 73, .direction = .row, .align_items = .center, .gap = 16, .flex_shrink = 0 }, .{});
    const labels = try ui.box(cx, .{ .width = .fill(), .flex = 1, .min_width = 0, .direction = .row, .align_items = .center, .gap = 4 }, .{});
    try labels.appendChild(cx.allocator, try ui.textStyled(cx, S.label, "图标背景"));
    try labels.appendChild(cx.allocator, try controls.inlineHint(cx, bound, "settings.appearance.help.icon_background", "保存后更新 Dock 图标，启动和退出后均使用此选择。", ui.icons.circle_help, S.theme.current().fg_2));

    try row.appendChild(cx.allocator, labels);
    const select = try bound.scope.allocator.create(AppIconSelect);
    select.* = .{ .bound = bound };
    try bound.scope.onCleanup(AppIconSelect, select, AppIconSelect.cleanup);
    const group = try ui.widgets.RadioGroup(.{ .options = &app_icon_options, .value = @as(?[]const u8, @tagName(bound.controller.model.value.ui.icon_background)), .horizontal = true, .disabled = disabled(bound), .on_change = cx.on(AppIconSelect, select, AppIconSelect.change) }).mount(bound.scope, cx);
    group.meta.ownership.meta.test_id = "settings.field.icon_background";
    group.setStyleInline(cx.allocator, .{ .height = .{ .px = 38 }, .direction = .row, .gap = 16, .align_items = .center, .flex_shrink = 0 });
    // Keep a single radio-circle treatment, with no button surface.
    for (group.children.items, app_icon_options) |radio, option| {
        const selected = std.mem.eql(u8, option.value, @tagName(bound.controller.model.value.ui.icon_background));
        radio.setStyleInline(cx.allocator, .{ .height = .{ .px = 38 }, .gap = 8, .align_items = .center, .flex_shrink = 0 });
        radio.children.items[0].setStyleInline(cx.allocator, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .background = if (selected) S.theme.current().action_accent else S.theme.current().well, .border = .{ .width = if (selected) 0 else 1, .color = S.theme.current().well_border, .radius = 9 } });
        const label = radio.children.items[1];
        if (label.getText()) |old| {
            var props = old;
            props.font_size = 12;
            props.color = S.theme.current().fg_1;
            label.setText(props);
        }
    }
    try row.appendChild(cx.allocator, group);
    try section.body.appendChild(cx.allocator, row);
    return section.root;
}

fn explanationOpacity(node: *ui.Node) void {
    if (node.getOpacity() != 1) node.setStyle(null, .opacity, @as(f32, 1));
}
