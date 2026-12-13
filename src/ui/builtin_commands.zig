const std = @import("std");
const command_catalog = @import("command_catalog.zig");

pub const Entry = command_catalog.Entry;
pub const catalog = command_catalog.entries;
pub const find = command_catalog.find;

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

pub const Invalid = struct {
    name: []const u8,
    reason: Reason,
    pub const Reason = enum { missing_parameter, unexpected_parameter, invalid_switch, invalid_port, invalid_path };
};

pub const Command = union(enum) {
    help: void,
    dots: void,
    shell: enum { status, attach },
    upload: ?[]const u8,
    download: Download,
    ai: []const u8,
    group: []const u8,
    /// Empty uses the active host; --pick opens saved hosts, otherwise an exact host name.
    new_session: []const u8,
    duplicate: void,
    pin: void,
    sync: bool,
    timestamp: ?bool,
    command_history: ?bool,
    /// @log always enters read-only replay; no export path is accepted.
    log: ?[]const u8,
    socks: Socks,
    theme: ?[]const u8,
    literal: []const u8,
    invalid: Invalid,
    not_command: []const u8,
};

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
    if (eq(name, "@shell")) {
        if (args.len == 0 or eq(args, "status")) return .{ .shell = .status };
        if (eq(args, "attach")) return .{ .shell = .attach };
        return invalid(name, .unexpected_parameter);
    }
    if (eq(name, "@ai")) return .{ .ai = args };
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
    if (args.len != 0) return invalid(name, .unexpected_parameter);
    if (eq(name, "@help")) return .help;
    if (eq(name, "@dots")) return .dots;
    if (eq(name, "@dup")) return .duplicate;
    if (eq(name, "@pin")) return .pin;
    if (eq(name, "@log")) return .{ .log = null };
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
    try std.testing.expectEqual(Command.help, parse("@help"));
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
