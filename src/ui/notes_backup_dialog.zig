//! Scoped modal dialog for configuring full notes backup export and previewing
//! backup archive imports (conflict warning + strategy radio cards).
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const Backup = @import("../plugins/notes/backup.zig");
const model = @import("../plugins/notes/model.zig");

pub const Mode = enum { export_config, import_preview };

pub const ExportSubmit = struct {
    selected_libraries: []const model.LibraryId,
    include_versions: bool,
    include_scratchpad: bool,
    include_deleted: bool,
};

pub const Callbacks = struct {
    context: *anyopaque,
    on_export_confirm: *const fn (*anyopaque, ExportSubmit) void,
    on_import_confirm: *const fn (*anyopaque, Backup.ConflictStrategy) void,
    on_cancel: *const fn (*anyopaque) void,
    overlay_owner: ?*ui.Node = null,
};

fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes >= 1024 * 1024) return std.fmt.bufPrint(buf, "{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)}) catch "—";
    if (bytes >= 1024) return std.fmt.bufPrint(buf, "{d:.1} KB", .{@as(f64, @floatFromInt(bytes)) / 1024.0}) catch "—";
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "—";
}

fn formatTimestamp(buf: []u8, ms: i64) []const u8 {
    if (ms <= 0) return "未知时间";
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

const LibItem = struct {
    dialog: *View,
    index: usize,
    fn toggle(self: *LibItem) void {
        if (self.index >= self.dialog.lib_selected.items.len) return;
        self.dialog.lib_selected.items[self.index] = !self.dialog.lib_selected.items[self.index];
        self.dialog.rebuildBody() catch {};
    }
};

const FlagToggle = struct {
    dialog: *View,
    field: enum { versions, scratchpad, deleted },
    fn toggle(self: *FlagToggle) void {
        switch (self.field) {
            .versions => self.dialog.include_versions = !self.dialog.include_versions,
            .scratchpad => self.dialog.include_scratchpad = !self.dialog.include_scratchpad,
            .deleted => self.dialog.include_deleted = !self.dialog.include_deleted,
        }
        self.dialog.rebuildBody() catch {};
    }
};

const StrategyChoice = struct {
    dialog: *View,
    strategy: Backup.ConflictStrategy,
    fn pick(self: *StrategyChoice) void {
        self.dialog.strategy = self.strategy;
        self.dialog.rebuildBody() catch {};
    }
};

pub const View = struct {
    cx: *ui.Cx,
    parent_scope: *ui.Scope,
    body_scope: ?*ui.Scope = null,
    callbacks: Callbacks,
    open: *ui.Signal(bool),
    dialog: *ui.Node,
    body_host: *ui.Node,
    mode: Mode = .export_config,

    // Export state
    lib_ids: std.ArrayList(model.LibraryId) = .empty,
    lib_names: std.ArrayList([]u8) = .empty,
    lib_counts: std.ArrayList(usize) = .empty,
    lib_bytes: std.ArrayList(u64) = .empty,
    lib_selected: std.ArrayList(bool) = .empty,
    include_versions: bool = true,
    include_scratchpad: bool = true,
    include_deleted: bool = false,
    versions_bytes: u64 = 0,
    scratchpad_bytes: u64 = 0,
    deleted_notes: usize = 0,
    deleted_bytes: u64 = 0,
    total_images: usize = 0,

    // Import state
    archive_name: []u8 = &.{},
    exported_at_ms: i64 = 0,
    archive_bytes: u64 = 0,
    counts: Backup.ManifestCounts = .{},
    import_opts: Backup.ManifestOptions = .{},
    conflicting_libraries: usize = 0,
    conflicting_notes: usize = 0,
    has_scratchpad: bool = false,
    strategy: Backup.ConflictStrategy = .smart_merge,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const self = try cx.allocator.create(View);
        errdefer cx.allocator.destroy(self);
        const open = try scope.createSignal(bool, false);
        const modal = try ui.widgets.Modal(.{
            .managed_focus = callbacks.overlay_owner == null,
            .open = open,
            .width = 484,
            .max_height = 560,
            .background = theme.current().overlay,
            .close_on_overlay = false,
            .on_open_change = cx.on(View, self, onOpenChange),
        }).mount(scope, cx);
        if (callbacks.overlay_owner) |owner| {
            _ = try @import("scoped_modal.zig").bind(cx, scope, modal, .{ .owner = .{ .node = owner } });
        } else if (!modal.portaled) if (cx.root) |root| try root.appendChild(cx.allocator, modal.overlay);

        modal.dialog.meta.ownership.meta.test_id = "notes.backup.dialog";
        modal.dialog.setStyleInline(cx.allocator, .{
            .width = .{ .px = 484 },
            .max_height = 560,
            .padding = .{ .left = 20, .right = 20, .top = 18, .bottom = 18 },
            .border = .{ .radius = 15, .width = 0.9, .color = theme.current().border.withAlpha(140) },
        });
        const body_host = try ui.box(cx, .{ .width = .fill(), .direction = .column, .gap = 12, .flex_shrink = 0 }, .{});
        try modal.body.appendChild(cx.allocator, body_host);

        self.* = .{
            .cx = cx,
            .parent_scope = scope,
            .callbacks = callbacks,
            .open = open,
            .dialog = modal.dialog,
            .body_host = body_host,
        };
        try scope.onCleanup(View, self, cleanup);
        return self;
    }

    fn cleanup(self: *View) void {
        if (self.body_scope) |s| s.dispose();
        self.clearExportState();
        self.lib_ids.deinit(self.cx.allocator);
        self.lib_names.deinit(self.cx.allocator);
        self.lib_counts.deinit(self.cx.allocator);
        self.lib_bytes.deinit(self.cx.allocator);
        self.lib_selected.deinit(self.cx.allocator);
        if (self.archive_name.len > 0) self.cx.allocator.free(self.archive_name);
        self.cx.allocator.destroy(self);
    }

    fn clearExportState(self: *View) void {
        for (self.lib_names.items) |n| self.cx.allocator.free(n);
        self.lib_names.clearRetainingCapacity();
        self.lib_ids.clearRetainingCapacity();
        self.lib_counts.clearRetainingCapacity();
        self.lib_bytes.clearRetainingCapacity();
        self.lib_selected.clearRetainingCapacity();
    }

    fn onOpenChange(self: *View, is_open: bool) void {
        if (!is_open) self.callbacks.on_cancel(self.callbacks.context);
    }

    pub fn hide(self: *View) void {
        self.open.set(false);
        self.cx.requestRedraw();
    }

    pub fn showExport(self: *View, stats: *const Backup.Stats) !void {
        self.mode = .export_config;
        self.clearExportState();
        for (stats.library_summaries) |lib| {
            if (lib.deleted) continue;
            try self.lib_ids.append(self.cx.allocator, lib.id);
            try self.lib_names.append(self.cx.allocator, try self.cx.allocator.dupe(u8, lib.name));
            try self.lib_counts.append(self.cx.allocator, lib.note_count);
            try self.lib_bytes.append(self.cx.allocator, lib.byte_size);
            try self.lib_selected.append(self.cx.allocator, true);
        }
        self.include_versions = true;
        self.include_scratchpad = true;
        self.include_deleted = false;
        self.versions_bytes = stats.versions_bytes;
        self.scratchpad_bytes = stats.scratchpad_bytes;
        self.deleted_notes = stats.deleted_notes;
        self.deleted_bytes = stats.deleted_bytes;
        self.total_images = stats.images;
        try self.rebuildBody();
        self.open.set(true);
        self.cx.requestRedraw();
    }

    pub fn showImport(self: *View, preview: *const Backup.ImportPreview) !void {
        self.mode = .import_preview;
        if (self.archive_name.len > 0) self.cx.allocator.free(self.archive_name);
        self.archive_name = try self.cx.allocator.dupe(u8, preview.archive_name);
        self.exported_at_ms = preview.exported_at_ms;
        self.archive_bytes = preview.archive_bytes;
        self.counts = preview.counts;
        self.import_opts = preview.options;
        self.conflicting_libraries = preview.conflicting_libraries;
        self.conflicting_notes = preview.conflicting_notes;
        self.has_scratchpad = preview.has_scratchpad;
        self.strategy = .smart_merge;
        try self.rebuildBody();
        self.open.set(true);
        self.cx.requestRedraw();
    }

    fn handleCancel(self: *View) void {
        self.open.set(false);
        self.callbacks.on_cancel(self.callbacks.context);
    }

    fn handleSelectAll(self: *View) void {
        var all_selected = true;
        for (self.lib_selected.items) |sel| if (!sel) {
            all_selected = false;
            break;
        };
        for (self.lib_selected.items) |*sel| sel.* = !all_selected;
        self.rebuildBody() catch {};
    }

    fn handleExportSubmit(self: *View) void {
        var chosen: std.ArrayList(model.LibraryId) = .empty;
        defer chosen.deinit(self.cx.allocator);
        for (self.lib_ids.items, 0..) |id, i| {
            if (self.lib_selected.items[i]) chosen.append(self.cx.allocator, id) catch return;
        }
        if (chosen.items.len == 0 and !self.include_scratchpad and !self.include_deleted) return;
        self.open.set(false);
        self.callbacks.on_export_confirm(self.callbacks.context, .{
            .selected_libraries = chosen.items,
            .include_versions = self.include_versions,
            .include_scratchpad = self.include_scratchpad,
            .include_deleted = self.include_deleted,
        });
    }

    fn handleImportSubmit(self: *View) void {
        self.open.set(false);
        self.callbacks.on_import_confirm(self.callbacks.context, self.strategy);
    }

    fn ownedText(scope: *ui.Scope, s: []const u8) ![]const u8 {
        return scope.allocator.dupe(u8, s);
    }

    fn rebuildBody(self: *View) !void {
        if (self.body_scope) |s| s.dispose();
        self.body_host.removeAllChildren();
        const scope = try self.parent_scope.childScope();
        self.body_scope = scope;
        const c = theme.current();

        // Shared header
        const header = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 10, .flex_shrink = 0 }, .{});
        const icon = try ui.iconTint(self.cx, if (self.mode == .export_config) ui.icons.upload else ui.icons.download, c.action_accent, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
        try header.appendChild(self.cx.allocator, icon);
        const title_col = try ui.box(self.cx, .{ .direction = .column, .gap = 1, .flex = 1, .min_width = 0 }, .{});
        try title_col.appendChild(self.cx.allocator, try ui.text(self.cx, if (self.mode == .export_config) "导出笔记备份" else "导入笔记备份", .{ .font_size = 13.5, .font_weight = 700, .color = c.fg_1 }));
        try title_col.appendChild(self.cx.allocator, try ui.text(self.cx, if (self.mode == .export_config) "生成可校验的 .zwnotes 备份包" else "预览备份内容并选择冲突处理方式", .{ .font_size = 11, .color = c.fg_2 }));
        try header.appendChild(self.cx.allocator, title_col);
        const close_btn = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = true,
            .a11y_label = "关闭",
            .base_style = ui.BoxStyle{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .padding = ui.Padding.ZERO, .background = c.surface_2, .border = .{ .radius = 13, .width = 0 }, .align_items = .center, .justify = .center, .flex_shrink = 0 },
            .on_click = self.cx.on(View, self, handleCancel),
        }).mount(scope, self.cx);
        try close_btn.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.x, c.fg_2, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
        try header.appendChild(self.cx.allocator, close_btn);
        try self.body_host.appendChild(self.cx.allocator, header);

        if (self.mode == .export_config) {
            try self.buildExportBody(scope, c);
        } else {
            try self.buildImportBody(scope, c);
        }
        self.cx.requestRedraw();
    }

    fn buildExportBody(self: *View, scope: *ui.Scope, c: theme.Colors) !void {
        var sel_libs: usize = 0;
        var sel_notes: usize = 0;
        var sel_bytes: u64 = 0;
        for (self.lib_selected.items, 0..) |sel, i| {
            if (!sel) continue;
            sel_libs += 1;
            sel_notes += self.lib_counts.items[i];
            sel_bytes += self.lib_bytes.items[i];
        }
        if (self.include_versions) sel_bytes += self.versions_bytes;
        if (self.include_scratchpad) sel_bytes += self.scratchpad_bytes;
        if (self.include_deleted) sel_bytes += self.deleted_bytes;

        var buf1: [128]u8 = undefined;
        var buf2: [32]u8 = undefined;
        const summary_bar = try ui.box(self.cx, .{
            .width = .fill(),
            .direction = .row,
            .align_items = .center,
            .justify = .space_between,
            .padding = .{ .left = 12, .right = 12, .top = 9, .bottom = 9 },
            .background = c.action_accent.withAlpha(32),
            .border = .{ .radius = 9, .width = 1, .color = c.action_accent.withAlpha(80) },
            .flex_shrink = 0,
        }, .{});
        try summary_bar.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, std.fmt.bufPrint(&buf1, "已选 {d} 个知识库 · {d} 篇笔记 · {d} 张图片", .{ sel_libs, sel_notes, self.total_images }) catch ""), .{ .font_size = 11.5, .font_weight = 600, .color = c.action_accent }));
        try summary_bar.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, std.fmt.bufPrint(&buf2, "约 {s}", .{formatBytes(&buf2, sel_bytes)}) catch ""), .{ .font_size = 11.5, .font_weight = 600, .color = c.action_accent }));
        try self.body_host.appendChild(self.cx.allocator, summary_bar);

        const lib_hdr = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .justify = .space_between, .align_items = .center, .flex_shrink = 0 }, .{});
        try lib_hdr.appendChild(self.cx.allocator, try ui.text(self.cx, "选择知识库", .{ .font_size = 11, .font_weight = 600, .color = c.fg_2 }));
        const toggle_all = try ui.widgets.Button(.{
            .label = "全选",
            .variant = .ghost,
            .on_click = self.cx.on(View, self, handleSelectAll),
            .base_style = ui.BoxStyle{ .padding = .{ .left = 4, .right = 4, .top = 2, .bottom = 2 }, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 4, .width = 0 } },
        }).mount(scope, self.cx);
        try lib_hdr.appendChild(self.cx.allocator, toggle_all);
        try self.body_host.appendChild(self.cx.allocator, lib_hdr);

        const list = try ui.box(self.cx, .{
            .width = .fill(),
            .max_height = 148,
            .overflow = .scroll,
            .direction = .column,
            .background = c.surface_1,
            .border = .{ .radius = 10, .width = 0.9, .color = c.border.withAlpha(130) },
            .flex_shrink = 0,
        }, .{});
        if (self.lib_ids.items.len == 0) {
            const empty = try ui.box(self.cx, .{ .width = .fill(), .padding = .{ .left = 12, .right = 12, .top = 12, .bottom = 12 } }, .{});
            try empty.appendChild(self.cx.allocator, try ui.text(self.cx, "暂无可导出的知识库", .{ .font_size = 11.5, .color = c.fg_2 }));
            try list.appendChild(self.cx.allocator, empty);
        } else {
            for (self.lib_ids.items, 0..) |_, i| {
                if (i != 0) try list.appendChild(self.cx.allocator, try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 1 }, .background = c.border.withAlpha(90), .flex_shrink = 0 }, .{}));
                const item_cb = try scope.allocator.create(LibItem);
                item_cb.* = .{ .dialog = self, .index = i };
                const row = try ui.widgets.Button(.{
                    .variant = .ghost,
                    .on_click = self.cx.on(LibItem, item_cb, LibItem.toggle),
                    .base_style = ui.BoxStyle{ .width = .fill(), .height = .{ .px = 36 }, .direction = .row, .align_items = .center, .justify = .space_between, .padding = .{ .left = 12, .right = 12 }, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 0, .width = 0 } },
                }).mount(scope, self.cx);
                const left = try ui.box(self.cx, .{ .direction = .row, .align_items = .center, .gap = 8 }, .{});
                const checked = self.lib_selected.items[i];
                const chk = try ui.box(self.cx, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .background = if (checked) c.action_accent else c.surface_1, .border = .{ .radius = 4, .width = 1, .color = if (checked) c.action_accent else c.border }, .align_items = .center, .justify = .center }, .{});
                if (checked) try chk.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.check, theme.actionForeground(c.action_accent), .{ .width = .{ .px = 10 }, .height = .{ .px = 10 } }));
                try left.appendChild(self.cx.allocator, chk);
                try left.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, self.lib_names.items[i]), .{ .font_size = 12, .font_weight = 500, .color = c.fg_1 }));
                try row.appendChild(self.cx.allocator, left);
                var rbuf: [64]u8 = undefined;
                var sbuf: [32]u8 = undefined;
                try row.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, std.fmt.bufPrint(&rbuf, "{d} 篇 · {s}", .{ self.lib_counts.items[i], formatBytes(&sbuf, self.lib_bytes.items[i]) }) catch ""), .{ .font_size = 11, .color = c.fg_2 }));
                try list.appendChild(self.cx.allocator, row);
            }
        }
        try self.body_host.appendChild(self.cx.allocator, list);

        try self.body_host.appendChild(self.cx.allocator, try ui.text(self.cx, "附加内容", .{ .font_size = 11, .font_weight = 600, .color = c.fg_2 }));
        var vb: [32]u8 = undefined;
        var sb: [32]u8 = undefined;
        var db: [48]u8 = undefined;
        var db2: [24]u8 = undefined;
        try self.addFlagRow(scope, c, .versions, self.include_versions, "包含历史版本", try ownedText(scope, formatBytes(&vb, self.versions_bytes)));
        try self.addFlagRow(scope, c, .scratchpad, self.include_scratchpad, "包含快速便签（5 槽位）", try ownedText(scope, formatBytes(&sb, self.scratchpad_bytes)));
        try self.addFlagRow(scope, c, .deleted, self.include_deleted, "包含回收站已删除项", try ownedText(scope, std.fmt.bufPrint(&db, "{d} 篇 · {s}", .{ self.deleted_notes, formatBytes(&db2, self.deleted_bytes) }) catch ""));

        const note_bar = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 10, .right = 10, .top = 7, .bottom = 7 }, .background = c.surface_2, .border = .{ .radius = 8, .width = 0.9, .color = c.border.withAlpha(110) }, .flex_shrink = 0 }, .{});
        try note_bar.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.info, c.fg_2, .{ .width = .{ .px = 13 }, .height = .{ .px = 13 }, .flex_shrink = 0 }));
        try note_bar.appendChild(self.cx.allocator, try ui.text(self.cx, "「本地目录」中的外部 Markdown 文件不随备份打包", .{ .font_size = 10.5, .color = c.fg_2 }));
        try self.body_host.appendChild(self.cx.allocator, note_bar);

        try self.body_host.appendChild(self.cx.allocator, try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 1 }, .background = c.border.withAlpha(110), .flex_shrink = 0 }, .{}));
        const footer = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .justify = .space_between, .flex_shrink = 0 }, .{});
        const draft_hint = try ui.box(self.cx, .{ .direction = .row, .align_items = .center, .gap = 6 }, .{});
        try draft_hint.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.circle_check, c.action_accent, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } }));
        try draft_hint.appendChild(self.cx.allocator, try ui.text(self.cx, "导出前自动保存草稿", .{ .font_size = 10.5, .color = c.fg_2 }));
        try footer.appendChild(self.cx.allocator, draft_hint);

        const btns = try ui.box(self.cx, .{ .direction = .row, .align_items = .center, .gap = 8 }, .{});
        const cancel_btn = try ui.widgets.Button(.{
            .label = "取消",
            .variant = .secondary,
            .on_click = self.cx.on(View, self, handleCancel),
            .base_style = ui.BoxStyle{ .height = .{ .px = 28 }, .padding = .{ .left = 14, .right = 14 }, .background = c.surface_2, .border = .{ .radius = 14, .width = 0 } },
        }).mount(scope, self.cx);
        try btns.appendChild(self.cx.allocator, cancel_btn);
        const submit_btn = try ui.widgets.Button(.{
            .label = "选择位置并导出…",
            .variant = .primary,
            .on_click = self.cx.on(View, self, handleExportSubmit),
            .base_style = ui.BoxStyle{ .height = .{ .px = 28 }, .padding = .{ .left = 16, .right = 16 }, .background = c.action_accent, .border = .{ .radius = 14, .width = 0 } },
        }).mount(scope, self.cx);
        submit_btn.meta.ownership.meta.test_id = "notes.backup.dialog.export_submit";
        try btns.appendChild(self.cx.allocator, submit_btn);
        try footer.appendChild(self.cx.allocator, btns);
        try self.body_host.appendChild(self.cx.allocator, footer);
    }

    fn addFlagRow(self: *View, scope: *ui.Scope, c: theme.Colors, field: @FieldType(FlagToggle, "field"), checked: bool, label: []const u8, meta: []const u8) !void {
        const cb = try scope.allocator.create(FlagToggle);
        cb.* = .{ .dialog = self, .field = field };
        const row = try ui.widgets.Button(.{
            .variant = .ghost,
            .on_click = self.cx.on(FlagToggle, cb, FlagToggle.toggle),
            .base_style = ui.BoxStyle{ .width = .fill(), .height = .{ .px = 26 }, .direction = .row, .align_items = .center, .justify = .space_between, .padding = .{ .left = 2, .right = 2 }, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 6, .width = 0 } },
        }).mount(scope, self.cx);
        const left = try ui.box(self.cx, .{ .direction = .row, .align_items = .center, .gap = 8 }, .{});
        const chk = try ui.box(self.cx, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .background = if (checked) c.action_accent else c.surface_1, .border = .{ .radius = 4, .width = 1, .color = if (checked) c.action_accent else c.border }, .align_items = .center, .justify = .center }, .{});
        if (checked) try chk.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.check, theme.actionForeground(c.action_accent), .{ .width = .{ .px = 10 }, .height = .{ .px = 10 } }));
        try left.appendChild(self.cx.allocator, chk);
        try left.appendChild(self.cx.allocator, try ui.text(self.cx, label, .{ .font_size = 12, .color = if (checked) c.fg_1 else c.fg_2 }));
        try row.appendChild(self.cx.allocator, left);
        try row.appendChild(self.cx.allocator, try ui.text(self.cx, meta, .{ .font_size = 11, .color = c.fg_2 }));
        try self.body_host.appendChild(self.cx.allocator, row);
    }

    fn buildImportBody(self: *View, scope: *ui.Scope, c: theme.Colors) !void {
        const info_card = try ui.box(self.cx, .{ .width = .fill(), .direction = .column, .gap = 4, .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 }, .background = c.surface_1, .border = .{ .radius = 10, .width = 0.9, .color = c.border.withAlpha(130) }, .flex_shrink = 0 }, .{});
        const top_row = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .justify = .space_between, .gap = 8 }, .{});
        try top_row.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, self.archive_name), .{ .font_size = 11.5, .font_weight = 600, .color = c.fg_1, .text_overflow = .ellipsis }));
        const badge = try ui.box(self.cx, .{ .padding = .{ .left = 8, .right = 8, .top = 2, .bottom = 2 }, .background = c.action_accent.withAlpha(36), .border = .{ .radius = 10, .width = 0 }, .flex_shrink = 0 }, .{});
        try badge.appendChild(self.cx.allocator, try ui.text(self.cx, "校验通过", .{ .font_size = 10, .font_weight = 600, .color = c.action_accent }));
        try top_row.appendChild(self.cx.allocator, badge);
        try info_card.appendChild(self.cx.allocator, top_row);
        var b1: [160]u8 = undefined;
        try info_card.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, std.fmt.bufPrint(&b1, "{d} 个知识库 · {d} 篇笔记 · {d} 张图片{s}", .{
            self.counts.libraries,
            self.counts.notes,
            self.counts.images,
            if (self.counts.versions > 0 or self.has_scratchpad) " · 含历史版本/便签" else "",
        }) catch ""), .{ .font_size = 11, .color = c.fg_2 }));
        var ts_buf: [32]u8 = undefined;
        var sz_buf: [32]u8 = undefined;
        var b2: [96]u8 = undefined;
        try info_card.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, std.fmt.bufPrint(&b2, "导出于 {s} · {s}", .{ formatTimestamp(&ts_buf, self.exported_at_ms), formatBytes(&sz_buf, self.archive_bytes) }) catch ""), .{ .font_size = 10, .color = c.fg_2 }));
        try self.body_host.appendChild(self.cx.allocator, info_card);

        if (self.conflicting_libraries > 0 or self.conflicting_notes > 0) {
            const warn = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 10, .right = 10, .top = 8, .bottom = 8 }, .background = theme.current().warn_ink.withAlpha(32), .border = .{ .radius = 8, .width = 0.9, .color = theme.current().warn_ink.withAlpha(90) }, .flex_shrink = 0 }, .{});
            try warn.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.triangle_alert, c.warn_ink, .{ .width = .{ .px = 13 }, .height = .{ .px = 13 }, .flex_shrink = 0 }));
            var wb: [128]u8 = undefined;
            try warn.appendChild(self.cx.allocator, try ui.text(self.cx, try ownedText(scope, std.fmt.bufPrint(&wb, "检测到 {d} 个同 ID 知识库、{d} 篇笔记与本地内容存在差异", .{ self.conflicting_libraries, self.conflicting_notes }) catch ""), .{ .font_size = 11, .font_weight = 500, .color = c.warn_ink }));
            try self.body_host.appendChild(self.cx.allocator, warn);
        }

        try self.body_host.appendChild(self.cx.allocator, try ui.text(self.cx, "冲突处理方式", .{ .font_size = 11, .font_weight = 600, .color = c.fg_2 }));
        try self.addStrategyCard(scope, c, .smart_merge, "智能合并", "推荐", "新项直接导入；差异笔记保留本地并另存备份副本；快速便签仅填充空槽位。");
        try self.addStrategyCard(scope, c, .as_new_libraries, "作为新知识库导入", null, "重新生成全部知识库与笔记 ID，与现有数据完全隔离，不覆盖任何内容。");
        try self.addStrategyCard(scope, c, .overwrite_matching_ids, "以备份覆盖同 ID 笔记", null, "覆盖前自动保存本地旧正文至历史版本；不删除备份中不存在的知识库。");

        try self.body_host.appendChild(self.cx.allocator, try ui.text(self.cx, "导入前已校验全部文件 SHA-256，校验失败不会修改现有笔记。", .{ .font_size = 10.5, .color = c.fg_2 }));
        try self.body_host.appendChild(self.cx.allocator, try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 1 }, .background = c.border.withAlpha(110), .flex_shrink = 0 }, .{}));
        const footer = try ui.box(self.cx, .{ .width = .fill(), .direction = .row, .align_items = .center, .justify = .end, .gap = 8, .flex_shrink = 0 }, .{});
        const cancel_btn = try ui.widgets.Button(.{
            .label = "取消",
            .variant = .secondary,
            .on_click = self.cx.on(View, self, handleCancel),
            .base_style = ui.BoxStyle{ .height = .{ .px = 28 }, .padding = .{ .left = 14, .right = 14 }, .background = c.surface_2, .border = .{ .radius = 14, .width = 0 } },
        }).mount(scope, self.cx);
        try footer.appendChild(self.cx.allocator, cancel_btn);
        const submit_btn = try ui.widgets.Button(.{
            .label = "开始导入",
            .variant = .primary,
            .on_click = self.cx.on(View, self, handleImportSubmit),
            .base_style = ui.BoxStyle{ .height = .{ .px = 28 }, .padding = .{ .left = 16, .right = 16 }, .background = c.action_accent, .border = .{ .radius = 14, .width = 0 } },
        }).mount(scope, self.cx);
        submit_btn.meta.ownership.meta.test_id = "notes.backup.dialog.import_submit";
        try footer.appendChild(self.cx.allocator, submit_btn);
        try self.body_host.appendChild(self.cx.allocator, footer);
    }

    fn addStrategyCard(self: *View, scope: *ui.Scope, c: theme.Colors, strategy: Backup.ConflictStrategy, title: []const u8, badge_opt: ?[]const u8, desc: []const u8) !void {
        const selected = self.strategy == strategy;
        const cb = try scope.allocator.create(StrategyChoice);
        cb.* = .{ .dialog = self, .strategy = strategy };
        const card = try ui.widgets.Button(.{
            .variant = .ghost,
            .on_click = self.cx.on(StrategyChoice, cb, StrategyChoice.pick),
            .base_style = ui.BoxStyle{
                .width = .fill(),
                .direction = .column,
                .align_items = .start,
                .gap = 4,
                .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
                .background = if (selected) c.action_accent.withAlpha(24) else c.surface_1,
                .border = .{ .radius = 10, .width = if (selected) 1.5 else 0.9, .color = if (selected) c.action_accent else c.border.withAlpha(130) },
                .flex_shrink = 0,
            },
        }).mount(scope, self.cx);
        const top = try ui.box(self.cx, .{ .direction = .row, .align_items = .center, .gap = 8 }, .{});
        const radio = try ui.box(self.cx, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .background = if (selected) c.action_accent else c.surface_1, .border = .{ .radius = 7, .width = 1.2, .color = if (selected) c.action_accent else c.border }, .align_items = .center, .justify = .center }, .{});
        if (selected) try radio.appendChild(self.cx.allocator, try ui.box(self.cx, .{ .width = .{ .px = 6 }, .height = .{ .px = 6 }, .background = theme.actionForeground(c.action_accent), .border = .{ .radius = 3, .width = 0 } }, .{}));
        try top.appendChild(self.cx.allocator, radio);
        try top.appendChild(self.cx.allocator, try ui.text(self.cx, title, .{ .font_size = 12, .font_weight = if (selected) 600 else 500, .color = c.fg_1 }));
        if (badge_opt) |b| {
            const pill = try ui.box(self.cx, .{ .padding = .{ .left = 6, .right = 6, .top = 1, .bottom = 1 }, .background = c.action_accent.withAlpha(36), .border = .{ .radius = 8, .width = 0 } }, .{});
            try pill.appendChild(self.cx.allocator, try ui.text(self.cx, b, .{ .font_size = 9.5, .font_weight = 600, .color = c.action_accent }));
            try top.appendChild(self.cx.allocator, pill);
        }
        try card.appendChild(self.cx.allocator, top);
        try card.appendChild(self.cx.allocator, try ui.text(self.cx, desc, .{ .font_size = 10.5, .color = c.fg_2, .wrap = .word }));
        try self.body_host.appendChild(self.cx.allocator, card);
    }
};
