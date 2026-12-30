const std = @import("std");
const command_catalog = @import("command_catalog.zig");

pub const Entry = command_catalog.Entry;
pub const Category = command_catalog.Category;
pub const catalog = command_catalog.entries;
pub const find = command_catalog.find;
pub const findFlexible = command_catalog.findFlexible;

/// Explicit client-local entry point when a nested Shell has no prompt hooks.
/// Unlike typing @, this chord does not infer a remote input position.
pub fn isPaletteShortcut(key: anytype, modifiers: anytype) bool {
    return key == .p and modifiers.super and modifiers.shift and !modifiers.ctrl and !modifiers.alt;
}

pub fn transferFailure(err: anyerror) []const u8 {
    return switch (err) {
        error.NestedShellFileTransferUnsupported => "当前处于嵌套 Shell，传输仍绑定原 SSH 主机。请在目标主机的“连接路径”中加入跳板，再用 @new \"目标主机名\" 打开目标会话后传输。@shell attach 仅接入 Shell，不切换文件传输目标。",
        error.TransferTargetChanged => "传输目标已变化，未创建任务。请在目标 SSH 会话中重新执行指令。",
        error.TerminalControlled, error.TerminalBusy, error.InputConflict, error.TrustedEditPending => "终端正在使用中，请等待操作结束后重试。",
        error.UnsupportedInteraction, error.UnsupportedShell => "请在已登录的 Bash 或 Zsh 空提示符下传输，目标需支持 Python 3。",
        error.SessionNotWritable, error.TransferSessionNotAttached => "会话当前不可写，未启动文件传输。",
        error.WorkerBusy => "SSH 状态正在更新，未创建传输任务，请稍后重试。",
        else => @errorName(err),
    };
}

test "nested shell palette shortcut is explicit and transfer guidance names the supported route" {
    const Key = enum { p, u };
    const Modifiers = struct { super: bool = false, shift: bool = false, ctrl: bool = false, alt: bool = false };
    try std.testing.expect(isPaletteShortcut(Key.p, Modifiers{ .super = true, .shift = true }));
    try std.testing.expect(!isPaletteShortcut(Key.p, Modifiers{ .super = true }));
    try std.testing.expect(!isPaletteShortcut(Key.p, Modifiers{ .super = true, .shift = true, .ctrl = true }));
    try std.testing.expect(!isPaletteShortcut(Key.u, Modifiers{ .super = true, .shift = true }));
    const message = transferFailure(error.NestedShellFileTransferUnsupported);
    try std.testing.expect(std.mem.indexOf(u8, message, "@new") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "连接路径") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "@shell attach") != null);
}

/// Display-only summary of the files actually selected by the native chooser.
pub fn uploadDisplayCommand(allocator: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var command: std.ArrayList(u8) = .empty;
    errdefer command.deinit(allocator);
    try command.appendSlice(allocator, "@up");
    for (paths) |path| {
        const name = std.fs.path.basename(path);
        try command.append(allocator, ' ');
        if (std.mem.indexOfAny(u8, name, " \t\r\n\"\\") != null) {
            const quoted = try std.json.Stringify.valueAlloc(allocator, name, .{});
            defer allocator.free(quoted);
            try command.appendSlice(allocator, quoted);
        } else try command.appendSlice(allocator, name);
    }
    return command.toOwnedSlice(allocator);
}

test "builtin_records upload display names reflect selected files including spaces and unicode" {
    const a = std.testing.allocator;
    const command = try uploadDisplayCommand(a, &.{ "/tmp/release.tar.gz", "/tmp/配置 文件.json", "/tmp/a\"b.txt" });
    defer a.free(command);
    try std.testing.expectEqualStrings("@up release.tar.gz \"配置 文件.json\" \"a\\\"b.txt\"", command);
}

pub const Download = struct {
    remote_path: []const u8,
    local_directory: ?[]const u8 = null,
};

pub const Socks = struct {
    enabled: bool,
    port: ?u16 = null,
};

pub const NoteAction = union(enum) {
    toggle,
    search: []const u8,
    save: []const u8,
};

pub const CopyMode = enum { out, cmd, all };

pub const SplitAction = struct {
    stacked: bool = false,
    target: []const u8 = "",
};

pub const NotifyAction = union(enum) {
    enable: ?u32,
    disable,
};

pub const ExportFormat = enum { md, txt, cast };

pub const ForwardAction = union(enum) {
    info,
    stop,
    socks_port: ?u16,
    tunnel: []const u8,
};

pub const Invalid = struct {
    name: []const u8,
    reason: Reason,
    pub const Reason = enum { missing_parameter, unexpected_parameter, invalid_switch, invalid_port, invalid_path, invalid_duration, invalid_format };
};

pub const Command = union(enum) {
    help: ?[]const u8,
    dots: void,
    shell: enum { status, attach },
    upload: ?[]const u8,
    download: Download,
    sftp: ?[]const u8,
    note: NoteAction,
    ai: []const u8,
    fix: void,
    copy: CopyMode,
    group: []const u8,
    /// Empty uses the active host; --pick opens saved hosts, otherwise an exact host name.
    new_session: []const u8,
    split: SplitAction,
    duplicate: void,
    reconnect: void,
    pin: void,
    color: ?[]const u8,
    sync: bool,
    timestamp: ?bool,
    command_history: ?bool,
    /// @log always enters read-only replay; no export path is accepted.
    log: ?[]const u8,
    mark: []const u8,
    notify: NotifyAction,
    export_log: ExportFormat,
    socks: Socks,
    forward: ForwardAction,
    web: []const u8,
    route: void,
    theme: ?[]const u8,
    literal: []const u8,
    invalid: Invalid,
    not_command: []const u8,
};

pub const InlineKind = enum { command, keyword, argument, invalid };
pub const InlineToken = struct { start: usize, end: usize, kind: InlineKind };
pub const InlineAnalysis = struct {
    tokens: [4]InlineToken = undefined,
    token_count: usize = 0,
    ghost: []const u8 = "",
    error_reason: ?Invalid.Reason = null,
    entry: ?Entry = null,

    pub fn slice(self: *const InlineAnalysis) []const InlineToken {
        return self.tokens[0..self.token_count];
    }
};

/// Real-time syntax analysis for inline local_input_node coloring & ghost hints.
pub fn analyzeInline(line: []const u8) InlineAnalysis {
    var result: InlineAnalysis = .{};
    if (line.len == 0 or line[0] != '@') return result;
    const end = std.mem.indexOfAny(u8, line, " \t\r\n") orelse line.len;
    const name = line[0..end];
    const entry = find(name);
    result.entry = entry;
    result.tokens[0] = .{ .start = 0, .end = end, .kind = .command };
    result.token_count = 1;
    if (entry == null) return result;
    const trimmed_rest = std.mem.trim(u8, line[end..], " \t\r\n");
    if (trimmed_rest.len == 0) {
        if (end < line.len and entry.?.signature.len > 0) result.ghost = entry.?.signature;
        return result;
    }
    const parsed = parse(line);
    const is_invalid = parsed == .invalid;
    if (is_invalid) result.error_reason = parsed.invalid.reason;

    // Locate first argument word and optional remainder
    var pos = end;
    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
    if (pos >= line.len) return result;
    const first_end = std.mem.indexOfAnyPos(u8, line, pos, " \t") orelse line.len;
    const first_word = line[pos..first_end];
    const first_is_kw = isKeywordFor(name, first_word);
    const first_bad = is_invalid and (parsed.invalid.reason == .invalid_switch or parsed.invalid.reason == .invalid_format or
        (parsed.invalid.reason == .invalid_duration and first_end == line.len) or
        (parsed.invalid.reason == .unexpected_parameter and first_end == line.len) or
        (parsed.invalid.reason == .invalid_path and first_end == line.len));
    result.tokens[result.token_count] = .{
        .start = pos,
        .end = first_end,
        .kind = if (first_bad) .invalid else if (first_is_kw) .keyword else .argument,
    };
    result.token_count += 1;

    var rest_start = first_end;
    while (rest_start < line.len and (line[rest_start] == ' ' or line[rest_start] == '\t')) : (rest_start += 1) {}
    if (rest_start < line.len) {
        result.tokens[result.token_count] = .{
            .start = rest_start,
            .end = line.len,
            .kind = if (is_invalid) .invalid else .argument,
        };
        result.token_count += 1;
    } else if (eq(name, "@socks") and eq(first_word, "on") and first_end < line.len) {
        result.ghost = "[端口]";
    } else if (eq(name, "@note") and eq(first_word, "save") and first_end < line.len) {
        result.ghost = "[标题]";
    } else if (eq(name, "@split") and (eq(first_word, "v") or eq(first_word, "h")) and first_end < line.len) {
        result.ghost = "[主机名|local]";
    }
    return result;
}

fn isKeywordFor(name: []const u8, word: []const u8) bool {
    if (eq(name, "@sync") or eq(name, "@ts") or eq(name, "@history") or eq(name, "@socks")) {
        return eq(word, "on") or eq(word, "off");
    }
    if (eq(name, "@shell")) return eq(word, "status") or eq(word, "attach");
    if (eq(name, "@note")) return eq(word, "save");
    if (eq(name, "@copy")) return eq(word, "out") or eq(word, "cmd") or eq(word, "all");
    if (eq(name, "@split")) return eq(word, "v") or eq(word, "h") or eq(word, "vertical") or eq(word, "horizontal");
    if (eq(name, "@grp")) return eq(word, "off") or eq(word, "leave");
    if (eq(name, "@new")) return eq(word, "--pick") or eq(word, "local");
    if (eq(name, "@notify")) return eq(word, "off");
    if (eq(name, "@export")) return eq(word, "md") or eq(word, "txt") or eq(word, "cast");
    if (eq(name, "@fwd")) return eq(word, "ls") or eq(word, "stop") or eq(word, "-D") or eq(word, "-L") or eq(word, "-R");
    if (eq(name, "@color")) return eq(word, "clear") or eq(word, "off");
    return false;
}

pub fn invalidMessage(name: []const u8, reason: Invalid.Reason, buffer: []u8) []const u8 {
    const entry = find(name);
    const detail = switch (reason) {
        .missing_parameter => "缺少必要参数",
        .unexpected_parameter => "参数数量不正确",
        .invalid_switch => "开关只接受 on/off",
        .invalid_port => "端口须为 1–65535，off 不接受端口",
        .invalid_path => "路径或引号不完整",
        .invalid_duration => "耗时阈值须为 1–86400 秒或 off",
        .invalid_format => "格式仅支持 md、txt 或 cast",
    };
    return std.fmt.bufPrint(buffer, "{s}：{s}。用法：{s}；示例：{s}", .{
        name,
        detail,
        if (entry) |e| e.usage else name,
        if (entry) |e| e.example else name,
    }) catch detail;
}

/// Parsing is client-local. Argument slices borrow the input for the callback.
pub fn parse(line: []const u8) Command {
    if (line.len == 0 or line[0] != '@') return .{ .not_command = line };
    if (std.mem.startsWith(u8, line, "@@")) return .{ .literal = line[1..] };
    const end = std.mem.indexOfAny(u8, line, " \t\r\n") orelse line.len;
    const name = line[0..end];
    const entry = find(name) orelse return .{ .not_command = line };
    const args = std.mem.trim(u8, line[end..], " \t\r\n");
    if (std.mem.indexOfAny(u8, args, "\r\n") != null) return invalid(name, .invalid_path);
    if (entry.requires_arguments and args.len == 0) return invalid(name, .missing_parameter);
    if (eq(name, "@up")) return .{ .upload = if (args.len == 0) null else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@dl")) {
        const remote = takePath(args) orelse return invalid(name, .invalid_path);
        const rest = std.mem.trim(u8, args[remote.consumed..], " \t");
        if (rest.len != 0) return invalid(name, .unexpected_parameter);
        return .{ .download = .{ .remote_path = remote.value } };
    }
    if (eq(name, "@sftp")) return .{ .sftp = if (args.len == 0) null else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@note")) {
        if (args.len == 0) return .{ .note = .toggle };
        const split = std.mem.indexOfAny(u8, args, " \t") orelse args.len;
        if (eq(args[0..split], "save")) {
            const title = std.mem.trim(u8, args[split..], " \t");
            return .{ .note = .{ .save = if (title.len == 0) "" else unquote(title) orelse return invalid(name, .invalid_path) } };
        }
        return .{ .note = .{ .search = unquote(args) orelse return invalid(name, .invalid_path) } };
    }
    if (eq(name, "@shell")) {
        if (args.len == 0 or eq(args, "status")) return .{ .shell = .status };
        if (eq(args, "attach")) return .{ .shell = .attach };
        return invalid(name, .unexpected_parameter);
    }
    if (eq(name, "@ai")) return .{ .ai = args };
    if (eq(name, "@copy")) {
        if (args.len == 0 or eq(args, "out") or eq(args, "output")) return .{ .copy = .out };
        if (eq(args, "cmd") or eq(args, "command")) return .{ .copy = .cmd };
        if (eq(args, "all")) return .{ .copy = .all };
        return invalid(name, .unexpected_parameter);
    }
    if (eq(name, "@split")) {
        if (args.len == 0) return .{ .split = .{} };
        const split = std.mem.indexOfAny(u8, args, " \t") orelse args.len;
        const first = args[0..split];
        const rest = std.mem.trim(u8, args[split..], " \t");
        if (eq(first, "v") or eq(first, "vertical")) {
            return .{ .split = .{ .stacked = false, .target = if (rest.len == 0) "" else unquote(rest) orelse return invalid(name, .invalid_path) } };
        }
        if (eq(first, "h") or eq(first, "horizontal")) {
            return .{ .split = .{ .stacked = true, .target = if (rest.len == 0) "" else unquote(rest) orelse return invalid(name, .invalid_path) } };
        }
        return .{ .split = .{ .stacked = false, .target = unquote(args) orelse return invalid(name, .invalid_path) } };
    }
    if (eq(name, "@color")) return .{ .color = if (args.len == 0) null else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@mark")) return .{ .mark = if (args.len == 0) "" else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@notify")) {
        if (args.len == 0) return .{ .notify = .{ .enable = null } };
        if (eq(args, "off")) return .{ .notify = .disable };
        const seconds = std.fmt.parseInt(u32, args, 10) catch return invalid(name, .invalid_duration);
        if (seconds == 0 or seconds > 86400) return invalid(name, .invalid_duration);
        return .{ .notify = .{ .enable = seconds } };
    }
    if (eq(name, "@export")) {
        if (args.len == 0 or eq(args, "md") or eq(args, "markdown")) return .{ .export_log = .md };
        if (eq(args, "txt") or eq(args, "text")) return .{ .export_log = .txt };
        if (eq(args, "cast")) return .{ .export_log = .cast };
        return invalid(name, .invalid_format);
    }
    if (eq(name, "@fwd")) {
        if (args.len == 0 or eq(args, "ls") or eq(args, "list")) return .{ .forward = .info };
        if (eq(args, "stop") or eq(args, "off")) return .{ .forward = .stop };
        const split = std.mem.indexOfAny(u8, args, " \t") orelse args.len;
        const first = args[0..split];
        const rest = std.mem.trim(u8, args[split..], " \t");
        if (eq(first, "-D") or eq(first, "on")) {
            const port: ?u16 = if (rest.len == 0) null else std.fmt.parseInt(u16, rest, 10) catch return invalid(name, .invalid_port);
            if (port != null and port.? == 0) return invalid(name, .invalid_port);
            return .{ .forward = .{ .socks_port = port } };
        }
        if (eq(first, "-L") or eq(first, "-R")) {
            if (rest.len == 0) return invalid(name, .missing_parameter);
            return .{ .forward = .{ .tunnel = args } };
        }
        return invalid(name, .unexpected_parameter);
    }
    if (eq(name, "@web")) return .{ .web = if (args.len == 0) "" else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@grp")) return .{ .group = if (args.len == 0) "" else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@theme")) return .{ .theme = if (args.len == 0) null else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@ts") and args.len == 0) return .{ .timestamp = null };
    if (eq(name, "@history")) return .{ .command_history = if (args.len == 0) null else parseSwitch(args) orelse return invalid(name, .invalid_switch) };
    if (eq(name, "@sync") or eq(name, "@ts")) {
        const enabled = parseSwitch(args) orelse return invalid(name, .invalid_switch);
        return if (eq(name, "@sync")) .{ .sync = enabled } else .{ .timestamp = enabled };
    }
    if (eq(name, "@socks")) {
        const split = std.mem.indexOfAny(u8, args, " \t") orelse args.len;
        const enabled = parseSwitch(args[0..split]) orelse return invalid(name, .invalid_switch);
        const port_text = std.mem.trim(u8, args[split..], " \t");
        const port: ?u16 = if (port_text.len == 0) null else std.fmt.parseInt(u16, port_text, 10) catch return invalid(name, .invalid_port);
        if (port != null and (port.? == 0 or !enabled)) return invalid(name, .invalid_port);
        return .{ .socks = .{ .enabled = enabled, .port = port } };
    }
    if (eq(name, "@new")) return .{ .new_session = if (args.len == 0) "" else unquote(args) orelse return invalid(name, .invalid_path) };
    if (eq(name, "@help")) {
        if (args.len == 0) return .{ .help = null };
        if (std.mem.indexOfAny(u8, args, " \t") != null) return invalid(name, .unexpected_parameter);
        return .{ .help = args };
    }
    if (args.len != 0) return invalid(name, .unexpected_parameter);
    if (eq(name, "@dots")) return .dots;
    if (eq(name, "@fix")) return .fix;
    if (eq(name, "@dup")) return .duplicate;
    if (eq(name, "@reconn")) return .reconnect;
    if (eq(name, "@pin")) return .pin;
    if (eq(name, "@log")) return .{ .log = null };
    if (eq(name, "@route")) return .route;
    return .{ .not_command = line };
}

test "command history builtins stay client local and validate switches" {
    try std.testing.expect(parse("@history") == .command_history);
    try std.testing.expect(parse("@history").command_history == null);
    try std.testing.expectEqual(@as(?bool, true), parse("@history on").command_history);
    try std.testing.expectEqual(@as(?bool, false), parse("@history off").command_history);
    try std.testing.expect(parse("@history invalid") == .invalid);
    try std.testing.expectEqualStrings("@history on", parse("@@history on").literal);
}

test "dots donation command stays local and rejects parameters" {
    try std.testing.expect(parse("@dots") == .dots);
    try std.testing.expect(parse("@DOTS  ") == .dots);
    try std.testing.expect(parse("@dots extra") == .invalid);
    try std.testing.expectEqualStrings("@dots", parse("@@dots").literal);
}

test "new built-in commands parse arguments and validate edge cases" {
    try std.testing.expect(parse("@note").note == .toggle);
    try std.testing.expectEqualStrings("网关 502", parse("@note save 网关 502").note.save);
    try std.testing.expectEqualStrings("部署", parse("@note 部署").note.search);
    try std.testing.expectEqual(CopyMode.out, parse("@copy").copy);
    try std.testing.expectEqual(CopyMode.cmd, parse("@copy cmd").copy);
    try std.testing.expectEqual(CopyMode.all, parse("@copy all").copy);
    try std.testing.expect(parse("@copy extra") == .invalid);
    try std.testing.expectEqual(Command.fix, parse("@fix"));
    try std.testing.expectEqual(Command.reconnect, parse("@reconn"));
    try std.testing.expectEqual(Command.route, parse("@route"));
    try std.testing.expect(!parse("@split").split.stacked);
    try std.testing.expect(parse("@split h prod-db").split.stacked);
    try std.testing.expectEqualStrings("prod-db", parse("@split h prod-db").split.target);
    try std.testing.expectEqualStrings("升级前基线", parse("@mark 升级前基线").mark);
    try std.testing.expectEqual(@as(?u32, 15), parse("@notify 15").notify.enable);
    try std.testing.expect(parse("@notify off").notify == .disable);
    try std.testing.expectEqual(Invalid.Reason.invalid_duration, parse("@notify 0").invalid.reason);
    try std.testing.expectEqual(ExportFormat.md, parse("@export").export_log);
    try std.testing.expectEqual(ExportFormat.cast, parse("@export cast").export_log);
    try std.testing.expectEqual(Invalid.Reason.invalid_format, parse("@export pdf").invalid.reason);
    try std.testing.expect(parse("@fwd ls").forward == .info);
    try std.testing.expect(parse("@fwd stop").forward == .stop);
    try std.testing.expectEqual(@as(?u16, 1080), parse("@fwd -D 1080").forward.socks_port);
    try std.testing.expectEqualStrings("https://127.0.0.1:3000", parse("@web https://127.0.0.1:3000").web);
    try std.testing.expectEqualStrings("socks", parse("@help socks").help.?);
    try std.testing.expect(parse("@help").help == null);

    // Inline syntax analysis catches invalid port while keeping ghost hints for empty args.
    const bad = analyzeInline("@socks on 99999");
    try std.testing.expectEqual(Invalid.Reason.invalid_port, bad.error_reason.?);
    try std.testing.expectEqual(@as(usize, 3), bad.token_count);
    try std.testing.expectEqual(InlineKind.command, bad.tokens[0].kind);
    try std.testing.expectEqual(InlineKind.keyword, bad.tokens[1].kind);
    try std.testing.expectEqual(InlineKind.invalid, bad.tokens[2].kind);
    const ghost = analyzeInline("@dl ");
    try std.testing.expectEqualStrings("<远程路径>", ghost.ghost);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn invalid(name: []const u8, reason: Invalid.Reason) Command {
    return .{ .invalid = .{ .name = name, .reason = reason } };
}

fn parseSwitch(text: []const u8) ?bool {
    if (eq(text, "on")) return true;
    if (eq(text, "off")) return false;
    return null;
}

fn unquote(text: []const u8) ?[]const u8 {
    if (text.len == 0) return null;
    if (text[0] != '"' and text[0] != '\'') return text;
    if (text.len < 2 or text[text.len - 1] != text[0]) return null;
    const result = text[1 .. text.len - 1];
    return if (result.len == 0) null else result;
}

fn takePath(text: []const u8) ?struct { value: []const u8, consumed: usize } {
    if (text.len == 0) return null;
    if (text[0] == '"' or text[0] == '\'') {
        const end = std.mem.indexOfScalarPos(u8, text, 1, text[0]) orelse return null;
        if (end == 1 or (end + 1 < text.len and text[end + 1] != ' ' and text[end + 1] != '\t')) return null;
        return .{ .value = text[1..end], .consumed = end + 1 };
    }
    const end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
    return .{ .value = text[0..end], .consumed = end };
}

test "parser exposes all local operations and literal escape" {
    try std.testing.expect(parse("@help") == .help);
    try std.testing.expect(parse("@help").help == null);
    try std.testing.expectEqualStrings("prod", parse("@grp prod").group);
    try std.testing.expectEqualStrings("", parse("@new").new_session);
    try std.testing.expectEqual(Command.duplicate, parse("@dup"));
    try std.testing.expectEqual(Command.pin, parse("@pin"));
    try std.testing.expect(parse("@sync on").sync);
    try std.testing.expect(!parse("@ts off").timestamp.?);
    try std.testing.expectEqualStrings("why did this fail", parse("@ai why did this fail").ai);
    try std.testing.expect(parse("@up").upload == null);
    try std.testing.expectEqualStrings("/tmp/My File.txt", parse("@up \"/tmp/My File.txt\"").upload.?);
    try std.testing.expectEqualStrings("dark-pro", parse("@theme dark-pro").theme.?);
    try std.testing.expect(parse("@theme").theme == null);
    try std.testing.expect(parse("@log").log == null);
    try std.testing.expectEqualStrings("@up", parse("@@up").literal);
}

test "download paths and socks port preserve the intended target" {
    const download = parse("@dl \"/var/log/my app.log\"").download;
    try std.testing.expectEqualStrings("/var/log/my app.log", download.remote_path);
    try std.testing.expect(download.local_directory == null);
    try std.testing.expectEqual(Invalid.Reason.unexpected_parameter, parse("@dl /var/log/app.log /tmp").invalid.reason);
    try std.testing.expectEqual(Invalid.Reason.unexpected_parameter, parse("@dl \"/var/log/my app.log\" \"/tmp/Saved Files\"").invalid.reason);
    try std.testing.expectEqualStrings("/var/log/app.log", parse("@dl /var/log/app.log").download.remote_path);
    try std.testing.expectEqual(Socks{ .enabled = true, .port = 1080 }, parse("@socks on 1080").socks);
    try std.testing.expectEqual(Socks{ .enabled = false }, parse("@socks off").socks);
}

test "old invented aliases and invalid parameters do not become actions" {
    try std.testing.expectEqualStrings("@histories", parse("@histories").not_command);
    try std.testing.expectEqualStrings(" @up", parse(" @up").not_command);
    try std.testing.expectEqualStrings("echo @up", parse("echo @up").not_command);
    try std.testing.expectEqual(Invalid.Reason.unexpected_parameter, parse("@log export.cast").invalid.reason);
    try std.testing.expectEqualStrings("db", parse("@new db").new_session);
    try std.testing.expectEqualStrings("", parse("@grp").group);
    try std.testing.expectEqual(Invalid.Reason.missing_parameter, parse("@dl").invalid.reason);
    try std.testing.expectEqual(Invalid.Reason.invalid_switch, parse("@sync yes").invalid.reason);
    try std.testing.expectEqual(Invalid.Reason.invalid_port, parse("@socks on 0").invalid.reason);
    try std.testing.expectEqual(Invalid.Reason.invalid_port, parse("@socks off 1080").invalid.reason);
}

test {
    _ = @import("command_palette.zig");
}

test "timestamp toggles without parameters and quoted group names are unwrapped" {
    try std.testing.expect(parse("@ts").timestamp == null);
    try std.testing.expect(parse("@ts on").timestamp.?);
    try std.testing.expect(!parse("@ts off").timestamp.?);
    try std.testing.expectEqualStrings("生产组 A", parse("@grp \"生产组 A\"").group);
}

test "nested shell builtin requires an explicit attach action" {
    try std.testing.expectEqual(Command{ .shell = .status }, parse("@shell"));
    try std.testing.expectEqual(Command{ .shell = .attach }, parse("@shell attach"));
    try std.testing.expect(parse("@shell force") == .invalid);
    try std.testing.expect(parse("@@shell attach") == .literal);
}

test "new session accepts exact saved host or picker without forwarding to shell" {
    try std.testing.expectEqualStrings("--pick", parse("@new --pick").new_session);
    try std.testing.expectEqualStrings("生产主机 A", parse("@new \"生产主机 A\"").new_session);
}
