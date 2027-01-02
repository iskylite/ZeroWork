//! Production Notes preferences page: 笔记 (typography, layout & editing behavior).
const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const config = @import("../config.zig");
const values = @import("../settings_values.zig");
const schema = @import("../settings_schema.zig");
const appearance_font = @import("../appearance_font.zig");
const S = @import("appearance_styles.zig");
const controls = @import("settings_controls.zig");

fn isDisabled(bound: *binding.Binding) bool {
    return bound.controller.state() == .saving or if (bound.hooks.appearance) |host| host.isBusy() else false;
}

fn triggerRebuild(bound: *binding.Binding) void {
    bound.refreshFooter();
    bound.hooks.changed(bound.hooks.context);
}

fn owned(scope: *ui.Scope, text: []const u8) ![]const u8 {
    return controls.owned(scope, text);
}

fn makeId(scope: *ui.Scope, prefix: []const u8, suffix: []const u8) ![]const u8 {
    return controls.stableId(scope, prefix, suffix);
}

fn fieldTestId(scope: *ui.Scope, key: []const u8) ![]const u8 {
    return makeId(scope, "settings.notes.field.", key);
}

fn addDivider(cx: *ui.Cx, parent: *ui.Node) !void {
    if (parent.children.items.len == 0) return;
    try parent.appendChild(cx.allocator, try ui.boxStyled(cx, S.base.rowDivider, .{}));
}

fn matchesField(query: []const u8, card_terms: []const u8, key: []const u8, label: []const u8, subtitle: []const u8) bool {
    return query.len == 0 or
        binding.matches(query, card_terms) or
        binding.matches(query, key) or
        binding.matches(query, label) or
        binding.matches(query, subtitle);
}

fn fieldRow(cx: *ui.Cx, bound: *binding.Binding, label: []const u8, subtitle: ?[]const u8, control: *ui.Node) !*ui.Node {
    const row = try ui.boxStyled(cx, S.row, .{});
    const left = try ui.boxStyled(cx, S.labelGroup, .{});
    try left.appendChild(cx.allocator, try ui.textStyled(cx, S.label, label));
    if (subtitle) |sub| if (sub.len != 0) {
        var note_style = S.note(undefined);
        note_style.wrap = .word;
        const sub_node = try ui.text(cx, try owned(bound.scope, sub), note_style);
        sub_node.style.width = .fill();
        S.theme.bindInk(sub_node, "fg_2");
        try left.appendChild(cx.allocator, sub_node);
    };
    try row.appendChild(cx.allocator, left);
    try row.appendChild(cx.allocator, control);
    return row;
}

pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const root = try ui.boxStyled(cx, S.base.sectionColumn, .{});
    root.meta.ownership.meta.test_id = "settings.notes";
    const query = bound.controller.search_query;

    if (query.len == 0 or binding.matches(query, typography_terms)) {
        try root.appendChild(cx.allocator, try typographySection(cx, bound));
    }
    if (query.len == 0 or binding.matches(query, layout_terms)) {
        try root.appendChild(cx.allocator, try layoutSection(cx, bound));
    }
    if (query.len == 0 or binding.matches(query, editing_terms)) {
        try root.appendChild(cx.allocator, try editingSection(cx, bound));
    }
    if (query.len == 0 or binding.matches(query, backup_terms)) {
        try root.appendChild(cx.allocator, try backupSection(cx, bound));
    }

    if (root.children.items.len == 0) {
        try root.appendChild(cx.allocator, try ui.textStyled(cx, S.note, "没有匹配的设置"));
    } else if (query.len == 0) {
        const foot_wrap = try ui.box(cx, .{ .width = .fill(), .padding = .{ .left = 8, .right = 8, .top = 0, .bottom = 2 }, .flex_shrink = 0 }, .{});
        var foot_style = S.note(undefined);
        foot_style.wrap = .word;
        const foot = try ui.text(cx, "笔记设置保存后实时应用到主笔记页签、浮窗与外部 Markdown 文件，不影响 HTML 与 PDF 导出排版。", foot_style);
        S.theme.bindInk(foot, "fg_2");
        try foot_wrap.appendChild(cx.allocator, foot);
        try root.appendChild(cx.allocator, foot_wrap);
    }
    return root;
}

const typography_terms = "排版与字体 排版 正文字体 代码字体 源码字体 字号 行高 代码字体跟随终端 font_family font_size line_height code_font_sync_terminal code_font_family code_font_size";
const layout_terms = "版式与阅读 版式 阅读 页面宽度 窄栏 标准 宽屏 铺满 自定义 自定义宽度 标题编号 标题自动编号 目录 默认目录 微尺悬浮 固定右侧 隐藏 page_width page_width_px heading_numbering toc_mode";
const editing_terms = "编辑行为 编辑 默认编辑模式 富文本 源码 代码块 默认自动换行 自动换行 Markdown default_mode code_wrap";
const backup_terms = "备份与迁移 备份 迁移 导入 导出 知识库 恢复 zwnotes zip backup export import";

fn typographySection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const notes = bound.controller.model.value.notes;
    const query = bound.controller.search_query;
    var summary_buf: [160]u8 = undefined;
    const summary = try std.fmt.bufPrint(&summary_buf, "{s} · {d} px", .{
        appearance_font.notesFontDisplayLabel(notes.font_family),
        notes.font_size,
    });
    const section = try controls.rexCard(cx, bound, "排版与字体", summary, "settings.notes.typography");

    if (matchesField(query, "排版与字体", "font_family", "正文字体", "选择预设或已安装的文本字体；中文字体自动回退。")) {
        try addDivider(cx, section.body);
        const chooser = try bodyFontChooser(cx, bound);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "正文字体", "选择预设或已安装的文本字体；中文字体自动回退。", chooser));
    }

    if (matchesField(query, "排版与字体", "font_size", "正文字号", "标题、表格与行内代码按比例缩放。")) {
        try addDivider(cx, section.body);
        const row = try sliderRow(cx, bound, "正文字号", "12–24 px，默认 15 px。", .{ .section = "notes", .key = "font_size" }, @floatFromInt(notes.font_size), 12, 24, 1, "px", false);
        try section.body.appendChild(cx.allocator, row.row);
        try section.body.appendChild(cx.allocator, row.field.error_box);
    }

    if (matchesField(query, "排版与字体", "line_height", "行高倍率", "控制正文段落行距。")) {
        try addDivider(cx, section.body);
        const row = try sliderRow(cx, bound, "行高倍率", "1.40–2.20，默认 1.75。", .{ .section = "notes", .key = "line_height" }, notes.line_height, 1.4, 2.2, 0.05, null, true);
        try section.body.appendChild(cx.allocator, row.row);
        try section.body.appendChild(cx.allocator, row.field.error_box);
    }

    if (matchesField(query, "排版与字体", "code_font_sync_terminal", "代码字体跟随终端", "开启时代码块与源码模式自动使用「终端」页设置的等宽字体。")) {
        try addDivider(cx, section.body);
        const node = try toggleControl(cx, bound, "code_font_sync_terminal", "代码字体跟随终端", true);
        const row = try fieldRow(cx, bound, "代码字体跟随终端", "开启时代码块与源码模式自动使用「终端」页设置的等宽字体。", node);
        row.setStyleInline(cx.allocator, .{ .min_height = 44 });
        try section.body.appendChild(cx.allocator, row);
    }

    if (matchesField(query, "排版与字体", "code_font_family", "代码与源码字体", "独立设置代码块和源码编辑器的等宽字体。")) {
        try addDivider(cx, section.body);
        const synced = notes.code_font_sync_terminal;
        var sub_buf: [160]u8 = undefined;
        const subtitle = if (synced)
            try std.fmt.bufPrint(&sub_buf, "当前跟随终端字体：{s}", .{bound.controller.model.value.ui.font_family})
        else
            "用于富文本代码块与 Markdown 源码模式。";
        const chooser = try codeFontChooser(cx, bound, synced);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "代码与源码字体", subtitle, chooser));
    }

    if (matchesField(query, "排版与字体", "code_font_size", "代码与源码字号", "统一控制代码块与源码模式字号。")) {
        try addDivider(cx, section.body);
        const row = try sliderRow(cx, bound, "代码与源码字号", "11–20 px，默认 13 px。", .{ .section = "notes", .key = "code_font_size" }, @floatFromInt(notes.code_font_size), 11, 20, 1, "px", false);
        try section.body.appendChild(cx.allocator, row.row);
        try section.body.appendChild(cx.allocator, row.field.error_box);
    }

    if (query.len == 0 or binding.matches(query, "排版与字体 预览 font_size line_height code_font_size heading_numbering code_wrap page_width")) {
        try addDivider(cx, section.body);
        const preview = try NotesPreview.mount(cx, bound, section.summary);
        try section.body.appendChild(cx.allocator, preview);
    }

    return section.root;
}

fn layoutSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const notes = bound.controller.model.value.notes;
    const query = bound.controller.search_query;
    const section = try controls.rexCard(cx, bound, "版式与阅读", "", "settings.notes.layout");

    if (matchesField(query, "版式与阅读", "page_width", "页面宽度", "默认宽屏（1240px）；浮窗与窄窗自动适应可用宽度。")) {
        try addDivider(cx, section.body);
        const width_opts = [_]SegmentOption{
            .{ .label = "窄栏", .value = "narrow" },
            .{ .label = "标准", .value = "standard" },
            .{ .label = "宽屏", .value = "wide" },
            .{ .label = "铺满", .value = "full" },
            .{ .label = "自定义", .value = "custom" },
        };
        const seg = try segmentedControl(cx, bound, "page_width", &width_opts, @tagName(notes.page_width), true);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "页面宽度", "默认宽屏（1240px）；浮窗与窄窗自动适应可用宽度。", seg));
    }

    const show_custom_width = notes.page_width == .custom or (query.len != 0 and binding.matches(query, "page_width_px 自定义宽度 自定义"));
    if (show_custom_width) {
        try addDivider(cx, section.body);
        const row = try sliderRow(cx, bound, "自定义宽度", "600–1600 px；仅在「自定义」模式下生效。", .{ .section = "notes", .key = "page_width_px" }, @floatFromInt(notes.page_width_px), 600, 1600, 20, "px", false);
        if (notes.page_width != .custom) {
            row.field.input.node.setStyleInline(cx.allocator, .{ .opacity = 0.55 });
        }
        try section.body.appendChild(cx.allocator, row.row);
        try section.body.appendChild(cx.allocator, row.field.error_box);
    }

    if (matchesField(query, "版式与阅读", "heading_numbering", "显示标题自动编号", "自动为标题生成 1 / 1.1 序号，已有数字前缀的标题不会重复编号。")) {
        try addDivider(cx, section.body);
        const node = try toggleControl(cx, bound, "heading_numbering", "显示标题自动编号", false);
        const row = try fieldRow(cx, bound, "显示标题自动编号", "自动为标题生成 1 / 1.1 序号，已有数字前缀的标题不会重复编号。", node);
        row.setStyleInline(cx.allocator, .{ .min_height = 44 });
        try section.body.appendChild(cx.allocator, row);
    }

    if (matchesField(query, "版式与阅读", "toc_mode", "默认目录模式", "控制文档右侧目录的默认展开形态。")) {
        try addDivider(cx, section.body);
        const toc_opts = [_]SegmentOption{
            .{ .label = "微尺悬浮", .value = "rail" },
            .{ .label = "固定右侧", .value = "pinned" },
            .{ .label = "隐藏", .value = "hidden" },
        };
        const seg = try segmentedControl(cx, bound, "toc_mode", &toc_opts, @tagName(notes.toc_mode), false);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "默认目录模式", "控制文档右侧目录的默认展开形态。", seg));
    }

    return section.root;
}

fn editingSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const notes = bound.controller.model.value.notes;
    const query = bound.controller.search_query;
    const section = try controls.rexCard(cx, bound, "编辑行为", "", "settings.notes.editing");

    if (matchesField(query, "编辑行为", "default_mode", "默认编辑模式", "打开笔记时的默认视图；超过大文档阈值时仍自动切换源码模式。")) {
        try addDivider(cx, section.body);
        const mode_opts = [_]SegmentOption{
            .{ .label = "富文本", .value = "rich" },
            .{ .label = "源码", .value = "source" },
        };
        const seg = try segmentedControl(cx, bound, "default_mode", &mode_opts, @tagName(notes.default_mode), false);
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "默认编辑模式", "打开笔记时的默认视图；超过大文档阈值时仍自动切换源码模式。", seg));
    }

    if (matchesField(query, "编辑行为", "code_wrap", "代码块默认自动换行", "开启后代码块长行自动折行，单块仍可通过右上角按钮单独切换。")) {
        try addDivider(cx, section.body);
        const node = try toggleControl(cx, bound, "code_wrap", "代码块默认自动换行", false);
        const row = try fieldRow(cx, bound, "代码块默认自动换行", "开启后代码块长行自动折行，单块仍可通过右上角按钮单独切换。", node);
        row.setStyleInline(cx.allocator, .{ .min_height = 44 });
        try section.body.appendChild(cx.allocator, row);
    }

    return section.root;
}

const BackupActionClick = struct {
    bound: *binding.Binding,
    action: binding.Action,

    fn cleanup(self: *BackupActionClick) void {
        self.bound.scope.allocator.destroy(self);
    }

    fn run(self: *BackupActionClick) void {
        if (isDisabled(self.bound)) return;
        self.bound.hooks.action(self.bound.hooks.context, self.action);
    }
};

fn formatBackupBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes >= 1024 * 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.1} GB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0)}) catch "—";
    }
    if (bytes >= 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)}) catch "—";
    }
    if (bytes >= 1024) {
        return std.fmt.bufPrint(buf, "{d:.1} KB", .{@as(f64, @floatFromInt(bytes)) / 1024.0}) catch "—";
    }
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "—";
}

fn formatBackupTime(buf: []u8, ms: i64) []const u8 {
    if (ms <= 0) return "尚未备份";
    const epoch_s: u64 = @intCast(@divFloor(ms, 1000));
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_s };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    }) catch "—";
}

fn backupSection(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const snap: binding.NotesBackupSnapshot = if (bound.hooks.notes_backup_snapshot) |read|
        read(bound.hooks.context)
    else
        .{};
    var sum_buf: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&sum_buf, "{d} 个知识库 · {d} 篇笔记", .{ snap.libraries, snap.notes });
    const section = try controls.rexCard(cx, bound, "备份与迁移", summary, "settings.notes.backup");
    const c = S.theme.current();

    // Overview stat bar
    const stats_wrap = try ui.box(cx, .{ .width = .fill(), .padding = .{ .top = 12, .bottom = 12 }, .flex_shrink = 0 }, .{});
    const stats_box = try ui.box(cx, .{
        .width = .fill(),
        .direction = .row,
        .align_items = .center,
        .justify = .space_between,
        .padding = .{ .left = 14, .right = 14, .top = 10, .bottom = 10 },
        .background = c.surface_2,
        .border = .{ .width = 0.75, .color = c.border.withAlpha(110), .radius = 9 },
        .flex_shrink = 0,
    }, .{});
    const metrics = try ui.box(cx, .{ .direction = .row, .align_items = .center, .gap = 14, .flex_shrink = 0 }, .{});
    var num_buf: [32]u8 = undefined;
    var size_buf: [32]u8 = undefined;
    const items = [_]struct { val: []const u8, label: []const u8 }{
        .{ .val = try owned(bound.scope, std.fmt.bufPrint(&num_buf, "{d}", .{snap.libraries}) catch "0"), .label = "知识库" },
        .{ .val = try owned(bound.scope, std.fmt.bufPrint(&num_buf, "{d}", .{snap.notes}) catch "0"), .label = "笔记" },
        .{ .val = try owned(bound.scope, std.fmt.bufPrint(&num_buf, "{d}", .{snap.images}) catch "0"), .label = "图片" },
        .{ .val = try owned(bound.scope, formatBackupBytes(&size_buf, snap.total_bytes)), .label = "总占用" },
    };
    for (items, 0..) |item, i| {
        if (i != 0) {
            const sep = try ui.box(cx, .{ .width = .{ .px = 1 }, .height = .{ .px = 28 }, .background = c.border.withAlpha(140), .flex_shrink = 0 }, .{});
            try metrics.appendChild(cx.allocator, sep);
        }
        const col = try ui.box(cx, .{ .direction = .column, .gap = 1, .flex_shrink = 0 }, .{});
        const vnode = try ui.text(cx, item.val, .{ .font_size = 13.5, .font_weight = 600, .color = c.fg_1 });
        S.theme.bindInk(vnode, "fg_1");
        const lnode = try ui.text(cx, item.label, .{ .font_size = 10.5, .color = c.fg_2 });
        S.theme.bindInk(lnode, "fg_2");
        try col.appendChild(cx.allocator, vnode);
        try col.appendChild(cx.allocator, lnode);
        try metrics.appendChild(cx.allocator, col);
    }
    try stats_box.appendChild(cx.allocator, metrics);

    var ts_buf: [32]u8 = undefined;
    const ts_col = try ui.box(cx, .{ .direction = .column, .align_items = .end, .gap = 1, .flex_shrink = 0 }, .{});
    const ts_label = try ui.text(cx, "上次备份", .{ .font_size = 10.5, .color = c.fg_2 });
    S.theme.bindInk(ts_label, "fg_2");
    const ts_val = try ui.text(cx, try owned(bound.scope, formatBackupTime(&ts_buf, snap.last_backup_at)), .{ .font_size = 11, .color = c.fg_1 });
    S.theme.bindInk(ts_val, "fg_1");
    try ts_col.appendChild(cx.allocator, ts_label);
    try ts_col.appendChild(cx.allocator, ts_val);
    try stats_box.appendChild(cx.allocator, ts_col);

    try stats_wrap.appendChild(cx.allocator, stats_box);
    try section.body.appendChild(cx.allocator, stats_wrap);

    // Export row
    {
        try addDivider(cx, section.body);
        const click = try bound.scope.allocator.create(BackupActionClick);
        click.* = .{ .bound = bound, .action = .notes_backup_export };
        try bound.scope.onCleanup(BackupActionClick, click, BackupActionClick.cleanup);
        const btn = try ui.widgets.Button(.{
            .label = "导出全部笔记…",
            .variant = .primary,
            .disabled = isDisabled(bound) or snap.busy,
            .on_click = cx.on(BackupActionClick, click, BackupActionClick.run),
            .base_style = ui.BoxStyle{
                .height = .{ .px = 28 },
                .padding = .{ .left = 14, .right = 14 },
                .background = c.action_accent,
                .border = .{ .radius = 14, .width = 0 },
                .flex_shrink = 0,
            },
        }).mount(bound.scope, cx);
        btn.meta.ownership.meta.test_id = "settings.notes.backup.export";
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "导出全部笔记", "打包为 .zwnotes 备份文件，用于换机迁移或异地存档。", btn));
    }

    // Import row
    {
        try addDivider(cx, section.body);
        const click = try bound.scope.allocator.create(BackupActionClick);
        click.* = .{ .bound = bound, .action = .notes_backup_import };
        try bound.scope.onCleanup(BackupActionClick, click, BackupActionClick.cleanup);
        const btn = try ui.widgets.Button(.{
            .label = "导入备份包…",
            .variant = .secondary,
            .disabled = isDisabled(bound) or snap.busy,
            .on_click = cx.on(BackupActionClick, click, BackupActionClick.run),
            .base_style = ui.BoxStyle{
                .height = .{ .px = 28 },
                .padding = .{ .left = 14, .right = 14 },
                .background = c.surface_2,
                .border = .{ .radius = 14, .width = 0 },
                .flex_shrink = 0,
            },
        }).mount(bound.scope, cx);
        btn.meta.ownership.meta.test_id = "settings.notes.backup.import";
        try section.body.appendChild(cx.allocator, try fieldRow(cx, bound, "导入备份包", "支持 .zwnotes 与 .zip，导入前预览内容与冲突。", btn));
    }

    return section.root;
}

const FontChoice = struct {
    bound: *binding.Binding,
    key: []const u8,
    selected: *ui.Signal(?[]const u8),
    options: []ui.widgets.SelectOption = &.{},

    fn cleanup(self: *FontChoice) void {
        self.bound.scope.allocator.free(self.options);
        self.bound.scope.allocator.destroy(self);
    }

    fn propose(self: *FontChoice, value: ?[]const u8) void {
        if (value != null) self.selected.set(value);
    }

    fn change(self: *FontChoice, selected: ?[]const u8) void {
        const family = selected orelse return;
        if (isDisabled(self.bound)) return;
        self.bound.controller.editKey("notes", self.key, .{ .text = family }) catch return;
        self.bound.valuesChanged();
    }
};

fn containsOption(options: []const ui.widgets.SelectOption, value: []const u8) bool {
    for (options) |opt| {
        if (std.mem.eql(u8, opt.value, value)) return true;
    }
    return false;
}

fn bodyFontChooser(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const selected = try owned(bound.scope, bound.controller.model.value.notes.font_family);
    const state = try bound.scope.allocator.create(FontChoice);
    state.* = .{
        .bound = bound,
        .key = "font_family",
        .selected = try bound.scope.createSignal(?[]const u8, selected),
    };
    try bound.scope.onCleanup(FontChoice, state, FontChoice.cleanup);

    var installed = try appearance_font.installedTextFamilies(bound.scope.allocator);
    defer installed.deinit();

    const capacity = appearance_font.notes_font_presets.len + appearance_font.notes_suggested_families.len + installed.names.len + 1;
    state.options = try bound.scope.allocator.alloc(ui.widgets.SelectOption, capacity);
    var count: usize = 0;

    for (appearance_font.notes_font_presets) |preset| {
        state.options[count] = .{
            .value = preset.value,
            .label = preset.label,
            .test_id = try makeId(bound.scope, "settings.notes.option.font_family.", preset.value),
        };
        count += 1;
    }
    for (appearance_font.notes_suggested_families) |family| {
        if (!appearance_font.isInstalled(family) or containsOption(state.options[0..count], family)) continue;
        state.options[count] = .{
            .value = family,
            .label = family,
            .icon = ui.icons.monitor,
            .test_id = try makeId(bound.scope, "settings.notes.option.font_family.", family),
        };
        count += 1;
    }
    for (installed.names) |family| {
        if (containsOption(state.options[0..count], family)) continue;
        const name = try owned(bound.scope, family);
        state.options[count] = .{
            .value = name,
            .label = name,
            .icon = ui.icons.monitor,
            .test_id = try makeId(bound.scope, "settings.notes.option.font_family.", name),
        };
        count += 1;
    }
    if (!containsOption(state.options[0..count], selected)) {
        state.options[count] = .{
            .value = selected,
            .label = selected,
            .icon = ui.icons.triangle_alert,
            .test_id = try makeId(bound.scope, "settings.notes.option.font_family.", selected),
        };
        count += 1;
    }

    const result = try ui.widgets.Select(.{
        .options = state.options[0..count],
        .value = ui.split(state.selected, cx.on(FontChoice, state, FontChoice.propose)),
        .width = S.g.font_control_width,
        .max_dropdown_height = @as(f32, 240),
        .searchable = true,
        .virtualize = true,
        .placeholder = "搜索字体…",
        .disabled = isDisabled(bound),
        .on_change = cx.on(FontChoice, state, FontChoice.change),
    }).mount(bound.scope, cx);
    result.wrapper.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .flex_shrink = 0, .min_width = 0 });
    var trigger_style = S.base.fieldControl(undefined);
    trigger_style.width = .{ .px = S.g.font_control_width };
    result.trigger.setStyleInline(cx.allocator, trigger_style);
    result.trigger.meta.ownership.meta.test_id = try fieldTestId(bound.scope, "font_family");
    S.base.tuneSelect(result);
    if (result.open) |open| try bound.registerTooltip(open);
    return result.wrapper;
}

fn codeFontChooser(cx: *ui.Cx, bound: *binding.Binding, synced: bool) !*ui.Node {
    const selected = try owned(bound.scope, bound.controller.model.value.notes.code_font_family);
    const state = try bound.scope.allocator.create(FontChoice);
    state.* = .{
        .bound = bound,
        .key = "code_font_family",
        .selected = try bound.scope.createSignal(?[]const u8, selected),
    };
    try bound.scope.onCleanup(FontChoice, state, FontChoice.cleanup);

    var installed = try appearance_font.installedMonospaceFamilies(bound.scope.allocator);
    defer installed.deinit();

    const capacity = appearance_font.families.len + installed.names.len + 1;
    state.options = try bound.scope.allocator.alloc(ui.widgets.SelectOption, capacity);
    var count: usize = 0;

    for (appearance_font.families) |family| {
        if (!appearance_font.isBundled(family) and !appearance_font.isInstalled(family)) continue;
        if (containsOption(state.options[0..count], family)) continue;
        state.options[count] = .{
            .value = family,
            .label = family,
            .icon = if (appearance_font.isBundled(family)) ui.icons.package else ui.icons.monitor,
            .test_id = try makeId(bound.scope, "settings.notes.option.code_font_family.", family),
        };
        count += 1;
    }
    for (installed.names) |family| {
        if (containsOption(state.options[0..count], family)) continue;
        const name = try owned(bound.scope, family);
        state.options[count] = .{
            .value = name,
            .label = name,
            .icon = if (appearance_font.isBundled(name)) ui.icons.package else ui.icons.monitor,
            .test_id = try makeId(bound.scope, "settings.notes.option.code_font_family.", name),
        };
        count += 1;
    }
    if (!containsOption(state.options[0..count], selected)) {
        state.options[count] = .{
            .value = selected,
            .label = selected,
            .icon = ui.icons.triangle_alert,
            .test_id = try makeId(bound.scope, "settings.notes.option.code_font_family.", selected),
        };
        count += 1;
    }

    const result = try ui.widgets.Select(.{
        .options = state.options[0..count],
        .value = ui.split(state.selected, cx.on(FontChoice, state, FontChoice.propose)),
        .width = S.g.font_control_width,
        .max_dropdown_height = @as(f32, 240),
        .searchable = true,
        .virtualize = true,
        .placeholder = "搜索等宽字体…",
        .disabled = isDisabled(bound) or synced,
        .on_change = cx.on(FontChoice, state, FontChoice.change),
    }).mount(bound.scope, cx);
    result.wrapper.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .flex_shrink = 0, .min_width = 0 });
    var trigger_style = S.base.fieldControl(undefined);
    trigger_style.width = .{ .px = S.g.font_control_width };
    if (synced) trigger_style.opacity = 0.55;
    result.trigger.setStyleInline(cx.allocator, trigger_style);
    result.trigger.meta.ownership.meta.test_id = try fieldTestId(bound.scope, "code_font_family");
    S.base.tuneSelect(result);
    if (result.open) |open| try bound.registerTooltip(open);
    return result.wrapper;
}

const ToggleEdit = struct {
    bound: *binding.Binding,
    key: []const u8,
    checked: *ui.Signal(bool),
    rebuild: bool,

    fn change(self: *ToggleEdit, next: bool) void {
        if (isDisabled(self.bound)) {
            self.checked.set(!next);
            return;
        }
        self.bound.controller.editKey("notes", self.key, .{ .boolean = next }) catch {
            self.checked.set(!next);
            return;
        };
        self.bound.valuesChanged();
        if (self.rebuild) triggerRebuild(self.bound);
    }
};

fn toggleControl(cx: *ui.Cx, bound: *binding.Binding, key: []const u8, label: []const u8, rebuild: bool) !*ui.Node {
    const val = values.read(bound.controller.model.value, "notes", key) orelse return error.UnknownKey;
    const checked = try bound.scope.createSignal(bool, val.boolean);
    const edit = try bound.scope.createState(ToggleEdit, .{
        .bound = bound,
        .key = key,
        .checked = checked,
        .rebuild = rebuild,
    });
    const node = try S.base.glassToggle(cx, bound.scope, checked, bound.appearance_disabled, label, cx.on(ToggleEdit, edit, ToggleEdit.change));
    node.meta.ownership.meta.test_id = try fieldTestId(bound.scope, key);
    return node;
}

const SegmentOption = struct { label: []const u8, value: []const u8 };

fn segmentedControl(cx: *ui.Cx, bound: *binding.Binding, key: []const u8, options: []const SegmentOption, chosen: []const u8, rebuild: bool) !*ui.Node {
    const dark = S.theme.currentName() == .dark;
    const c = S.theme.current();
    const track = try ui.box(cx, .{
        .height = .{ .px = 28 },
        .direction = .row,
        .align_items = .center,
        .padding = ui.Padding.all(2),
        .gap = 2,
        .background = if (dark) ui.Color.WHITE.withAlpha(24) else ui.Color.lerp(c.well.withAlpha(255), c.fg_2.withAlpha(255), 0.12).withAlpha(235),
        .border = .{ .width = 0, .radius = 14 },
        .flex_shrink = 0,
    }, .{});
    track.meta.ownership.meta.test_id = try fieldTestId(bound.scope, key);

    const SegGroup = struct {
        buttons: [6]?*ui.Node = @splat(null),
        values: [6][]const u8 = undefined,
        count: usize = 0,
    };
    if (options.len > 6) return error.TooManySegments;
    const group = try bound.scope.createState(SegGroup, .{ .count = options.len });

    const SegClick = struct {
        bound: *binding.Binding,
        key: []const u8,
        value: []const u8,
        group: *SegGroup,
        rebuild: bool,

        fn activate(ctx: *@This()) void {
            if (isDisabled(ctx.bound)) return;
            ctx.bound.controller.editKey("notes", ctx.key, .{ .text = ctx.value }) catch return;
            const d = S.theme.currentName() == .dark;
            const col = S.theme.current();
            for (ctx.group.buttons[0..ctx.group.count], ctx.group.values[0..ctx.group.count]) |maybe_btn, v| {
                if (maybe_btn) |b| {
                    const sel = std.mem.eql(u8, v, ctx.value);
                    b.setStyleInline(ctx.bound.cx.allocator, .{
                        .background = if (sel) (if (d) ui.Color.WHITE.withAlpha(42) else ui.Color.WHITE.withAlpha(250)) else ui.Color.TRANSPARENT,
                        .text_color = if (sel) col.fg_1 else col.fg_2,
                        .border = .{
                            .width = if (sel) @as(f32, 0.5) else 0,
                            .color = if (d) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(18),
                            .radius = 12,
                        },
                        .font_weight = if (sel) @as(u16, 600) else 450,
                    });
                    if (b.behavior.interaction.a11y) |*a11y| a11y.selected = sel;
                }
            }
            ctx.bound.valuesChanged();
            if (ctx.rebuild) triggerRebuild(ctx.bound);
        }
    };

    for (options, 0..) |opt, idx| {
        const sel = std.mem.eql(u8, opt.value, chosen);
        group.values[idx] = try owned(bound.scope, opt.value);
        const click = try bound.scope.createState(SegClick, .{
            .bound = bound,
            .key = key,
            .value = group.values[idx],
            .group = group,
            .rebuild = rebuild,
        });
        const btn = try ui.widgets.Button(.{
            .label = try owned(bound.scope, opt.label),
            .variant = .ghost,
            .disabled = isDisabled(bound),
            .base_style = ui.BoxStyle{
                .height = .{ .px = 24 },
                .padding = .{ .left = 10, .right = 10 },
                .background = if (sel) (if (dark) ui.Color.WHITE.withAlpha(42) else ui.Color.WHITE.withAlpha(250)) else ui.Color.TRANSPARENT,
                .text_color = if (sel) c.fg_1 else c.fg_2,
                .corner_radius = 12,
                .border_width = if (sel) @as(f32, 0.5) else 0,
                .border_color = if (dark) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(18),
                .font_size = 11.5,
                .font_weight = if (sel) @as(u16, 600) else 450,
                .flex_shrink = 0,
            },
            .on_click = cx.on(SegClick, click, SegClick.activate),
        }).mount(bound.scope, cx);
        btn.meta.ownership.meta.test_id = try makeId(bound.scope, try makeId(bound.scope, "settings.notes.option.", key), try makeId(bound.scope, ".", opt.value));
        if (btn.behavior.interaction.a11y) |*a11y| a11y.selected = sel;
        group.buttons[idx] = btn;
        try track.appendChild(cx.allocator, btn);
    }
    return track;
}

const Field = struct {
    bound: *binding.Binding,
    cx: *ui.Cx,
    key: binding.Key,
    text: *ui.Signal([]const u8),
    input: ui.widgets.input.InputResult = undefined,
    slider: ?*ui.Signal(f32) = null,
    error_box: *ui.Node = undefined,
    error_label: *ui.Node = undefined,
    is_decimal: bool = false,

    fn create(cx: *ui.Cx, bound: *binding.Binding, key: binding.Key, width: f32, height: f32, unit: ?[]const u8, is_decimal: bool) !*Field {
        var buffer: [64]u8 = undefined;
        const current = values.read(bound.controller.model.value, key.section, key.key) orelse return error.UnknownKey;
        const raw = bound.controller.raw_fields[schema.find(key.section, key.key).?].input;
        const initial = raw orelse try formatValue(&buffer, current, is_decimal);
        const text = try bound.scope.createText(initial, .{});
        const self = try bound.scope.allocator.create(Field);
        self.* = .{ .bound = bound, .cx = cx, .key = key, .text = text, .is_decimal = is_decimal };
        try bound.scope.onCleanup(Field, self, cleanup);
        self.input = try ui.widgets.Input(.{
            .value = text,
            .append_text = unit,
            .on_change = cx.on(Field, self, edit),
            .on_submit = cx.on(Field, self, submit),
            .disabled = isDisabled(bound),
        }).mountResult(bound.scope, cx);
        @import("../../ui/app_theme.zig").styleSettingsInput(self.input);
        self.input.input_container.setStyleInline(cx.allocator, S.field(width, height));
        if (unit != null) self.input.input_container.style.padding = .{ .left = 8, .right = 10 };
        self.input.node.style.width = .{ .px = width };
        self.input.node.style.flex_shrink = 0;
        S.tuneInput(&self.input);
        self.input.input_container.meta.ownership.meta.test_id = try fieldTestId(bound.scope, key.key);
        self.input.node.behavior.events.on_event_capture = onEvent;
        self.input.node.behavior.events.capture_context = self;
        self.input.input_container.behavior.events.on_event_capture = onEvent;
        self.input.input_container.behavior.events.capture_context = self;
        try bound.registerInput(self.input.state);
        try bound.registerEscape(self.input.state, self, escapeFromHost);

        self.error_box = try ui.boxStyled(cx, S.notice, .{});
        self.error_box.meta.ownership.meta.test_id = try makeId(bound.scope, "settings.notes.error.", key.key);
        self.error_label = try ui.textStyled(cx, S.errorNote, "");
        self.error_label.style.width = .fill();
        self.error_label.style.flex = 1;
        try self.error_box.appendChild(cx.allocator, self.error_label);
        self.refresh();
        return self;
    }

    fn cleanup(self: *Field) void {
        self.bound.scope.allocator.destroy(self);
    }

    fn edit(self: *Field, text: []const u8) void {
        self.bound.controller.editRaw(self.key.section, self.key.key, text) catch {};
        self.refresh();
        self.syncSlider();
        self.bound.valuesChanged();
    }

    fn submit(self: *Field, _: []const u8) void {
        if (self.input.state.imeIsComposing()) return;
        self.bound.controller.editRaw(self.key.section, self.key.key, self.text.peek()) catch {};
        self.refresh();
        self.syncSlider();
        self.bound.valuesChanged();
    }

    fn syncSlider(self: *Field) void {
        if (self.slider) |slider| {
            if (values.read(self.bound.controller.model.value, self.key.section, self.key.key)) |value| switch (value) {
                .unsigned => |n| slider.set(@floatFromInt(n)),
                .decimal => |n| slider.set(n),
                else => {},
            };
        }
    }

    fn refresh(self: *Field) void {
        const problem = self.bound.controller.raw_fields[schema.find(self.key.section, self.key.key).?].problem;
        self.error_box.setDisplay(if (problem != null) .flex else .none);
        S.theme.paintSettingsInputValidation(self.input, problem != null);
        const message = if (problem != null) fieldProblem(self.key.key) else "";
        self.error_label.setTextContent(self.cx.allocator, message) catch {};
    }

    fn escape(self: *Field) void {
        const current = values.read(self.bound.controller.model.value, self.key.section, self.key.key) orelse return;
        var buffer: [64]u8 = undefined;
        const text = formatValue(&buffer, current, self.is_decimal) catch return;
        self.bound.controller.editKey(self.key.section, self.key.key, current) catch return;
        self.text.set(text);
        self.refresh();
        self.syncSlider();
        self.bound.valuesChanged();
    }

    fn escapeFromHost(raw: *anyopaque) void {
        const self: *Field = @ptrCast(@alignCast(raw));
        self.escape();
    }

    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Field = @ptrCast(@alignCast(raw orelse return .ignored));
        if (self.input.state.imeIsComposing()) return .ignored;
        if (event == .key_down and event.key_down.key == .escape) {
            self.escape();
            return .stop;
        }
        return .ignored;
    }
};

fn formatValue(buffer: []u8, value: values.Value, is_decimal: bool) ![]const u8 {
    return switch (value) {
        .text => |t| t,
        .unsigned => |n| std.fmt.bufPrint(buffer, "{d}", .{n}),
        .decimal => |n| if (is_decimal) std.fmt.bufPrint(buffer, "{d:.2}", .{n}) else std.fmt.bufPrint(buffer, "{d}", .{n}),
        .boolean => |b| if (b) "true" else "false",
    };
}

fn fieldProblem(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "font_size")) return "请输入 12–24 的整数。";
    if (std.mem.eql(u8, key, "code_font_size")) return "请输入 11–20 的整数。";
    if (std.mem.eql(u8, key, "line_height")) return "请输入 1.40–2.20 的数值。";
    if (std.mem.eql(u8, key, "page_width_px")) return "请输入 600–1600 的整数。";
    return "输入无效，请按说明范围修正。";
}

const SliderEdit = struct {
    field: *Field,
    min: f32,
    max: f32,
    step: f32,
    is_decimal: bool,

    fn cleanup(self: *SliderEdit) void {
        self.field.bound.scope.allocator.destroy(self);
    }

    fn change(self: *SliderEdit, raw_value: f32) void {
        if (isDisabled(self.field.bound)) return;
        const clamped = std.math.clamp(raw_value, self.min, self.max);
        const value: values.Value = if (self.is_decimal)
            .{ .decimal = @round(clamped * 100.0) / 100.0 }
        else
            .{ .unsigned = @intFromFloat(@round(clamped)) };
        self.field.bound.controller.editKey(self.field.key.section, self.field.key.key, value) catch return;
        var buffer: [64]u8 = undefined;
        if (formatValue(&buffer, value, self.is_decimal)) |txt| {
            self.field.text.set(txt);
        } else |_| {}
        self.field.refresh();
        self.field.bound.valuesChanged();
    }

    fn button(self: *SliderEdit, cx: *ui.Cx, label: []const u8, comptime increase: bool) !*ui.Node {
        const bound = self.field.bound;
        const scope = bound.scope;
        const inactive = try scope.createSignal(bool, false);
        try scope.createEffect(.{
            .value = self.field.slider.?,
            .locked = bound.appearance_disabled,
            .inactive = inactive,
            .limit = if (increase) self.max else self.min,
        }, struct {
            fn update(args: anytype) void {
                const value = args.value.get();
                args.inactive.set(args.locked.get() or (if (increase) value >= args.limit else value <= args.limit));
            }
        }.update);
        const node = try ui.widgets.Button(.{
            .a11y_label = try makeId(scope, if (increase) "增加" else "减少", label),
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
                    if (next == signal.peek() or isDisabled(edit.field.bound)) return;
                    signal.set(next);
                    edit.change(next);
                }
            }.click),
        }).mount(scope, cx);
        node.meta.ownership.meta.test_id = try makeId(scope, if (increase) "settings.notes.slider.increase." else "settings.notes.slider.decrease.", self.field.key.key);
        return node;
    }
};

fn sliderRow(
    cx: *ui.Cx,
    bound: *binding.Binding,
    label: []const u8,
    subtitle: ?[]const u8,
    key: binding.Key,
    value: f32,
    min: f32,
    max: f32,
    step: f32,
    unit: ?[]const u8,
    is_decimal: bool,
) !struct { row: *ui.Node, field: *Field } {
    const controls_group = try ui.box(cx, .{ .width = .{ .px = 290 }, .height = .{ .px = 32 }, .direction = .row, .gap = 4, .align_items = .center, .flex_shrink = 0 }, .{});
    const signal = try bound.scope.createSignal(f32, value);
    const number = try Field.create(cx, bound, key, if (unit != null) 84 else 72, 30, unit, is_decimal);
    number.slider = signal;
    const slider = try bound.scope.allocator.create(SliderEdit);
    slider.* = .{ .field = number, .min = min, .max = max, .step = step, .is_decimal = is_decimal };
    try bound.scope.onCleanup(SliderEdit, slider, SliderEdit.cleanup);
    const result = try ui.widgets.GlassSlider(.{
        .value = signal,
        .min = min,
        .max = max,
        .step = step,
        .width = @as(f32, 160),
        .disabled = bound.appearance_disabled,
        .a11y_label = label,
        .on_change = cx.on(SliderEdit, slider, SliderEdit.change),
        .test_id = try makeId(bound.scope, "settings.notes.slider.", key.key),
    }).mount(bound.scope, cx);
    try S.base.styleGlassSlider(cx, bound.scope, result);
    result.wrapper.setStyleInline(cx.allocator, .{ .width = .fill(), .flex = 1, .height = .{ .px = 32 }, .min_width = 0, .align_items = .center });
    try controls_group.appendChild(cx.allocator, try slider.button(cx, label, false));
    try controls_group.appendChild(cx.allocator, result.wrapper);
    try controls_group.appendChild(cx.allocator, try slider.button(cx, label, true));
    try controls_group.appendChild(cx.allocator, number.input.node);
    const row = try fieldRow(cx, bound, label, subtitle, controls_group);
    return .{ .row = row, .field = number };
}

const NotesPreview = struct {
    bound: *binding.Binding,
    summary: *ui.Node,
    column: *ui.Node,
    badge: *ui.Node,
    heading: *ui.Node,
    body: *ui.Node,
    code: *ui.Node,

    fn mount(cx: *ui.Cx, bound: *binding.Binding, summary: *ui.Node) !*ui.Node {
        const c = S.theme.current();
        const outer = try ui.box(cx, .{
            .width = .fill(),
            .direction = .column,
            .gap = 8,
            .padding = .{ .top = 12, .bottom = 12 },
            .flex_shrink = 0,
        }, .{});
        outer.meta.ownership.meta.test_id = "settings.notes.preview";

        const header = try ui.box(cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .justify = .space_between, .gap = 8 }, .{});
        try header.appendChild(cx.allocator, try ui.text(cx, "排版预览", .{ .font_size = 11.5, .font_weight = 600, .color = c.fg_2 }));
        const badge = try ui.text(cx, "", .{ .font_size = 11, .font_weight = 500, .color = c.accent_ink });
        badge.meta.ownership.meta.test_id = "settings.notes.preview.badge";
        try header.appendChild(cx.allocator, badge);
        try outer.appendChild(cx.allocator, header);

        const stage = try ui.box(cx, .{
            .width = .fill(),
            .padding = ui.Padding.all(14),
            .background = c.well,
            .border = .{ .width = 0.75, .color = c.border, .radius = 8 },
            .align_items = .start,
            .overflow_hidden = true,
            .flex_shrink = 0,
        }, .{});
        const col = try ui.box(cx, .{
            .width = .fill(),
            .direction = .column,
            .gap = 6,
            .padding = ui.Padding.all(12),
            .background = c.overlay,
            .border = .{ .width = 0.75, .color = c.border, .radius = 6 },
            .flex_shrink = 0,
        }, .{});

        const heading = try ui.text(cx, "", .{ .font_weight = 700, .color = c.fg_1 });
        const body = try ui.text(cx, "ZeroWork 笔记支持中英混排与行内代码 `ssh prod-01`，实时跟随全局主题与玻璃材质。", .{ .color = c.fg_1, .wrap = .word });
        body.style.width = .fill();
        const code_box = try ui.box(cx, .{
            .width = .fill(),
            .padding = .{ .left = 10, .right = 10, .top = 8, .bottom = 8 },
            .background = c.well,
            .border = .{ .width = 0.75, .color = c.border, .radius = 6 },
            .overflow_hidden = true,
        }, .{});
        const code = try ui.text(cx, "curl -fsSL https://example.com/healthcheck.json | jq '.status // \"ok\"'", .{
            .use_monospace_font = true,
            .color = c.fg_1,
        });
        code.style.width = .fill();
        try code_box.appendChild(cx.allocator, code);
        try col.appendChild(cx.allocator, heading);
        try col.appendChild(cx.allocator, body);
        try col.appendChild(cx.allocator, code_box);
        try stage.appendChild(cx.allocator, col);
        try outer.appendChild(cx.allocator, stage);

        const self = try bound.scope.createState(NotesPreview, .{
            .bound = bound,
            .summary = summary,
            .column = col,
            .badge = badge,
            .heading = heading,
            .body = body,
            .code = code,
        });
        bound.refresh_notes_preview = cx.on(NotesPreview, self, refresh);
        self.refresh();
        return outer;
    }

    fn refresh(self: *NotesPreview) void {
        const cx = self.bound.cx;
        const notes = self.bound.controller.model.value.notes;
        const c = S.theme.current();

        var summary_buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&summary_buf, "{s} · {d} px", .{
            appearance_font.notesFontDisplayLabel(notes.font_family),
            notes.font_size,
        })) |txt| {
            self.summary.setTextContent(cx.allocator, txt) catch {};
        } else |_| {}

        var badge_buf: [64]u8 = undefined;
        const width_label = switch (notes.page_width) {
            .narrow => "窄栏 · 680 px",
            .standard => "标准 · 780 px",
            .wide => "宽屏 · 1240 px",
            .full => "铺满 · 100%",
            .custom => std.fmt.bufPrint(&badge_buf, "自定义 · {d} px", .{notes.page_width_px}) catch "自定义",
        };
        self.badge.setTextContent(cx.allocator, width_label) catch {};

        const width_ratio: f32 = switch (notes.page_width) {
            .narrow => 0.54,
            .standard => 0.64,
            .wide => 0.88,
            .full => 1.0,
            .custom => std.math.clamp(@as(f32, @floatFromInt(notes.page_width_px)) / 1400.0, 0.48, 1.0),
        };
        self.column.setStyleInline(cx.allocator, .{
            .width = .{ .percent = width_ratio },
        });

        const heading_text = if (notes.heading_numbering) "1.1 部署检查清单" else "部署检查清单";
        self.heading.setTextContent(cx.allocator, heading_text) catch {};
        const body_size: f32 = @floatFromInt(notes.font_size);
        self.heading.setText(.{
            .content = heading_text,
            .font_size = body_size * 1.25,
            .font_weight = 700,
            .line_height = 1.32,
            .color = c.fg_1,
        });
        self.body.setText(.{
            .content = "ZeroWork 笔记支持中英混排与行内代码 `ssh prod-01`，实时跟随全局主题与玻璃材质。",
            .font_size = body_size,
            .line_height = notes.line_height,
            .color = c.fg_1,
            .wrap = .word,
        });
        self.code.setText(.{
            .content = "curl -fsSL https://example.com/healthcheck.json | jq '.status // \"ok\"'",
            .font_size = @floatFromInt(notes.code_font_size),
            .line_height = 1.55,
            .use_monospace_font = true,
            .color = c.fg_1,
            .wrap = if (notes.code_wrap) .word else .none,
            .text_overflow = if (notes.code_wrap) .clip else .ellipsis,
        });
    }
};
