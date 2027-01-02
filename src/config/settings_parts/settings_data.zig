const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const config = @import("../config.zig");
const controls = @import("settings_controls.zig");

pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.data");
    const query = bound.controller.search_query;
    if (binding.matches(query, "位置 凭据 钥匙串 本地 配置目录 缓存 诊断 600 config_dir cache_dir logs_dir")) {
        const section = try page.section("位置与凭据", "存储方式与数据目录", ui.icons.folder, 56, "settings.data.location", null);
        const storage = readPath(bound, "credential_storage");
        if (std.mem.eql(u8, storage, "本地文件")) {
            try section.iconActionWithSubtitle("凭据存储", "当前使用本地存储", "切换到钥匙串…", ui.icons.lock, "settings.data.credential_keychain", .credential_keychain);
        } else {
            try section.iconActionWithSubtitle("凭据存储", "当前使用 macOS 钥匙串", "切换到本地存储…", ui.icons.lock, "settings.data.credential_local", .credential_local);
        }
        if (bound.hooks.read) |read| {
            if (read(bound.hooks.context, .{ .section = "data", .key = "credential_import_pending" })) |value| {
                if (value == .boolean and value.boolean) try section.iconAction("已有本地凭据", "导入到钥匙串…", ui.icons.lock, "settings.data.credential_import", .credential_keychain);
            }
            if (read(bound.hooks.context, .{ .section = "data", .key = "config_path" })) |value| try section.readonly("配置文件", value.text);
            if (read(bound.hooks.context, .{ .section = "data", .key = "hosts_path" })) |value| try section.readonly("主机配置", value.text);
        }
        try section.readonly("缓存目录", readPath(bound, "cache_dir"));
        try section.readonly("诊断日志目录", readPath(bound, "logs_dir"));
        try section.readonly("配置文件权限", "仅当前用户可读写 · 600");
    }
    if (binding.matches(query, "会话记录 日志 缓冲 上限 快照 间隔 保留 天数 导出格式 ring_mb checkpoint_sec retention_days export_format")) {
        const section = try page.section("会话记录", "缓冲、快照与保留策略", ui.icons.database, 57, "settings.data.history", null);
        try section.input(.{ .section = "log", .key = "ring_mb" }, "每会话缓冲上限（MiB）", "", null);
        try section.input(.{ .section = "log", .key = "checkpoint_sec" }, "快照间隔（秒）", "", null);
        try section.input(.{ .section = "log", .key = "retention_days" }, "保留天数", "", null);
        try section.select(.{ .section = "log", .key = "export_format" }, "会话导出格式", "", &[_]ui.widgets.SelectOption{ .{ .value = "txt_cast", .label = ".txt + .cast" }, .{ .value = "txt", .label = ".txt" }, .{ .value = "cast", .label = ".cast" } }, null);
    }
    if (binding.matches(query, "导出 清理 清空 清除 全部 应用 数据 删除 会话 诊断 日志 笔记 备份 迁移 export clear backup")) {
        const section = try page.section("导出与清理", "导出诊断信息与清理应用数据", ui.icons.file_text, 58, "settings.data.actions", null);
        try section.iconActionWithSubtitle("笔记整库备份", "导出或导入全部知识库、图片与快速便签", "前往备份…", ui.icons.archive, "settings.data.notes_backup", .open_notes_backup);
        try section.iconActionWithSubtitle("应用诊断日志", "导出脱敏后的运行与网络诊断信息", "导出日志…", ui.icons.upload, "settings.data.export_logs", .export_logs);
        try section.iconActionWithSubtitle("已结束会话记录", "清理已关闭会话的本地滚动缓存", "清理记录…", ui.icons.trash_2, "settings.data.clear_logs", .clear_logs);
        try section.iconActionWithSubtitle("全部应用数据", "移除配置、主机记录与缓存数据，不可撤销", "清除全部数据…", ui.icons.triangle_alert, "settings.data.clear_all", .clear_all);
    }
    return page.finish();
}
fn historySummary(value: config.Config, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "缓冲 {d} MiB · 每 {d} 秒快照 · 保留 {d} 天", .{ value.log.ring_mb, value.log.checkpoint_sec, value.log.retention_days });
}

fn readPath(bound: *binding.Binding, key: []const u8) []const u8 {
    if (bound.hooks.read) |read| if (read(bound.hooks.context, .{ .section = "data", .key = key })) |value| return value.text;
    return "由应用管理";
}
