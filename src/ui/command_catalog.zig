const std = @import("std");

pub const Category = enum {
    transfer_collab,
    session_split,
    view_record,
    network_system,

    pub fn label(self: Category) []const u8 {
        return switch (self) {
            .transfer_collab => "传输与协作",
            .session_split => "会话与分栏",
            .view_record => "视图与记录",
            .network_system => "网络、外观与系统",
        };
    }

    pub fn shortLabel(self: Category) []const u8 {
        return switch (self) {
            .transfer_collab => "传输与 AI",
            .session_split => "会话与分栏",
            .view_record => "视图与记录",
            .network_system => "网络与外观",
        };
    }
};

/// Shared by the local parser, command palette, Cmd+K palette and @help card.
pub const Entry = struct {
    name: []const u8,
    usage: []const u8,
    signature: []const u8 = "",
    description: []const u8,
    example: []const u8,
    icon: []const u8,
    category: Category = .network_system,
    aliases: []const u8 = "",
    palette_description: ?[]const u8 = null,
    requires_arguments: bool = false,
    ssh_only: bool = false,

    pub fn paletteDescription(self: Entry) []const u8 {
        return self.palette_description orelse self.description;
    }
};

pub const operation_count = 28;

/// Order aligns with docs/UI_V4/builtin-commands.svg. @@ is an escape, not an action.
pub const entries = [_]Entry{
    // ── 传输与协作 ──
    .{
        .name = "@up",
        .usage = "@up [文件]",
        .signature = "[文件]",
        .description = "选择本地文件并上传",
        .example = "@up",
        .icon = "upload",
        .category = .transfer_collab,
        .aliases = "upload send push 上传 发送 文件 传输",
        .ssh_only = true,
    },
    .{
        .name = "@dl",
        .usage = "@dl <远程路径>",
        .signature = "<远程路径>",
        .description = "选择保存位置并下载",
        .example = "@dl /var/log/app.log",
        .icon = "download",
        .category = .transfer_collab,
        .aliases = "download pull fetch get 下载 拉取 文件 传输",
        .requires_arguments = true,
        .ssh_only = true,
    },
    .{
        .name = "@sftp",
        .usage = "@sftp [路径]",
        .signature = "[路径]",
        .description = "打开同主机 SFTP 文件管理",
        .palette_description = "打开同主机文件管理",
        .example = "@sftp /etc/nginx",
        .icon = "folder",
        .category = .transfer_collab,
        .aliases = "files file ftp browser 文件 管理 浏览 目录",
        .ssh_only = true,
    },
    .{
        .name = "@note",
        .usage = "@note [关键词|save]",
        .signature = "[词|save]",
        .description = "打开笔记浮窗或摘录最近命令输出",
        .palette_description = "打开笔记浮窗或摘录输出",
        .example = "@note save 排障记录",
        .icon = "book",
        .category = .transfer_collab,
        .aliases = "notes memo doc 笔记 摘录 知识库 记录",
    },
    .{
        .name = "@ai",
        .usage = "@ai [问题]",
        .signature = "[问题]",
        .description = "打开 AI 助手，问题保留为草稿",
        .palette_description = "打开 AI 助手并带入草稿",
        .example = "@ai 连接为何失败",
        .icon = "sparkles",
        .category = .transfer_collab,
        .aliases = "ask assistant agent 助手 提问 智能",
    },
    .{
        .name = "@fix",
        .usage = "@fix",
        .signature = "",
        .description = "捕获最近失败命令交给 AI 诊断",
        .example = "@fix",
        .icon = "wrench",
        .category = .transfer_collab,
        .aliases = "debug error diagnose repair 诊断 修复 报错 排障",
    },
    .{
        .name = "@copy",
        .usage = "@copy [out|cmd|all]",
        .signature = "[out|cmd]",
        .description = "复制上一条命令或输出到剪贴板",
        .palette_description = "复制最近命令或输出",
        .example = "@copy out",
        .icon = "copy",
        .category = .transfer_collab,
        .aliases = "clip clipboard yank 复制 剪贴板 输出",
    },
    // ── 会话与分栏 ──
    .{
        .name = "@new",
        .usage = "@new [主机名|--pick]",
        .signature = "[主机|--pick]",
        .description = "新建会话·可选择主机·组内自动入组",
        .palette_description = "新建会话并自动入组",
        .example = "@new",
        .icon = "plus",
        .category = .session_split,
        .aliases = "open connect session tab 新建 连接 主机 会话",
    },
    .{
        .name = "@split",
        .usage = "@split [v|h] [主机]",
        .signature = "[v|h] [主机]",
        .description = "按方向快速分栏并自动入组",
        .palette_description = "快速分栏并排对照终端",
        .example = "@split v",
        .icon = "columns_2",
        .category = .session_split,
        .aliases = "pane vsplit hsplit 分栏 分屏 纵向 横向",
    },
    .{
        .name = "@dup",
        .usage = "@dup",
        .signature = "",
        .description = "镜像复制会话（含当前目录）",
        .example = "@dup",
        .icon = "copy",
        .category = .session_split,
        .aliases = "duplicate clone 镜像 复制 会话",
    },
    .{
        .name = "@reconn",
        .usage = "@reconn",
        .signature = "",
        .description = "立即重连当前会话",
        .example = "@reconn",
        .icon = "refresh_cw",
        .category = .session_split,
        .aliases = "reconnect retry reload 重连 恢复 断线",
    },
    .{
        .name = "@grp",
        .usage = "@grp [组名|leave]",
        .signature = "[组名|leave]",
        .description = "加入/创建终端组（省略组名时使用当前会话名）",
        .palette_description = "加入、创建或退出终端组",
        .example = "@grp prod",
        .icon = "users",
        .category = .session_split,
        .aliases = "group join leave 终端组 分组 退出组",
    },
    .{
        .name = "@pin",
        .usage = "@pin",
        .signature = "",
        .description = "组内置顶会话（AI/斜杠锚点）",
        .example = "@pin",
        .icon = "pin",
        .category = .session_split,
        .aliases = "anchor top 置顶 锚点 固定",
    },
    .{
        .name = "@color",
        .usage = "@color [色名|#hex|clear]",
        .signature = "[色名]",
        .description = "设置当前页签或终端组色标",
        .example = "@color 绿色",
        .icon = "palette",
        .category = .session_split,
        .aliases = "colour badge tag 颜色 色标 页签 标记",
    },
    // ── 视图与记录 ──
    .{
        .name = "@sync",
        .usage = "@sync on|off",
        .signature = "on|off",
        .description = "本会话广播开关",
        .example = "@sync on",
        .icon = "radio",
        .category = .view_record,
        .aliases = "broadcast 广播 同步 输入",
        .requires_arguments = true,
    },
    .{
        .name = "@ts",
        .usage = "@ts [on|off]",
        .signature = "[on|off]",
        .description = "切换时间戳侧栏（无参数自动开关）",
        .palette_description = "切换时间戳侧栏",
        .example = "@ts",
        .icon = "clock_3",
        .category = .view_record,
        .aliases = "timestamp time 时间戳 时间 侧栏",
    },
    .{
        .name = "@history",
        .usage = "@history [on|off]",
        .signature = "[on|off]",
        .description = "显示或隐藏命令历史",
        .example = "@history on",
        .icon = "history",
        .category = .view_record,
        .aliases = "cmdlog 历史 命令 列表",
    },
    .{
        .name = "@log",
        .usage = "@log",
        .signature = "",
        .description = "历史回溯模式",
        .example = "@log",
        .icon = "rotate_ccw_clock",
        .category = .view_record,
        .aliases = "replay timeline 回放 回溯 时间线",
    },
    .{
        .name = "@mark",
        .usage = "@mark [标签]",
        .signature = "[标签]",
        .description = "在终端时间线插入本地书签",
        .example = "@mark 升级前基线",
        .icon = "bookmark",
        .category = .view_record,
        .aliases = "bookmark divider anchor 书签 标记 基线 分节",
    },
    .{
        .name = "@notify",
        .usage = "@notify [阈值秒|off]",
        .signature = "[秒|off]",
        .description = "下条长命令完成时发送系统提醒",
        .palette_description = "长命令完成系统提醒",
        .example = "@notify 15",
        .icon = "bell",
        .category = .view_record,
        .aliases = "alert bell watch 提醒 通知 耗时 监控",
    },
    .{
        .name = "@export",
        .usage = "@export [md|txt|cast]",
        .signature = "[格式]",
        .description = "导出当前会话记录为报告或录制",
        .palette_description = "导出会话记录与报告",
        .example = "@export md",
        .icon = "file_output",
        .category = .view_record,
        .aliases = "save dump archive 导出 报告 日志 录制",
    },
    // ── 网络、外观与系统 ──
    .{
        .name = "@socks",
        .usage = "@socks on|off [端口]",
        .signature = "on|off [端口]",
        .description = "SOCKS5 动态代理转发开关",
        .example = "@socks on 1080",
        .icon = "plug_zap",
        .category = .network_system,
        .aliases = "proxy socks5 代理 转发 动态转发",
        .requires_arguments = true,
        .ssh_only = true,
    },
    .{
        .name = "@fwd",
        .usage = "@fwd [ls|stop|-D 端口]",
        .signature = "[ls|stop|-D]",
        .description = "端口转发与代理隧道管理",
        .example = "@fwd ls",
        .icon = "arrow_left_right",
        .category = .network_system,
        .aliases = "forward port tunnel proxy 转发 端口 隧道 代理",
        .ssh_only = true,
    },
    .{
        .name = "@web",
        .usage = "@web [URL|书签]",
        .signature = "[URL|书签]",
        .description = "经当前链路代理打开内置 Web",
        .palette_description = "经当前链路打开 Web",
        .example = "@web https://127.0.0.1:3000",
        .icon = "globe",
        .category = .network_system,
        .aliases = "browser url bookmark proxy 网页 浏览器 内网 书签 代理",
    },
    .{
        .name = "@route",
        .usage = "@route",
        .signature = "",
        .description = "查看当前会话跳板与通信链路",
        .palette_description = "查看跳板与通信链路",
        .example = "@route",
        .icon = "route",
        .category = .network_system,
        .aliases = "chain info hop proxy 链路 跳板 路由 详情 代理",
    },
    .{
        .name = "@theme",
        .usage = "@theme [名称]",
        .signature = "[名称]",
        .description = "全局主题选择（应用与全部终端）",
        .palette_description = "全局主题选择",
        .example = "@theme orchard-breeze",
        .icon = "palette",
        .category = .network_system,
        .aliases = "skin appearance 主题 配色 外观 皮肤",
    },
    .{
        .name = "@shell",
        .usage = "@shell [status|attach]",
        .signature = "[status|attach]",
        .description = "查看 Shell 状态；attach 确认空提示符并接入当前层",
        .palette_description = "查看或接入嵌套 Shell 层级",
        .example = "@shell attach",
        .icon = "layers",
        .category = .network_system,
        .aliases = "nested attach layer 嵌套 层级 接入",
    },
    .{
        .name = "@help",
        .usage = "@help [指令]",
        .signature = "[指令]",
        .description = "打开内置指令速查或查看单条用法",
        .palette_description = "列出内置指令与用法",
        .example = "@help socks",
        .icon = "book_open",
        .category = .network_system,
        .aliases = "docs manual cheat 帮助 速查 说明 文档",
    },
    .{
        .name = "@dots",
        .usage = "@dots",
        .signature = "",
        .description = "支付宝扫码 · 捐献支持开发",
        .example = "@dots",
        .icon = "heart",
        .category = .network_system,
        .aliases = "donate sponsor support 捐献 赞助 支付宝 打赏",
    },
    .{
        .name = "@@",
        .usage = "@@",
        .signature = "",
        .description = "转义字面 @",
        .example = "@@",
        .icon = "at_sign",
        .category = .network_system,
        .aliases = "escape literal 转义 字面",
    },
};

pub fn find(name: []const u8) ?Entry {
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry;
    }
    return null;
}

/// Lookup supporting with or without leading '@' (used by `@help socks`).
pub fn findFlexible(name: []const u8) ?Entry {
    if (name.len == 0) return null;
    if (name[0] == '@') return find(name);
    for (entries) |entry| {
        if (entry.name.len > 1 and std.ascii.eqlIgnoreCase(entry.name[1..], name)) return entry;
    }
    return null;
}

test "catalog operations stay unique and include new builtins and literal escape" {
    try std.testing.expectEqual(@as(usize, operation_count + 2), entries.len);
    try std.testing.expectEqualStrings("@up", entries[0].name);
    try std.testing.expectEqualStrings("@@", entries[entries.len - 1].name);
    for ([_][]const u8{ "@history", "@note", "@sftp", "@fix", "@copy", "@split", "@reconn", "@color", "@mark", "@notify", "@export", "@fwd", "@web", "@route" }) |name| {
        try std.testing.expect(find(name) != null);
    }
    try std.testing.expectEqualStrings("@socks", findFlexible("socks").?.name);
    try std.testing.expectEqualStrings("@log", find("@log").?.usage);
    try std.testing.expectEqualStrings("历史回溯模式", find("@log").?.description);
    try std.testing.expectEqualStrings("@new [主机名|--pick]", find("@new").?.usage);
    for (entries, 0..) |entry, i| {
        for (entries[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, entry.name, other.name));
        }
    }
}
