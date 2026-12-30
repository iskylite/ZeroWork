//! App shortcut map; remote Control combinations and Tab stay reserved.
const std = @import("std");
pub const KeyCode = enum {
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    @"0",
    @"1",
    @"2",
    @"3",
    @"4",
    @"5",
    @"6",
    @"7",
    @"8",
    @"9",
    @"return",
    tab,
    space,
    delete,
    escape,
    forward_delete,
    left,
    right,
    down,
    up,
    slash,
    minus,
    equal,
    left_bracket,
    right_bracket,
    period,
    comma,
    semicolon,
    quote,
    backslash,
    grave,
    home,
    end,
    page_up,
    page_down,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    unknown,
};
pub fn fromKey(key: anytype) KeyCode {
    return std.meta.stringToEnum(KeyCode, @tagName(key)) orelse .unknown;
}

pub const Action = enum { new_tab, close_tab, tab_1, tab_2, tab_3, tab_4, tab_5, tab_6, tab_7, tab_8, tab_9, previous_tab, next_tab, recent_tab, split_vertical, split_horizontal, copy, paste, search, completion, accept_completion, quick_connect, reconnect, sidebar, ai, upload, broadcast, notes_float, notes_directory, previous_pane, next_pane };
const action_count = @typeInfo(Action).@"enum".field_names.len;
const notes_actions = [_]Action{ .notes_float, .notes_directory };
const pane_actions = [_]Action{ .previous_pane, .next_pane };
const unbound: Chord = .{ .key = .unknown, .command = false };
pub const Chord = struct {
    key: KeyCode,
    command: bool = true,
    shift: bool = false,
    control: bool = false,
    option: bool = false,
    pub fn eql(a: Chord, b: Chord) bool {
        return a.key == b.key and a.command == b.command and a.shift == b.shift and a.control == b.control and a.option == b.option;
    }
};

fn isNotesAction(action: Action) bool {
    return action == .notes_float or action == .notes_directory;
}

const layout_version = "4";
const previous_defaults = [_]struct { action: Action, chord: Chord }{
    .{ .action = .completion, .chord = .{ .key = .semicolon } },
    .{ .action = .broadcast, .chord = .{ .key = .i, .shift = true } },
};

fn canBeUnbound(action: Action) bool {
    return switch (action) {
        .new_tab, .notes_float, .notes_directory, .quick_connect, .completion, .broadcast, .previous_pane, .next_pane => true,
        else => false,
    };
}

fn builtInChord(chord: Chord) bool {
    // Match the AppKit menu and native event pump, plus the workspace's
    // fixed actions and the notes editor's own save, search and undo keys.
    if (chord.key == .q or chord.key == .grave or (chord.key == .w and chord.shift)) return true;
    if (chord.option) return chord.key == .h and !chord.shift;
    if (chord.shift) return switch (chord.key) {
        .n, .r, .s, .z => true,
        else => false,
    };
    return switch (chord.key) {
        .a, .c, .f, .h, .l, .m, .n, .o, .s, .v, .w, .x, .z, .comma => true,
        else => false,
    };
}
pub const Row = struct { label: []const u8, actions: []const Action };
pub const rows = [_]Row{
    .{ .label = "新建 / 关闭", .actions = &.{ .new_tab, .close_tab } },
    .{ .label = "按序号直达", .actions = &.{ .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8, .tab_9 } },
    .{ .label = "上一个 / 下一个", .actions = &.{ .previous_tab, .next_tab } },
    .{ .label = "最近使用的页签", .actions = &.{.recent_tab} },
    .{ .label = "分栏", .actions = &.{ .split_vertical, .split_horizontal } },
    .{ .label = "上一个 / 下一个分栏", .actions = &pane_actions },
    .{ .label = "复制 / 粘贴", .actions = &.{ .copy, .paste } },
    .{ .label = "搜索当前终端", .actions = &.{.search} },
    .{ .label = "补全菜单 / 采纳", .actions = &.{ .completion, .accept_completion } },
    .{ .label = "快速连接 / 立即重连", .actions = &.{ .quick_connect, .reconnect } },
    .{ .label = "侧栏 / AI 浮窗", .actions = &.{ .sidebar, .ai } },
    .{ .label = "上传面板 / 广播", .actions = &.{ .upload, .broadcast } },
    .{ .label = "笔记浮窗 / 笔记目录", .actions = &notes_actions },
};
pub const Map = struct {
    chords: [action_count]Chord = defaults(),
    pub fn reset(self: *Map) void {
        self.* = .{};
    }
    pub fn get(self: Map, action: Action) Chord {
        return self.chords[@backingInt(action)];
    }
    pub fn match(self: Map, key: anytype, mods: anytype) ?Action {
        const code = fromKey(key);
        if (mods.ctrl or code == .tab or code == .unknown) return null;
        const chord = Chord{ .key = code, .command = mods.super, .shift = mods.shift, .control = mods.ctrl, .option = mods.alt };
        for (self.chords, 0..) |candidate, i| if (candidate.eql(chord)) return @fromBackingInt(@intCast(i));
        return null;
    }
    pub fn conflict(self: Map, action: Action, chord: Chord) ?Action {
        for (self.chords, 0..) |candidate, i| if (i != @backingInt(action) and candidate.eql(chord)) return @fromBackingInt(@intCast(i));
        return null;
    }
    pub fn set(self: *Map, action: Action, chord: Chord) !void {
        if (chord.key == .unknown or chord.key == .escape) return error.ReservedKey;
        if (action == .recent_tab or action == .accept_completion) {
            if (!chord.eql(defaults()[@backingInt(action)])) return error.RemoteKeyReserved;
        } else if (!chord.command or chord.control or chord.key == .tab) return error.RemoteKeyReserved;
        if (self.conflict(action, chord) != null) return error.Conflict;
        if (isNotesAction(action) and builtInChord(chord)) return error.BuiltInKeyReserved;
        self.chords[@backingInt(action)] = chord;
    }
    pub fn cloneOwned(self: Map, allocator: std.mem.Allocator) !*Map {
        const copy = try allocator.create(Map);
        copy.* = self;
        return copy;
    }
    /// Append this section to the same config.toml used by the settings host.
    pub fn format(self: Map, buffer: []u8) std.Io.Writer.Error![]const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        try writer.writeAll("[keys]\nlayout_version = " ++ layout_version ++ "\n");
        for (self.chords, 0..) |chord, i| {
            const action: Action = @fromBackingInt(@intCast(i));
            if (chord.key == .unknown and canBeUnbound(action)) {
                try writer.print("{s} = \"unbound\"\n", .{@tagName(action)});
                continue;
            }
            try writer.print("{s} = \"{s}{s}{s}{s}{s}\"\n", .{ @tagName(action), if (chord.command) "cmd+" else "", if (chord.control) "ctrl+" else "", if (chord.shift) "shift+" else "", if (chord.option) "alt+" else "", @tagName(chord.key) });
        }
        return writer.buffered();
    }
    pub fn parse(source: []const u8) !Map {
        var map: Map = .{};
        var active = false;
        var version: ?[]const u8 = null;
        var seen: [action_count]bool = @splat(false);
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                active = std.mem.eql(u8, line, "[keys]");
                continue;
            }
            if (!active) continue;
            const split = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidFormat;
            const name = std.mem.trim(u8, line[0..split], " ");
            const quoted = std.mem.trim(u8, line[split + 1 ..], " ");
            if (std.mem.eql(u8, name, "layout_version")) {
                if (version != null or (!std.mem.eql(u8, quoted, "2") and !std.mem.eql(u8, quoted, "3") and !std.mem.eql(u8, quoted, layout_version))) return error.InvalidFormat;
                version = quoted;
                continue;
            }
            const action = std.meta.stringToEnum(Action, name) orelse return error.UnknownAction;
            if (seen[@backingInt(action)]) return error.DuplicateAction;
            seen[@backingInt(action)] = true;
            if (quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') return error.InvalidFormat;
            const val = quoted[1 .. quoted.len - 1];
            if (canBeUnbound(action) and std.mem.eql(u8, val, "unbound")) {
                map.chords[@backingInt(action)] = unbound;
                continue;
            }
            var parts = std.mem.splitScalar(u8, val, '+');
            var chord = Chord{ .key = .unknown, .command = false };
            while (parts.next()) |part| {
                if (std.mem.eql(u8, part, "cmd")) chord.command = true else if (std.mem.eql(u8, part, "ctrl")) chord.control = true else if (std.mem.eql(u8, part, "shift")) chord.shift = true else if (std.mem.eql(u8, part, "alt")) chord.option = true else chord.key = std.meta.stringToEnum(KeyCode, part) orelse return error.InvalidKey;
            }
            if (chord.key == .unknown) return error.ReservedKey;
            map.chords[@backingInt(action)] = chord;
        }
        // Older settings serialized every default. Upgrade those bindings while
        // keeping customized chords and any keys they already occupy.
        for (previous_defaults) |previous| {
            const index = @backingInt(previous.action);
            if (seen[index] and (version != null or !map.chords[index].eql(previous.chord))) continue;
            const preferred = defaults()[index];
            map.chords[index] = if (preferred.key == .unknown or map.conflict(previous.action, preferred) == null)
                preferred
            else if (map.conflict(previous.action, previous.chord) == null)
                previous.chord
            else
                unbound;
        }
        // Version 3 used Cmd+Shift+O, version 2 used Cmd+P, and older files
        // used Cmd+K. Never steal a custom binding or a key held by another action.
        const is_current_layout = std.mem.eql(u8, version orelse "", layout_version);
        const quick = @backingInt(Action.quick_connect);
        const old = map.chords[quick];
        const is_old_quick_default =
            (version == null and (old.eql(.{ .key = .k }) or old.eql(.{ .key = .p }) or old.eql(.{ .key = .o, .shift = true }))) or
            (std.mem.eql(u8, version orelse "", "2") and old.eql(.{ .key = .p })) or
            (std.mem.eql(u8, version orelse "", "3") and old.eql(.{ .key = .o, .shift = true }));
        const will_migrate_quick = !seen[quick] or (!is_current_layout and is_old_quick_default);
        // Layout v4 moves Cmd+T from the + session menu to Quick Connect and
        // leaves the + session menu unbound by default. Release an unedited
        // pre-v4 Cmd+T on `new_tab` only when `quick_connect` is actually
        // migrating to Cmd+T, while keeping customized bindings untouched.
        const new_tab_index = @backingInt(Action.new_tab);
        if (!seen[new_tab_index] or (!is_current_layout and will_migrate_quick and map.chords[new_tab_index].eql(.{ .key = .t }))) {
            map.chords[new_tab_index] = unbound;
        }
        if (will_migrate_quick) {
            const preferred = defaults()[quick];
            map.chords[quick] = if (map.conflict(.quick_connect, preferred) == null) preferred else unbound;
        }
        // Existing custom chords take precedence over newly introduced defaults.
        for (notes_actions ++ pane_actions) |action| {
            const index = @backingInt(action);
            if (!seen[index] and map.conflict(action, map.chords[index]) != null) {
                map.chords[index] = unbound;
            }
        }
        // Validate final map, so a valid reassignment is independent of file ordering.
        for (map.chords, 0..) |chord, i| {
            if (chord.key == .unknown) continue;
            try map.set(@fromBackingInt(@intCast(i)), chord);
        }
        return map;
    }
    pub fn rowText(self: Map, label: []const u8, buffer: []u8) ![]const u8 {
        for (rows) |row| if (std.mem.eql(u8, row.label, label)) {
            var writer = std.Io.Writer.fixed(buffer);
            for (row.actions, 0..) |action, i| {
                if (row.actions.len == 9 and i != 0 and i != 8) continue;
                if (i > 0) try writer.writeAll(if (row.actions.len == 9) " – " else " / ");
                const chord = self.get(action);
                if (chord.key == .unknown) {
                    try writer.writeAll("未设置");
                    continue;
                }
                try writer.print("{s}{s}{s}{s}{s}", .{ if (chord.command) "⌘" else "", if (chord.control) "⌃" else "", if (chord.shift) "⇧" else "", if (chord.option) "⌥" else "", symbol(chord.key) });
            }
            return writer.buffered();
        };
        return error.UnknownRow;
    }
};
pub fn chordText(chord: Chord, buffer: []u8) ![]const u8 {
    var name_buffer: [32]u8 = undefined;
    const name = switch (chord.key) {
        .@"return" => "↩",
        .tab => "Tab",
        .space => "Space",
        .delete => "⌫",
        .escape => "Esc",
        .forward_delete => "⌦",
        .left => "←",
        .right => "→",
        .down => "↓",
        .up => "↑",
        .slash => "/",
        .minus => "-",
        .equal => "=",
        .left_bracket => "[",
        .right_bracket => "]",
        .period => ".",
        .comma => ",",
        .semicolon => ";",
        .quote => "'",
        .backslash => "\\",
        .grave => "`",
        .page_up => "PageUp",
        .page_down => "PageDown",
        .unknown => "未设置",
        else => blk: {
            const raw = @tagName(chord.key);
            for (raw, 0..) |char, index| name_buffer[index] = std.ascii.toUpper(char);
            break :blk name_buffer[0..raw.len];
        },
    };
    return std.fmt.bufPrint(buffer, "{s}{s}{s}{s}{s}", .{ if (chord.command) "⌘" else "", if (chord.control) "⌃" else "", if (chord.shift) "⇧" else "", if (chord.option) "⌥" else "", name });
}

pub fn hint(label: []const u8, chord: Chord, buffer: []u8) []const u8 {
    if (chord.key == .unknown) return label;
    var shortcut: [48]u8 = undefined;
    const text = chordText(chord, &shortcut) catch return label;
    return std.fmt.bufPrint(buffer, "{s} {s}", .{ label, text }) catch label;
}

test "shortcut hint follows custom bindings and omits unbound keys" {
    var keys: Map = .{};
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("新建会话", hint("新建会话", keys.get(.new_tab), &buffer));
    try std.testing.expectEqualStrings("快速连接 ⌘T", hint("快速连接", keys.get(.quick_connect), &buffer));
    try keys.set(.quick_connect, .{ .key = .slash, .shift = true });
    try std.testing.expectEqualStrings("快速连接 ⌘⇧/", hint("快速连接", keys.get(.quick_connect), &buffer));
    try std.testing.expectEqualStrings("广播", hint("广播", keys.get(.broadcast), &buffer));
}

fn symbol(key: KeyCode) []const u8 {
    return switch (key) {
        .tab => "⇥",
        .left => "←",
        .right => "→",
        .left_bracket => "[",
        .right_bracket => "]",
        .semicolon => ";",
        .a => "A",
        .b => "B",
        .c => "C",
        .d => "D",
        .e => "E",
        .f => "F",
        .g => "G",
        .h => "H",
        .i => "I",
        .j => "J",
        .k => "K",
        .l => "L",
        .m => "M",
        .n => "N",
        .o => "O",
        .p => "P",
        .q => "Q",
        .r => "R",
        .s => "S",
        .t => "T",
        .u => "U",
        .v => "V",
        .w => "W",
        .x => "X",
        .y => "Y",
        .z => "Z",
        else => @tagName(key),
    };
}
fn defaults() [action_count]Chord {
    return .{
        unbound,
        .{ .key = .w },
        .{ .key = .@"1" },
        .{ .key = .@"2" },
        .{ .key = .@"3" },
        .{ .key = .@"4" },
        .{ .key = .@"5" },
        .{ .key = .@"6" },
        .{ .key = .@"7" },
        .{ .key = .@"8" },
        .{ .key = .@"9" },
        .{ .key = .left_bracket, .shift = true },
        .{ .key = .right_bracket, .shift = true },
        .{ .key = .tab, .command = false, .control = true },
        .{ .key = .d },
        .{ .key = .d, .shift = true },
        .{ .key = .c },
        .{ .key = .v },
        .{ .key = .f },
        .{ .key = .i },
        .{ .key = .right, .command = false },
        .{ .key = .t },
        .{ .key = .r },
        .{ .key = .b },
        .{ .key = .j },
        .{ .key = .u },
        unbound,
        .{ .key = .n, .option = true },
        .{ .key = .b, .option = true },
        .{ .key = .left, .option = true },
        .{ .key = .right, .option = true },
    };
}

test "notes shortcuts preserve existing custom chords when reading legacy maps" {
    const mods = struct { super: bool = true, shift: bool = false, ctrl: bool = false, alt: bool = false };
    const defaults_map: Map = .{};
    try std.testing.expectEqual(Action.notes_float, defaults_map.match(KeyCode.n, mods{ .alt = true }).?);
    try std.testing.expectEqual(Action.notes_directory, defaults_map.match(KeyCode.b, mods{ .alt = true }).?);
    try std.testing.expectEqual(Action.sidebar, defaults_map.match(KeyCode.b, mods{}).?);
    try std.testing.expect(defaults_map.match(KeyCode.n, mods{}) == null);

    var map = try Map.parse("[keys]\nai = \"cmd+alt+n\"\nsearch = \"cmd+alt+b\"\n");
    try std.testing.expectEqual(Action.ai, map.match(KeyCode.n, mods{ .alt = true }).?);
    try std.testing.expectEqual(Action.search, map.match(KeyCode.b, mods{ .alt = true }).?);
    try std.testing.expectEqual(KeyCode.unknown, map.get(.notes_float).key);
    try std.testing.expectEqual(KeyCode.unknown, map.get(.notes_directory).key);
    try std.testing.expectError(error.Conflict, map.set(.notes_float, .{ .key = .n, .option = true }));
    try map.set(.notes_float, .{ .key = .p, .option = true });
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualDeep(map, try Map.parse(try map.format(&buffer)));
    try map.set(.search, .{ .key = .f });
    try std.testing.expectEqualDeep(map, try Map.parse(try map.format(&buffer)));
}

test "notes shortcuts reject native and fixed commands while accepting unused chords" {
    var map: Map = .{};
    for ([_]Chord{
        .{ .key = .n },                 .{ .key = .s },                                .{ .key = .z, .shift = true },
        .{ .key = .q, .option = true }, .{ .key = .w, .shift = true, .option = true }, .{ .key = .grave, .option = true },
        .{ .key = .h, .option = true },
    }) |chord| {
        try std.testing.expectError(error.BuiltInKeyReserved, map.set(.notes_float, chord));
        try std.testing.expectError(error.BuiltInKeyReserved, map.set(.notes_directory, chord));
    }
    try map.set(.notes_float, .{ .key = .z, .option = true });
    try map.set(.notes_directory, .{ .key = .b, .shift = true });
    try std.testing.expectError(error.BuiltInKeyReserved, Map.parse("[keys]\nnotes_directory = \"cmd+s\"\n"));
    try std.testing.expectError(error.InvalidKey, Map.parse("[keys]\nai = \"unbound\"\n"));
}

test "shortcut layout updates previous defaults and preserves customized bindings" {
    const legacy = "[keys]\nquick_connect = \"cmd+k\"\ncompletion = \"cmd+semicolon\"\nbroadcast = \"cmd+shift+i\"\n";
    try std.testing.expectEqualDeep(Map{}, try Map.parse(legacy));
    var custom = try Map.parse("[keys]\nsearch = \"cmd+p\"\ncompletion = \"cmd+shift+space\"\nbroadcast = \"cmd+alt+i\"\n");
    try std.testing.expectEqualDeep((Map{}).get(.quick_connect), custom.get(.quick_connect));
    try std.testing.expectEqual(KeyCode.p, custom.get(.search).key);
    try std.testing.expect(custom.get(.completion).eql(.{ .key = .space, .shift = true }));
    try std.testing.expect(custom.get(.broadcast).eql(.{ .key = .i, .option = true }));
    try custom.set(.completion, .{ .key = .semicolon });
    try custom.set(.broadcast, .{ .key = .i, .shift = true });
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualDeep(custom, try Map.parse(try custom.format(&buffer)));
    try std.testing.expectEqualDeep(Map{}, try Map.parse(try (Map{}).format(&buffer)));
}

test "pure shortcut map parses entire config and routes foreign enum by tag" {
    const ForeignKey = enum { f, tab, c };
    const Mods = struct { super: bool = false, ctrl: bool = false, shift: bool = false, alt: bool = false };
    const map = try Map.parse("[ui]\nfont_size = 14\n[keys]\nsearch = \"cmd+e\"\n[log]\nring_mb = 64\n");
    try std.testing.expectEqual(KeyCode.e, map.get(.search).key);
    try std.testing.expect((Map{}).match(ForeignKey.tab, Mods{ .ctrl = true }) == null);
    try std.testing.expect((Map{}).match(ForeignKey.c, Mods{ .ctrl = true }) == null);
    try std.testing.expectEqual(Action.search, (Map{}).match(ForeignKey.f, Mods{ .super = true }).?);
    try std.testing.expectError(error.Conflict, Map.parse("[keys]\nsearch = \"cmd+j\"\n"));
}

test "pane focus defaults respect existing custom arrow bindings" {
    const Mods = struct { super: bool = true, ctrl: bool = false, shift: bool = false, alt: bool = true };
    const factory: Map = .{};
    try std.testing.expectEqual(Action.previous_pane, factory.match(KeyCode.left, Mods{}));
    try std.testing.expectEqual(Action.next_pane, factory.match(KeyCode.right, Mods{}));
    const legacy = try Map.parse("[keys]\nsearch = \"cmd+alt+left\"\n");
    try std.testing.expectEqual(Action.search, legacy.match(KeyCode.left, Mods{}));
    try std.testing.expectEqual(KeyCode.unknown, legacy.get(.previous_pane).key);
    try std.testing.expectEqual(Action.next_pane, legacy.match(KeyCode.right, Mods{}));
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualDeep(legacy, try Map.parse(try legacy.format(&buffer)));
}

test "quick connect migrates legacy defaults to Cmd+T without stealing custom bindings" {
    const v2 = "[keys]\nlayout_version = 2\n";
    const v3 = "[keys]\nlayout_version = 3\n";
    const migrated_v2 = try Map.parse(v2 ++ "new_tab = \"cmd+t\"\nquick_connect = \"cmd+p\"\n");
    try std.testing.expectEqualDeep(Map{}, migrated_v2);
    const migrated_v3 = try Map.parse(v3 ++ "new_tab = \"cmd+t\"\nquick_connect = \"cmd+shift+o\"\n");
    try std.testing.expectEqualDeep(Map{}, migrated_v3);
    const custom_v2 = try Map.parse(v2 ++ "quick_connect = \"cmd+k\"\ncompletion = \"cmd+semicolon\"\n");
    try std.testing.expectEqual(KeyCode.k, custom_v2.get(.quick_connect).key);
    try std.testing.expectEqual(KeyCode.semicolon, custom_v2.get(.completion).key);
    const custom_v3 = try Map.parse(v3 ++ "new_tab = \"cmd+shift+b\"\nquick_connect = \"cmd+p\"\n");
    try std.testing.expect(custom_v3.get(.new_tab).eql(.{ .key = .b, .shift = true }));
    try std.testing.expectEqual(KeyCode.p, custom_v3.get(.quick_connect).key);
    const occupied = try Map.parse(v3 ++ "new_tab = \"cmd+shift+b\"\nquick_connect = \"cmd+shift+o\"\nsearch = \"cmd+t\"\n");
    try std.testing.expectEqual(KeyCode.unknown, occupied.get(.quick_connect).key);
    try std.testing.expectEqualDeep(migrated_v3.get(.quick_connect), occupied.get(.search));
    try std.testing.expectEqual(KeyCode.unknown, (try Map.parse(v3 ++ "quick_connect = \"unbound\"\n")).get(.quick_connect).key);
    var chosen: Map = .{};
    try chosen.set(.quick_connect, .{ .key = .p });
    try chosen.set(.new_tab, .{ .key = .t });
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualDeep(chosen, try Map.parse(try chosen.format(&buffer)));
}
