const std = @import("std");
const ui = @import("ui");
const S = @import("ai_composer_controls_styles.zig");
const Skill = @import("../config/ai_extensions.zig").Skill;

const reference = @import("../plugins/notes/reference.zig");
pub const NoteChoice = @import("../plugins/notes/choices.zig").Choice;
const note_command = "/引用笔记";
const note_alias = "/note";
const command = "/skill";
pub const Shortcut = enum {
    skill,
    note,
    model,
    permission,
    execution,
    auto,
    swarm,
    boost,
    new_session,
    compact,
    workspace,
    fn name(self: Shortcut) []const u8 {
        return switch (self) {
            .skill => "/skill",
            .note => note_command,
            .model => "/model",
            .permission => "/permission",
            .execution => "/execution",
            .auto => "/auto",
            .swarm => "/swarm",
            .boost => "/boost",
            .new_session => "/new",
            .compact => "/compact",
            .workspace => "/workspace",
        };
    }
    fn matchesPrefix(self: Shortcut, prefix: []const u8) bool {
        if (std.mem.startsWith(u8, self.name(), prefix)) return true;
        if (self == .note and std.mem.startsWith(u8, note_alias, prefix)) return true;
        return false;
    }
    fn hint(self: Shortcut) []const u8 {
        return switch (self) {
            .skill => "选择技能",
            .note => "按标题或目录查找笔记（/note）",
            .model => "模型与推理强度",
            .permission => "工具执行权限",
            .execution => "命令执行方式",
            .auto => "自动编排智能体",
            .swarm => "协作智能体编排",
            .boost => "强化智能体编排",
            .new_session => "新建 AI 会话",
            .compact => "立即压缩对话上下文",
            .workspace => "选择或更换本地工作区",
        };
    }
    fn glyph(self: Shortcut) ui.SvgAsset {
        return switch (self) {
            .skill => ui.icons.sparkles,
            .note => ui.icons.link,
            .model => ui.icons.bot,
            .permission => ui.icons.shield,
            .execution => ui.icons.terminal,
            .auto => ui.icons.wand_sparkles,
            .swarm => ui.icons.users,
            .boost => ui.icons.zap,
            .new_session => ui.icons.plus,
            .compact => ui.icons.get("minimize-2") orelse ui.icons.sparkles,
            .workspace => ui.icons.folder,
        };
    }
    fn testId(self: Shortcut) []const u8 {
        return switch (self) {
            .skill => "ai.skill_picker.command",
            .note => "ai.command.note",
            .model => "ai.command.model",
            .permission => "ai.command.permission",
            .execution => "ai.command.execution",
            .auto => "ai.command.auto",
            .swarm => "ai.command.swarm",
            .boost => "ai.command.boost",
            .new_session => "ai.command.new",
            .compact => "ai.command.compact",
            .workspace => "ai.command.workspace",
        };
    }
};
const Menu = union(enum) { commands: []const u8, skills: []const u8, notes: []const u8 };
pub const Actions = struct {
    context: *anyopaque,
    available: *const fn (*anyopaque, u64, Shortcut) bool,
    notes: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]const NoteChoice = null,
    open: *const fn (*anyopaque, u64, Shortcut) void,
};
const row_height = S.completion_row_height;
const row_gap = S.completion_row_gap;
const padding = S.completion_padding;
const max_rows = 6;

fn menu(line: []const u8) ?Menu {
    if (line.len == 0) return null;
    if (std.mem.eql(u8, line, note_command) or std.mem.eql(u8, line, note_alias)) return .{ .notes = "" };
    if (std.mem.startsWith(u8, line, note_command ++ " ")) return .{ .notes = std.mem.trim(u8, line[note_command.len + 1 ..], " \t\r") };
    if (std.mem.startsWith(u8, line, note_alias ++ " ")) return .{ .notes = std.mem.trim(u8, line[note_alias.len + 1 ..], " \t\r") };
    if (std.mem.eql(u8, line, command)) return .{ .skills = "" };
    if (std.mem.startsWith(u8, line, command ++ " ")) return .{ .skills = std.mem.trim(u8, line[command.len + 1 ..], " \t\r") };
    if (line[0] == '/') for (std.enums.values(Shortcut)) |choice| {
        if (choice.matchesPrefix(line)) return .{ .commands = line };
    };
    return null;
}

// Existing control/skill commands remain first-line commands. Note references
// can additionally be inserted on their own line inside an existing draft.
fn lineAt(text: []const u8, cursor: usize) struct { start: usize, text: []const u8 } {
    const before = text[0..@min(cursor, text.len)];
    const pos = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
    const segment = std.mem.sliceTo(text[pos..], '\n');
    const is_note = std.mem.startsWith(u8, segment, note_command) or
        std.mem.startsWith(u8, segment, note_alias) or
        (segment.len > 1 and (std.mem.startsWith(u8, note_command, segment) or std.mem.startsWith(u8, note_alias, segment)));
    return .{ .start = pos, .text = if (pos == 0 or is_note) segment else "" };
}

pub fn isIncomplete(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, note_command) or std.mem.startsWith(u8, line, note_command ++ " ") or std.mem.eql(u8, line, note_alias) or std.mem.startsWith(u8, line, note_alias ++ " ")) return true;
    if (menu(text)) |level| return level == .commands or level == .notes or (level == .skills and level.skills.len == 0);
    return false;
}

pub const View = struct {
    cx: *ui.Cx,
    composer: *ui.Node,
    input: ui.widgets.input.TextareaResult,
    on_change: ui.Handler([]const u8),
    popup: ui.widgets.popover.PopoverResult,
    scroll: ui.widgets.ScrollAreaResult,
    row_scope: ?*ui.Scope = null,
    rows: std.ArrayList(*Row) = .empty,
    active: ?u64 = null,
    editor_revision: u64 = 0,
    line_start: usize = 0,
    dismissed: ?u64 = null,
    selected: usize = 0,
    actions: ?Actions = null,
    conversation: ?u64 = null,
    reveal_selection: bool = false,
    note_arena: ?std.heap.ArenaAllocator = null,
    note_choices: []const NoteChoice = &.{},
    note_owner: ?u64 = null,

    fn clearNotes(self: *View) void {
        if (self.note_arena) |*arena| arena.deinit();
        self.note_arena = null;
        self.note_owner = null;
        self.note_choices = &.{};
    }

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, composer: *ui.Node, input: ui.widgets.input.TextareaResult, on_change: ui.Handler([]const u8)) !*View {
        const popup = try ui.widgets.Popover(S.completionPopover(composer)).mount(scope, cx);
        popup.wrapper.setStyleInline(cx.allocator, S.wrapper());
        popup.chrome.meta.ownership.meta.test_id = "ai.skill_picker";
        popup.chrome.setStyleInline(cx.allocator, S.completionPanel(cx.viewport));
        const scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical, .background = ui.Color.TRANSPARENT, .rubber_band_y = false }).mount(popup.scope, cx);
        scroll.container.setStyleInline(cx.allocator, S.models());
        scroll.content.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column, .gap = row_gap });
        try popup.content.appendChild(cx.allocator, scroll.container);
        const self = try scope.createState(View, .{ .cx = cx, .composer = composer, .input = input, .on_change = on_change, .popup = popup, .scroll = scroll });
        try cx.addAfterLayoutHook(self, afterLayout);
        try scope.onCleanup(View, self, cleanup);
        return self;
    }

    fn cleanup(self: *View) void {
        self.clearNotes();
        self.cx.removeAfterLayoutHook(self);
        self.rows.deinit(self.cx.allocator);
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.popup.open.?.peek()) return .done;
        const count: f32 = @floatFromInt(@min(@max(self.rows.items.len, 1), max_rows));
        const height = padding * 2 + row_height * count + row_gap * (count - 1);
        return if (S.layoutCompletion(self.cx, self.popup.chrome, self.composer, height)) .needs_layout else .done;
    }

    pub fn refresh(self: *View, conversation: ?u64, revision: u64, skills: []const Skill, allowed_ids: ?[]const []const u8) !void {
        self.conversation = conversation;
        const focused = self.cx.focus_manager.getFocused();
        const has_focus = if (focused) |node| node == self.input.input or node.isDescendantOf(self.popup.chrome) else false;
        const text = self.input.state.getText();
        const segment = lineAt(text, self.input.state.cursor.offset);
        self.line_start = segment.start;
        const line = segment.text;
        const level = if (conversation != null and has_focus and !self.input.state.disabled and !self.input.state.imeIsComposing()) menu(line) else null;
        if (level == null or level.? != .notes or self.note_owner != conversation) self.clearNotes();
        if (level == null) {
            self.popup.open.?.set(false);
            self.active = null;
            self.dismissed = null;
            return;
        }
        var hash = std.hash.Wyhash.init(0);
        hash.update(line);
        std.hash.autoHash(&hash, .{ conversation, revision, self.line_start, S.theme.current() });
        if (level.? == .commands) for (std.enums.values(Shortcut)) |choice| std.hash.autoHash(&hash, self.available(choice));
        if (allowed_ids) |ids| for (ids) |id| hash.update(id);
        const key = hash.final();
        if (self.active == key) {
            self.editor_revision = self.input.state.doc.revision;
            // Outside-click dismissal is owned by the native popover.
            if (!self.popup.open.?.peek()) self.dismissed = key;
            if (self.reveal_selection and self.scroll.state.viewport_height > 0 and self.rows.items.len > 0) {
                ui.widgets.scrollRectIntoView(self.scroll.state, self.scroll.content, @as(f32, @floatFromInt(self.selected)) * (row_height + row_gap), row_height, .nearest);
                self.reveal_selection = false;
            }
            return;
        }
        if (self.dismissed == key) return;
        self.dismissed = null;
        self.active = null;
        self.clearRows();
        const row_scope = try self.popup.scope.childScope();
        self.row_scope = row_scope;
        switch (level.?) {
            .commands => |prefix| {
                for (std.enums.values(Shortcut)) |choice| {
                    if (self.available(choice) and choice.matchesPrefix(prefix)) try self.addRow(row_scope, choice.name(), choice);
                }
                if (self.rows.items.len == 0) try self.emptyHint("当前会话暂不可使用此命令");
            },
            .notes => |term| {
                if (self.note_arena == null) {
                    self.note_arena = std.heap.ArenaAllocator.init(self.cx.allocator);
                    self.note_owner = conversation;
                    self.note_choices = blk: {
                        break :blk if (self.actions) |actions| if (actions.notes) |load_notes| load_notes(actions.context, self.note_arena.?.allocator()) catch {
                            try self.emptyHint("无法读取笔记列表");
                            break :blk &.{};
                        } else &.{} else &.{};
                    };
                }
                for (self.note_choices) |choice| {
                    if (term.len != 0 and std.ascii.findIgnoreCase(choice.title, term) == null and std.ascii.findIgnoreCase(choice.path, term) == null) continue;
                    if (self.rows.items.len == 48) {
                        try self.emptyHint("输入更具体的标题或目录以缩小范围");
                        break;
                    }
                    try self.addNoteRow(row_scope, choice);
                }
                if (self.scroll.content.children.items.len == 0) try self.emptyHint(if (term.len == 0) "没有允许 AI 读取的笔记" else "没有匹配的笔记");
            },
            .skills => |query| {
                for (skills) |skill| {
                    if (!skill.enabled) continue;
                    if (allowed_ids) |ids| {
                        for (ids) |id| {
                            if (std.mem.eql(u8, id, skill.id)) break;
                        } else continue;
                    }
                    if (query.len == 0 or std.ascii.findIgnoreCase(skill.name, query) != null) try self.addRow(row_scope, skill.name, null);
                }
                if (self.rows.items.len == 0) try self.emptyHint(if (query.len == 0) "没有可用技能" else "没有匹配的技能");
            },
        }
        self.selected = 0;
        self.reveal_selection = true;
        S.paintCompletionPanel(self.cx, self.popup.chrome);
        self.active = key;
        self.editor_revision = self.input.state.doc.revision;
        self.popup.open.?.set(true);
        self.cx.requestRedraw();
    }

    fn emptyHint(self: *View, hint: []const u8) !void {
        const label = try ui.text(self.cx, hint, S.completionHint());
        label.setStyleInline(self.cx.allocator, .{ .height = .{ .px = row_height }, .width = .fill(), .padding = .{ .left = 8, .top = 6 } });
        try self.scroll.content.appendChild(self.cx.allocator, label);
    }

    fn clearRows(self: *View) void {
        // Rebuild only at the controller's layout safe point.
        while (self.scroll.content.children.items.len != 0) {
            const child = self.scroll.content.children.items[0];
            self.cx.detachChild(self.scroll.content, child);
            self.cx.destroyDetached(child);
        }
        if (self.row_scope) |scope| scope.dispose();
        self.row_scope = null;
        self.rows.clearRetainingCapacity();
    }

    const Row = struct {
        view: *View,
        name: *ui.Signal([]const u8),
        style: *ui.Signal(ui.BoxStyle),
        button: *ui.Node = undefined,
        shortcut: ?Shortcut,
        note: ?NoteChoice = null,
        fn click(self: *Row) void {
            self.view.choose(self) catch |err| std.log.warn("AI skill selection: {s}", .{@errorName(err)});
        }
    };

    fn addRow(self: *View, scope: *ui.Scope, name: []const u8, shortcut: ?Shortcut) !void {
        try self.rows.ensureUnusedCapacity(self.cx.allocator, 1);
        const selected = self.rows.items.len == 0;
        const row = try scope.createState(Row, .{
            .view = self,
            .name = try scope.createText(name, .{}),
            .style = try scope.createSignal(ui.BoxStyle, S.completionRow(selected)),
            .shortcut = shortcut,
        });
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .a11y_label = row.name,
            .base_style = row.style,
            .hover_style = S.hoverOptional(),
            .on_click = self.cx.on(Row, row, Row.click),
        }).mount(scope, self.cx);
        for (button.children.items) |child| child.setDisplay(.none);
        button.setStyleInline(self.cx.allocator, .{ .justify = .start });
        errdefer self.cx.destroyDetached(button);
        button.meta.ownership.meta.test_id = if (shortcut) |item| item.testId() else "ai.skill_picker.skill";
        if (button.behavior.interaction.a11y) |*attrs| attrs.selected = selected;
        try button.appendChild(self.cx.allocator, try ui.iconTint(self.cx, if (shortcut) |item| item.glyph() else if (self.note_arena != null) ui.icons.link else ui.icons.sparkles, S.theme.current().fg_2, S.icon(14)));
        const label = try ui.text(self.cx, "", S.completionLabel());
        try label.setTextContent(self.cx.allocator, name);
        label.setStyleInline(self.cx.allocator, S.flexibleLabel(17));
        label.setHitTestVisible(false);
        try button.appendChild(self.cx.allocator, label);
        if (shortcut) |item| {
            const hint = try ui.text(self.cx, item.hint(), S.completionHint());
            hint.setHitTestVisible(false);
            try button.appendChild(self.cx.allocator, hint);
            try button.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.chevron_right, S.theme.current().fg_2, S.icon(12)));
        }
        try self.scroll.content.appendChild(self.cx.allocator, button);
        row.button = button;
        self.rows.appendAssumeCapacity(row);
    }

    fn addNoteRow(self: *View, scope: *ui.Scope, choice: NoteChoice) !void {
        try self.addRow(scope, choice.title, null);
        const row = self.rows.items[self.rows.items.len - 1];
        row.note = choice;
        row.button.meta.ownership.meta.test_id = "ai.note_picker.note";
        const detail = try ui.text(self.cx, "", S.completionHint());
        try detail.setTextContent(self.cx.allocator, choice.path);
        detail.setHitTestVisible(false);
        try row.button.appendChild(self.cx.allocator, detail);
    }

    fn activeLine(self: *View) ?[]const u8 {
        const editor = self.input.state;
        if (!self.popup.open.?.peek() or editor.disabled or editor.imeIsComposing() or self.editor_revision != editor.doc.revision) return null;
        const segment = lineAt(editor.getText(), editor.cursor.offset);
        return if (segment.start == self.line_start and segment.text.len != 0) segment.text else null;
    }

    fn available(self: *View, item: Shortcut) bool {
        if (item == .skill) return true;
        if (item == .note) return if (self.actions) |actions| actions.notes != null else false;
        const actions = self.actions orelse return false;
        return actions.available(actions.context, self.conversation orelse return false, item);
    }

    fn choose(self: *View, row: *const Row) !void {
        const editor = self.input.state;
        const line = self.activeLine() orelse return;
        const level = menu(line) orelse return;
        const chosen = row.shortcut;
        if ((level == .commands) != (chosen != null)) return;
        if (chosen) |item| {
            if (!self.available(item) or !item.matchesPrefix(line)) return;
            if (item == .skill or item == .note) {
                try editor.replaceRangeChecked(self.line_start, self.line_start + line.len, if (item == .note) note_command ++ " " else item.name());
            } else {
                // Local UI shortcuts are never sent as prompts. Keep the rest
                // of a multiline draft and only open the actual captured UI.
                try editor.replaceRangeChecked(self.line_start, @min(editor.getText().len, self.line_start + line.len + 1), "");
                self.popup.open.?.set(false);
            }
        } else {
            const replacement = if (row.note) |note| blk: {
                if (level != .notes) return;
                const link = try reference.markdown(self.cx.allocator, note.title, note.key);
                defer self.cx.allocator.free(link);
                break :blk try std.fmt.allocPrint(self.cx.allocator, "{s}\n", .{link});
            } else try std.fmt.allocPrint(self.cx.allocator, command ++ " {s}\n", .{row.name.peek()});
            defer self.cx.allocator.free(replacement);
            try editor.replaceRangeChecked(self.line_start, @min(editor.getText().len, self.line_start + line.len + 1), replacement);
            self.popup.open.?.set(false);
        }
        const conversation = self.conversation;
        const edited = editor.getText();
        self.input.value.?.set(edited);
        self.on_change.call(edited);
        self.cx.setFocus(self.input.input);
        if (chosen) |item| if (item != .skill and item != .note) if (self.actions) |actions| if (conversation) |owner| {
            if (actions.available(actions.context, owner, item)) actions.open(actions.context, owner, item);
        };
        self.cx.requestRedraw();
    }

    pub fn handleKey(self: *View, key: ui.events.KeyEvent) bool {
        if (self.activeLine() == null or key.modifiers.super or key.modifiers.ctrl or key.modifiers.alt or key.modifiers.shift) return false;
        switch (key.key) {
            .escape => self.popup.open.?.set(false),
            .@"return", .tab => {
                if (self.rows.items.len != 0) self.rows.items[self.selected].click();
            },
            .up, .down => {
                if (self.rows.items.len == 0) return true;
                const previous = self.selected;
                self.selected = if (key.key == .up) previous -| 1 else @min(previous + 1, self.rows.items.len - 1);
                for ([_]usize{ previous, self.selected }) |index| {
                    const row = self.rows.items[index];
                    row.style.set(S.completionRow(index == self.selected));
                    if (row.button.behavior.interaction.a11y) |*attrs| attrs.selected = index == self.selected;
                }
                self.reveal_selection = true;
            },
            else => return false,
        }
        self.cx.requestRedraw();
        return true;
    }
};
