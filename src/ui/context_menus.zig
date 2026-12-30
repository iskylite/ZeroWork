const std = @import("std");
const actions = @import("../host/actions.zig");
const capabilities = @import("../host/capability_snapshot.zig");

pub const Kind = enum { terminal, host_asset, session_ended, tab };
pub const Action = enum {
    ask_ai,
    copy,
    paste,
    upload_file,
    download_file,
    toggle_block_selection,
    toggle_timestamp,
    history,
    command_history,
    search,
    export_selection,
    new_tab,
    open_in_current_group,
    duplicate_into_group,
    new_window,
    move_to_new_window,
    move_to_other_window,
    reuse_connection,
    clone_host,
    edit_host,
    export_host_config,
    save_host,
    pin_host,
    move_group,
    delete_host,
    reconnect,
    close_session,
    // Tab (page) context menu, mockup-tab-context.
    join_session_group,
    rename_tab,
    tab_color,
    clone_session,
    view_jump_chain,
    open_theme,
    export_session,
    close_others,
    start_background_socks,
    manage_background_socks,
};

pub const Item = struct {
    action: Action,
    label: []const u8,
    icon: []const u8 = "•",
    shortcut: ?[]const u8 = null,
    separator_before: bool = false,
    danger: bool = false,
};

pub fn isVisible(action: Action, context: Context) bool {
    if (action == .duplicate_into_group and !context.single_session) return false;
    if (action == .move_to_other_window and !context.has_other_window) return false;
    if (context.has_saved_connection) |saved| if (!saved and action == .edit_host) return false;
    if (context.has_exportable_node_config) |exportable| if (!exportable and action == .export_host_config) return false;
    if (action == .save_host and !context.has_unsaved_connection) return false;
    if (context.capability_snapshot) |snapshot| if (catalogAction(action)) |id| return actions.project(id, snapshot).visible;
    return true;
}
pub fn projection(action: Action, context: Context) ?capabilities.Projection {
    const snapshot = context.capability_snapshot orelse return null;
    return actions.project(catalogAction(action) orelse return null, snapshot);
}
/// The menu maps labels to the shared business catalog, never maintains a
/// second provider/capability table of its own.
fn catalogAction(action: Action) ?actions.ActionId {
    return switch (action) {
        .ask_ai => .toggle_ai,
        .copy => .copy,
        .paste => .paste,
        .upload_file => .upload,
        .download_file => .download,
        .toggle_block_selection, .search => .search_terminal,
        .toggle_timestamp => .toggle_timestamp,
        .history => .open_history,
        .command_history => .open_history,
        .export_selection, .export_session => .export_record,
        .new_tab, .reuse_connection => .create_sibling_session,
        .edit_host => .edit_connection,
        .save_host => .save_connection,
        .reconnect => .reconnect,
        .close_session => .request_close,
        .join_session_group => .join_group,
        .rename_tab => .rename_tab,
        .clone_session, .duplicate_into_group => .duplicate_session,
        .view_jump_chain => .open_route_details,
        .open_theme => .open_theme_chooser,
        .close_others => .close_other_tabs,
        .start_background_socks, .manage_background_socks => .toggle_socks,
        else => null,
    };
}
fn retainedReadOnlyAction(action: Action) bool {
    return switch (action) {
        .copy, .toggle_block_selection, .toggle_timestamp, .history, .command_history, .search, .export_selection, .export_session, .open_theme => true,
        else => false,
    };
}
pub fn isEnabled(action: Action, context: Context) bool {
    if (!isVisible(action, context)) return false;
    if (projection(action, context)) |value| if (!value.enabled) {
        const allow_retained = context.session_ended and context.retained_terminal_available and retainedReadOnlyAction(action) and !context.capability_snapshot.?.closed;
        if (!allow_retained) return false;
    };
    return switch (action) {
        .open_in_current_group => context.group_target_available,
        .duplicate_into_group => context.single_session and !context.read_only and !context.session_ended and
            (if (context.capability_snapshot) |snapshot| actions.project(.join_group, snapshot).enabled else true),
        .new_window => context.new_window_available,
        .move_to_new_window => context.can_move_to_new_window,
        .move_to_other_window => context.has_other_window and context.can_transfer_tab,
        .reuse_connection => context.reuse_connection_available and !context.session_ended,
        .ask_ai => context.has_selection and context.ai_selection_available,
        .copy, .export_selection => context.has_selection,
        .reconnect => context.session_ended,
        .paste => !context.read_only and !context.session_ended,
        .upload_file, .download_file => (context.capability_snapshot != null or context.transfer_available) and !context.read_only and !context.session_ended,
        .join_session_group => !context.read_only and !context.session_ended,
        .close_others => context.multi_tabs,
        .start_background_socks => context.background_socks and !context.background_active,
        .manage_background_socks => context.background_socks and context.background_active,
        else => true,
    };
}

pub const Context = struct {
    capability_snapshot: ?capabilities.Snapshot = null,
    has_saved_connection: ?bool = null,
    has_exportable_node_config: ?bool = null,
    has_unsaved_connection: bool = false,
    new_window_available: bool = false,
    can_move_to_new_window: bool = false,
    can_transfer_tab: bool = false,
    has_other_window: bool = false,
    reuse_connection_available: bool = false,
    local_session: bool = false,
    read_only: bool = false,
    has_selection: bool = false,
    ai_selection_available: bool = true,
    retained_terminal_available: bool = false,
    session_ended: bool = false,
    /// Tab menu: "关闭其他页签" needs more than one open tab.
    multi_tabs: bool = false,
    transfer_available: bool = false,
    background_socks: bool = false,
    background_active: bool = false,
    group_target_available: bool = false,
    single_session: bool = false,
};

pub fn items(kind: Kind, context: Context) []const Item {
    return switch (kind) {
        .terminal => if (context.local_session)
            (if (context.session_ended) &local_terminal_ended else &local_terminal)
        else if (context.session_ended)
            &terminal_ended
        else
            &terminal_live,
        .host_asset => if (context.background_socks) (if (context.background_active) &host_background_active else &host_background_available) else &host_asset,
        .session_ended => if (context.local_session) &local_tab else &session_ended,
        .tab => if (context.local_session) &local_tab else &tab_menu,
    };
}

/// Reserve the complete menu before the popover chooses its side. Hidden
/// actions pass the group separator to the next visible item.
pub fn panelSize(kind: Kind, context: Context) @import("overlay_anchor.zig").Size {
    const width: f32 = switch (kind) {
        .host_asset => 258,
        .tab => if (context.local_session) 284 else 258,
        .terminal => 280,
        .session_ended => if (context.local_session) 284 else 240,
    };
    var height: usize = 18;
    if (kind == .host_asset) height += 25;
    if (kind == .terminal and !context.local_session) height += 35;
    var separator = false;
    var has_row = false;
    for (items(kind, context)) |item| {
        separator = separator or item.separator_before;
        if (!isVisible(item.action, context)) continue;
        if (separator and has_row) height += 9;
        height += 30;
        separator = false;
        has_row = true;
    }
    return .{ .width = width, .height = @floatFromInt(height) };
}

test "menu bounds include headings and only the visible rows and separators" {
    try std.testing.expectEqual(@as(f32, 400), panelSize(.host_asset, .{ .background_socks = true }).height);
    try std.testing.expectEqual(@as(f32, 370), panelSize(.host_asset, .{}).height);
    try std.testing.expectEqual(@as(f32, 414), panelSize(.tab, .{ .local_session = true, .single_session = true }).height);
    try std.testing.expectEqual(@as(f32, 504), panelSize(.tab, .{ .single_session = true, .has_saved_connection = true }).height);
    try std.testing.expectEqual(@as(f32, 440), panelSize(.terminal, .{ .single_session = true }).height);
}

/// Tab (page) context menu — mockup-tab-context: session lifecycle and
/// per-tab configuration; deliberately disjoint from terminal text actions.
const tab_menu = [_]Item{
    .{ .action = .new_tab, .label = "新标签连接", .icon = "plus" },
    .{ .action = .reuse_connection, .label = "复用连接", .icon = "copy" },
    .{ .action = .new_window, .label = "新窗口连接", .icon = "app-window" },
    .{ .action = .move_to_new_window, .label = "移至新窗口", .icon = "app-window" },
    .{ .action = .move_to_other_window, .label = "移至其他窗口", .icon = "arrow-up-right" },
    .{ .action = .join_session_group, .label = "加入会话组…", .icon = "group", .separator_before = true },
    .{ .action = .duplicate_into_group, .label = "复制并创建会话组", .icon = "panels-top-left" },
    .{ .action = .edit_host, .label = "编辑主机配置", .icon = "settings", .separator_before = true },
    .{ .action = .save_host, .label = "保存连接配置", .icon = "save" },
    .{ .action = .export_host_config, .label = "导出节点配置", .icon = "clipboard-copy" },
    .{ .action = .view_jump_chain, .label = "通信链路", .icon = "network" },
    .{ .action = .export_session, .label = "导出记录", .icon = "download" },
    .{ .action = .rename_tab, .label = "重命名页签", .icon = "pencil", .shortcut = "⌘⇧R", .separator_before = true },
    .{ .action = .tab_color, .label = "页签颜色", .icon = "palette" },
    .{ .action = .open_theme, .label = "全局主题", .icon = "palette" },
    .{ .action = .close_others, .label = "关闭其他页签", .icon = "x", .separator_before = true },
    .{ .action = .close_session, .label = "断开并关闭", .icon = "⏻", .shortcut = "⌘W", .danger = true },
};

// Mount delivered Local services only; never inherit remote asset operations.
const local_tab = [_]Item{
    .{ .action = .clone_session, .label = "复制会话与目录", .icon = "copy" },
    .{ .action = .new_tab, .label = "新建本地会话", .icon = "plus" },
    .{ .action = .move_to_new_window, .label = "移至新窗口", .icon = "app-window" },
    .{ .action = .move_to_other_window, .label = "移至其他窗口", .icon = "arrow-up-right" },
    .{ .action = .search, .label = "搜索终端", .icon = "search", .shortcut = "⌘F", .separator_before = true },
    .{ .action = .command_history, .label = "命令历史", .icon = "list-restart" },
    .{ .action = .history, .label = "当前会话历史", .icon = "history" },
    .{ .action = .export_session, .label = "导出会话记录", .icon = "download" },
    .{ .action = .join_session_group, .label = "加入会话组…", .icon = "group", .separator_before = true },
    .{ .action = .duplicate_into_group, .label = "复制并创建会话组", .icon = "panels-top-left" },
    .{ .action = .rename_tab, .label = "重命名", .icon = "pencil", .shortcut = "⌘⇧R", .separator_before = true },
    .{ .action = .tab_color, .label = "页签颜色", .icon = "palette" },
    .{ .action = .close_session, .label = "关闭本地会话", .icon = "x", .shortcut = "⌘W", .danger = true, .separator_before = true },
};
const local_terminal = [_]Item{
    .{ .action = .copy, .label = "复制选区", .icon = "copy", .shortcut = "⌘C" },
    .{ .action = .paste, .label = "粘贴", .icon = "clipboard", .shortcut = "⌘V / 右键" },
    .{ .action = .toggle_block_selection, .label = "矩形选择", .icon = "text-select", .shortcut = "⌥ + 拖拽" },
    .{ .action = .search, .label = "在终端中搜索", .icon = "search", .shortcut = "⌘F", .separator_before = true },
    .{ .action = .command_history, .label = "命令历史", .icon = "list-restart" },
    .{ .action = .history, .label = "当前会话历史", .icon = "history" },
    .{ .action = .export_selection, .label = "导出选中内容…", .icon = "download" },
    .{ .action = .duplicate_into_group, .label = "复制并创建会话组", .icon = "panels-top-left", .separator_before = true },
    .{ .action = .toggle_timestamp, .label = "时间戳", .icon = "clock" },
    .{ .action = .open_theme, .label = "全局主题", .icon = "palette" },
};
const local_terminal_ended = local_terminal ++ [_]Item{
    .{ .action = .close_session, .label = "关闭本地会话", .icon = "x", .separator_before = true, .danger = true },
};

test "local menus expose current local capabilities without remote or future operations" {
    for ([_]Kind{ .tab, .session_ended }) |kind| {
        const list = items(kind, .{ .local_session = true });
        try std.testing.expectEqual(@as(usize, 13), list.len);
        const order = [_]Action{ .clone_session, .new_tab, .move_to_new_window, .move_to_other_window, .search, .command_history, .history, .export_session, .join_session_group, .duplicate_into_group, .rename_tab, .tab_color, .close_session };
        for (list, order) |item, action| try std.testing.expectEqual(action, item.action);
        try std.testing.expect(list[0].shortcut == null);
        for (list) |item| try std.testing.expect(item.action != .edit_host and item.action != .view_jump_chain and item.action != .reconnect);
    }
    const context: Context = .{ .local_session = true };
    try std.testing.expect(!isEnabled(.copy, context));
    try std.testing.expect(isEnabled(.paste, context));
    try std.testing.expect(!isEnabled(.paste, .{ .local_session = true, .read_only = true }));
    try std.testing.expect(isEnabled(.copy, .{ .local_session = true, .read_only = true, .has_selection = true }));
    try std.testing.expect(!isEnabled(.export_selection, context));
    const terminal = items(.terminal, context);
    try std.testing.expectEqual(Action.command_history, terminal[4].action);
    try std.testing.expectEqual(Action.history, terminal[5].action);
    try std.testing.expectEqual(Action.search, terminal[3].action);
    try std.testing.expectEqual(Action.export_selection, terminal[6].action);
}

test "new-window action stays unavailable until shared application host supports it" {
    try std.testing.expect(!isEnabled(.new_window, .{}));
    try std.testing.expect(isEnabled(.new_window, .{ .new_window_available = true }));
}

const terminal_live = [_]Item{
    .{ .action = .copy, .label = "复制", .icon = "⧉", .shortcut = "⌘C" },
    .{ .action = .paste, .label = "粘贴", .icon = "📋", .shortcut = "⌘V" },
    .{ .action = .ask_ai, .label = "问 AI（附选中输出）", .icon = "✨", .shortcut = "⌘J" },
    .{ .action = .toggle_block_selection, .label = "矩形块选模式", .icon = "▭", .shortcut = "⌥ + 拖拽" },
    .{ .action = .search, .label = "在终端中搜索", .icon = "🔍", .shortcut = "⌘F", .separator_before = true },
    .{ .action = .command_history, .label = "命令历史", .icon = "list-restart" },
    .{ .action = .history, .label = "历史回溯", .icon = "📜", .shortcut = "@log" },
    .{ .action = .upload_file, .label = "上传文件", .icon = "upload", .separator_before = true },
    .{ .action = .download_file, .label = "下载文件", .icon = "download" },
    .{ .action = .export_selection, .label = "导出选中内容…", .icon = "⇪" },
    .{ .action = .duplicate_into_group, .label = "复制并创建会话组", .icon = "panels-top-left", .separator_before = true },
    .{ .action = .toggle_timestamp, .label = "时间戳侧栏", .icon = "🕐", .shortcut = "@ts" },
};

const terminal_ended = [_]Item{
    .{ .action = .reconnect, .label = "重新连接", .icon = "refresh-cw" },
    .{ .action = .copy, .label = "复制", .icon = "copy", .shortcut = "⌘C", .separator_before = true },
    .{ .action = .search, .label = "在终端中搜索", .icon = "search", .shortcut = "⌘F" },
    .{ .action = .command_history, .label = "命令历史", .icon = "list-restart" },
    .{ .action = .history, .label = "历史回溯", .icon = "history", .shortcut = "@log" },
    .{ .action = .export_selection, .label = "导出选中内容…", .icon = "download" },
    .{ .action = .toggle_timestamp, .label = "时间戳侧栏", .icon = "clock", .shortcut = "@ts", .separator_before = true },
    .{ .action = .open_theme, .label = "全局主题", .icon = "palette" },
    .{ .action = .close_session, .label = "关闭会话", .icon = "power", .danger = true, .separator_before = true },
};

const host_asset = [_]Item{
    .{ .action = .new_tab, .label = "新标签连接", .icon = "▶", .shortcut = "双击" },
    .{ .action = .new_window, .label = "新窗口连接", .icon = "🗔" },
    .{ .action = .open_in_current_group, .label = "在当前会话组内打开", .icon = "panels-top-left" },
    .{ .action = .history, .label = "历史会话", .icon = "📜", .separator_before = true },
    .{ .action = .edit_host, .label = "编辑主机配置", .icon = "✏️" },
    .{ .action = .clone_host, .label = "复制主机配置", .icon = "⧉" },
    .{ .action = .export_host_config, .label = "导出节点配置", .icon = "clipboard-copy" },
    .{ .action = .pin_host, .label = "置顶主机", .icon = "📌", .separator_before = true },
    .{ .action = .move_group, .label = "移动到分组", .icon = "folder-input", .shortcut = "›" },
    .{ .action = .delete_host, .label = "删除主机资产", .icon = "🗑", .danger = true, .separator_before = true },
};
const host_background_available = host_asset[0..4].* ++ [_]Item{.{ .action = .start_background_socks, .label = "仅开启 SOCKS5 转发", .icon = "plug-zap" }} ++ host_asset[4..].*;
const host_background_active = host_asset[0..4].* ++ [_]Item{.{ .action = .manage_background_socks, .label = "管理后台转发", .icon = "plug-zap" }} ++ host_asset[4..].*;

test "background SOCKS menu exposes only saved SSH capability and original background management" {
    const absent = items(.host_asset, .{});
    for (absent) |item| try std.testing.expect(item.action != .start_background_socks and item.action != .manage_background_socks);
    const available = items(.host_asset, .{ .background_socks = true });
    try std.testing.expectEqual(Action.start_background_socks, available[4].action);
    try std.testing.expect(isEnabled(available[4].action, .{ .background_socks = true }));
    const active = items(.host_asset, .{ .background_socks = true, .background_active = true });
    try std.testing.expectEqual(Action.manage_background_socks, active[4].action);
    try std.testing.expect(!isEnabled(.start_background_socks, .{ .background_socks = true, .background_active = true }));
}

const session_ended = [_]Item{
    .{ .action = .reconnect, .label = "重新连接", .icon = "↻", .shortcut = "" },
    .{ .action = .history, .label = "回溯历史 @log", .icon = "📜" },
    .{ .action = .close_session, .label = "关闭", .icon = "✕", .separator_before = true },
};

test "menu actions respect selection and session context" {
    try std.testing.expect(!isEnabled(.copy, .{}));
    try std.testing.expect(isEnabled(.copy, .{ .has_selection = true }));
    try std.testing.expect(!isEnabled(.reconnect, .{}));
    try std.testing.expect(isEnabled(.reconnect, .{ .session_ended = true }));
    try std.testing.expect(!isEnabled(.open_in_current_group, .{}));
    try std.testing.expect(isEnabled(.open_in_current_group, .{ .group_target_available = true }));
    try std.testing.expect(isEnabled(.duplicate_into_group, .{ .single_session = true }));
    try std.testing.expect(!isEnabled(.duplicate_into_group, .{ .single_session = true, .read_only = true }));
    try std.testing.expect(!isVisible(.duplicate_into_group, .{ .single_session = false }));
}

test "context menus keep terminal and host actions separate" {
    const terminal = items(.terminal, .{});
    const host = items(.host_asset, .{});
    try std.testing.expectEqual(@as(usize, 12), terminal.len);
    try std.testing.expectEqual(Action.duplicate_into_group, terminal[10].action);
    try std.testing.expectEqual(Action.copy, terminal[0].action);
    try std.testing.expectEqual(Action.new_tab, host[0].action);
    try std.testing.expectEqual(Action.export_host_config, host[6].action);
    try std.testing.expect(host[9].danger);
    try std.testing.expectEqual(Action.reconnect, items(.session_ended, .{ .session_ended = true })[0].action);
}

test "tab menu carries session lifecycle actions, disjoint from text ops" {
    const tab = items(.tab, .{});
    try std.testing.expectEqual(@as(usize, 17), tab.len);
    try std.testing.expectEqual(Action.export_host_config, tab[9].action);
    try std.testing.expectEqual(Action.rename_tab, tab[12].action);
    // Terminal text operations never appear on the tab menu (zero-overlap rule).
    for (tab) |item| {
        try std.testing.expect(item.action != .copy);
        try std.testing.expect(item.action != .paste);
        try std.testing.expect(item.action != .search);
    }
    // Danger styling on disconnect+close.
    try std.testing.expect(tab[16].danger);
    try std.testing.expectEqual(Action.close_session, tab[16].action);
    // "Close others" requires multiple open tabs.
    try std.testing.expect(!isEnabled(.close_others, .{ .multi_tabs = false }));
    try std.testing.expect(isEnabled(.close_others, .{ .multi_tabs = true }));
    try std.testing.expect(!isVisible(.export_host_config, .{ .has_exportable_node_config = false }));
    try std.testing.expect(isVisible(.export_host_config, .{ .has_exportable_node_config = true }));
}

test "SSH connection actions are confined to the tab menu" {
    const tab = items(.tab, .{});
    try std.testing.expectEqual(Action.new_tab, tab[0].action);
    try std.testing.expectEqual(Action.reuse_connection, tab[1].action);
    try std.testing.expectEqual(Action.new_window, tab[2].action);
    for ([_]Context{ .{}, .{ .has_selection = true }, .{ .local_session = true } }) |context| {
        for (items(.terminal, context)) |item| {
            try std.testing.expect(item.action != .new_tab and item.action != .reuse_connection and item.action != .new_window);
        }
    }
    try std.testing.expect(!isEnabled(.reuse_connection, .{}));
    try std.testing.expect(isEnabled(.reuse_connection, .{ .reuse_connection_available = true }));
    try std.testing.expect(!isEnabled(.reuse_connection, .{ .reuse_connection_available = true, .session_ended = true }));
}

test "tab menu connection actions distinguish saved assets from temporary remote sessions" {
    const temporary: Context = .{ .has_saved_connection = false, .has_unsaved_connection = true };
    try std.testing.expect(isVisible(.save_host, temporary));
    try std.testing.expect(isEnabled(.save_host, temporary));
    try std.testing.expect(!isVisible(.edit_host, temporary));
    const saved: Context = .{ .has_saved_connection = true };
    try std.testing.expect(isVisible(.edit_host, saved));
    try std.testing.expect(!isVisible(.save_host, saved));
    try std.testing.expect(!isEnabled(.save_host, .{}));
    for (items(.terminal, temporary)) |item| try std.testing.expect(item.action != .save_host);
}

test "mixed session group menu does not require terminal services" {
    const owner: @import("../host/identity.zig").SessionHandle = .{ .session_id = @fromBackingInt(8) };
    const context: Context = .{ .capability_snapshot = .{ .owner = owner, .revision = 1, .services = &.{} } };
    try std.testing.expect(isEnabled(.join_session_group, context));
    try std.testing.expect(!isEnabled(.join_session_group, .{ .read_only = true }));
    try std.testing.expect(!isEnabled(.join_session_group, .{ .session_ended = true }));
    try std.testing.expectEqual(@as(usize, 0), actions.requirements(.join_group).len);
}

test "ended terminal middle-click menus expose reconnect, close, and retained read-only actions" {
    const owner: @import("../host/identity.zig").SessionHandle = .{ .session_id = @fromBackingInt(12) };
    const offline_services = [_]capabilities.ServiceState{
        .{ .key = .{ .name = "terminal" }, .declared = true, .available = false, .authorized = false, .revision = 3 },
        .{ .key = .{ .name = "transfer" }, .declared = true, .available = false, .authorized = false, .revision = 3 },
        .{ .key = .{ .name = "recording" }, .declared = true, .available = false, .authorized = false, .revision = 3 },
        .{ .key = .{ .name = "lifecycle" }, .declared = true, .available = false, .authorized = false, .revision = 3 },
    };
    const ended_ssh: Context = .{
        .capability_snapshot = .{ .owner = owner, .revision = 3, .services = &offline_services, .closed = false },
        .read_only = true,
        .has_selection = true,
        .ai_selection_available = false,
        .retained_terminal_available = true,
        .session_ended = true,
        .single_session = true,
        .transfer_available = true,
    };
    const ssh_items = items(.terminal, ended_ssh);
    try std.testing.expectEqual(Action.reconnect, ssh_items[0].action);
    try std.testing.expectEqual(Action.close_session, ssh_items[ssh_items.len - 1].action);
    try std.testing.expect(ssh_items[1].separator_before);
    try std.testing.expectEqual(Action.open_theme, ssh_items[ssh_items.len - 2].action);
    for (ssh_items) |item| switch (item.action) {
        .paste, .upload_file, .download_file, .duplicate_into_group => return error.UnexpectedOfflineMenuAction,
        else => {},
    };
    try std.testing.expect(isEnabled(.open_theme, ended_ssh));
    try std.testing.expect(isEnabled(.reconnect, ended_ssh));
    try std.testing.expect(isEnabled(.close_session, ended_ssh));
    try std.testing.expect(isEnabled(.copy, ended_ssh));
    try std.testing.expect(isEnabled(.search, ended_ssh));
    try std.testing.expect(isEnabled(.history, ended_ssh));
    try std.testing.expect(isEnabled(.command_history, ended_ssh));
    try std.testing.expect(isEnabled(.toggle_timestamp, ended_ssh));
    try std.testing.expect(isEnabled(.export_selection, ended_ssh));
    try std.testing.expect(!isEnabled(.paste, ended_ssh));
    try std.testing.expect(!isEnabled(.upload_file, ended_ssh));
    try std.testing.expect(!isEnabled(.download_file, ended_ssh));
    try std.testing.expect(!isEnabled(.duplicate_into_group, ended_ssh));
    try std.testing.expect(!isEnabled(.ask_ai, ended_ssh));

    var group_ssh = ended_ssh;
    group_ssh.single_session = false;
    try std.testing.expectEqualDeep(ssh_items, items(.terminal, group_ssh));

    var closing_ssh = ended_ssh;
    closing_ssh.capability_snapshot.?.closed = true;
    try std.testing.expect(!isEnabled(.search, closing_ssh));
    try std.testing.expect(!isEnabled(.export_selection, closing_ssh));

    var ended_local = ended_ssh;
    ended_local.local_session = true;
    const local_items = items(.terminal, ended_local);
    try std.testing.expectEqual(Action.close_session, local_items[local_items.len - 1].action);
    try std.testing.expect(local_items[local_items.len - 1].separator_before);
    try std.testing.expect(isEnabled(.close_session, ended_local));
    try std.testing.expect(isEnabled(.copy, ended_local));
    try std.testing.expect(isEnabled(.search, ended_local));
    try std.testing.expect(!isEnabled(.paste, ended_local));
    try std.testing.expect(!isEnabled(.duplicate_into_group, ended_local));
}

test "tab move-to-window actions enforce multi-tab, transferability, and other-window state" {
    try std.testing.expect(!isEnabled(.move_to_new_window, .{}));
    try std.testing.expect(isEnabled(.move_to_new_window, .{ .can_move_to_new_window = true }));
    try std.testing.expect(!isVisible(.move_to_other_window, .{}));
    try std.testing.expect(isVisible(.move_to_other_window, .{ .has_other_window = true }));
    try std.testing.expect(!isEnabled(.move_to_other_window, .{ .has_other_window = true, .can_transfer_tab = false }));
    try std.testing.expect(isEnabled(.move_to_other_window, .{ .has_other_window = true, .can_transfer_tab = true }));
}
