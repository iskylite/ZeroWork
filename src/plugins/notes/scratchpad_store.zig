//! Persistent 5-slot Quick Scratchpad repository stored under
//! `<app_data>/scratchpad/state.json`. Completely isolated from `notes/libraries/`
//! and never exposed to built-in AI tools.
const std = @import("std");
const model = @import("model.zig");
const Store = @import("store.zig").Store;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const slot_count: usize = 5;
pub const schema_version: u32 = 1;
const directory_name = "scratchpad";
const state_filename = "state.json";
const max_state_bytes: usize = 8 * 1024 * 1024;
const max_slot_bytes: usize = 1024 * 1024;
const private_dir: Dir.Permissions = @fromBackingInt(0o700);
const private_file: std.Io.File.Permissions = @fromBackingInt(0o600);

pub const WindowMode = enum(u8) {
    transient = 0,
    floating = 1,
    desktop_sticky = 2,
};

pub const Frame = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
};

pub const Slot = struct {
    body_md: []u8,
    updated_at: i64 = 0,
};

const PersistedSlot = struct {
    body_md: []const u8 = "",
    updated_at: i64 = 0,
};

const PersistedState = struct {
    schema_version: u32 = schema_version,
    active_slot: u8 = 0,
    window_mode: u8 = @intFromEnum(WindowMode.floating),
    frame: ?Frame = null,
    slots: []const PersistedSlot = &.{},
};

pub const ArchiveResult = struct {
    key: model.NoteKey,
    library_name: []u8,

    pub fn deinit(self: ArchiveResult, allocator: Allocator) void {
        allocator.free(self.library_name);
    }
};

const ClearedBackup = struct {
    slot: u8,
    body_md: []u8,
    updated_at: i64,
};

pub const ScratchpadStore = struct {
    allocator: Allocator,
    io: std.Io,
    dir: Dir,
    active_slot: u8 = 0,
    window_mode: WindowMode = .floating,
    frame: ?Frame = null,
    slots: [slot_count]Slot,
    last_cleared: ?ClearedBackup = null,
    revision: u64 = 1,

    pub fn init(allocator: Allocator, io: std.Io, application_data: Dir) !ScratchpadStore {
        const dir = try ensureDir(io, application_data, directory_name);
        errdefer dir.close(io);
        var self: ScratchpadStore = .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .slots = undefined,
        };
        for (&self.slots) |*slot| {
            slot.* = .{ .body_md = try allocator.dupe(u8, ""), .updated_at = 0 };
        }
        errdefer self.freeSlots();
        self.loadExisting() catch |err| {
            std.log.warn("scratchpad state load failed ({s}); preserving corrupt file", .{@errorName(err)});
            self.dir.rename(state_filename, self.dir, state_filename ++ ".corrupt", self.io) catch {};
        };
        return self;
    }

    pub fn deinit(self: *ScratchpadStore) void {
        self.freeLastCleared();
        self.freeSlots();
        self.dir.close(self.io);
        self.* = undefined;
    }

    fn freeSlots(self: *ScratchpadStore) void {
        for (&self.slots) |*slot| self.allocator.free(slot.body_md);
    }

    fn freeLastCleared(self: *ScratchpadStore) void {
        if (self.last_cleared) |backup| {
            self.allocator.free(backup.body_md);
            self.last_cleared = null;
        }
    }

    fn now(self: *const ScratchpadStore) i64 {
        return std.Io.Clock.real.now(self.io).toMilliseconds();
    }

    fn validateSlot(slot: u8) !usize {
        if (slot >= slot_count) return error.InvalidSlot;
        return @intCast(slot);
    }

    pub fn body(self: *const ScratchpadStore, slot: u8) []const u8 {
        if (slot >= slot_count) return "";
        return self.slots[slot].body_md;
    }

    pub fn updatedAt(self: *const ScratchpadStore, slot: u8) i64 {
        if (slot >= slot_count) return 0;
        return self.slots[slot].updated_at;
    }

    pub fn hasContent(self: *const ScratchpadStore, slot: u8) bool {
        if (slot >= slot_count) return false;
        return std.mem.trim(u8, self.slots[slot].body_md, " \t\r\n").len != 0;
    }

    pub fn occupiedMask(self: *const ScratchpadStore) u8 {
        var mask: u8 = 0;
        for (0..slot_count) |i| {
            if (self.hasContent(@intCast(i))) mask |= @as(u8, 1) << @intCast(i);
        }
        return mask;
    }

    pub fn setActiveSlot(self: *ScratchpadStore, slot: u8) !void {
        _ = try validateSlot(slot);
        if (self.active_slot == slot) return;
        self.active_slot = slot;
        try self.persist();
    }

    pub fn setWindowMode(self: *ScratchpadStore, mode: WindowMode) !void {
        if (self.window_mode == mode) return;
        self.window_mode = mode;
        try self.persist();
    }

    pub fn setFrame(self: *ScratchpadStore, frame: Frame) !void {
        if (!std.math.isFinite(frame.x) or !std.math.isFinite(frame.y) or
            !std.math.isFinite(frame.w) or !std.math.isFinite(frame.h))
        {
            return error.InvalidFrame;
        }
        if (frame.w < 200 or frame.h < 180) return error.InvalidFrame;
        self.frame = frame;
        try self.persist();
    }

    pub fn updateBody(self: *ScratchpadStore, slot: u8, markdown: []const u8) !void {
        const idx = try validateSlot(slot);
        if (markdown.len > max_slot_bytes) return error.SlotTooLarge;
        if (!std.unicode.utf8ValidateSlice(markdown)) return error.InvalidUtf8;
        if (std.mem.eql(u8, self.slots[idx].body_md, markdown)) return;
        const copy = try self.allocator.dupe(u8, markdown);
        self.allocator.free(self.slots[idx].body_md);
        self.slots[idx].body_md = copy;
        self.slots[idx].updated_at = self.now();
        self.revision +%= 1;
        try self.persist();
    }

    pub fn appendClip(self: *ScratchpadStore, text: []const u8) !u8 {
        const trimmed = std.mem.trim(u8, text, "\r\n");
        if (trimmed.len == 0) return self.active_slot;
        const idx = self.active_slot;
        const existing = self.slots[idx].body_md;
        const next = if (std.mem.trim(u8, existing, " \t\r\n").len == 0)
            try self.allocator.dupe(u8, trimmed)
        else
            try std.fmt.allocPrint(self.allocator, "{s}\n\n{s}", .{ existing, trimmed });
        errdefer self.allocator.free(next);
        if (next.len > max_slot_bytes) return error.SlotTooLarge;
        if (!std.unicode.utf8ValidateSlice(next)) return error.InvalidUtf8;
        self.allocator.free(self.slots[idx].body_md);
        self.slots[idx].body_md = next;
        self.slots[idx].updated_at = self.now();
        self.revision +%= 1;
        try self.persist();
        return idx;
    }

    pub fn clearSlot(self: *ScratchpadStore, slot: u8) !void {
        const idx = try validateSlot(slot);
        if (self.slots[idx].body_md.len == 0) return;
        const backup_body = try self.allocator.dupe(u8, self.slots[idx].body_md);
        const empty = try self.allocator.dupe(u8, "");
        self.freeLastCleared();
        self.last_cleared = .{
            .slot = slot,
            .body_md = backup_body,
            .updated_at = self.slots[idx].updated_at,
        };
        self.allocator.free(self.slots[idx].body_md);
        self.slots[idx].body_md = empty;
        self.slots[idx].updated_at = self.now();
        self.revision +%= 1;
        try self.persist();
    }

    pub fn undoClear(self: *ScratchpadStore) !bool {
        const backup = self.last_cleared orelse return false;
        const idx = try validateSlot(backup.slot);
        const restored = try self.allocator.dupe(u8, backup.body_md);
        self.allocator.free(self.slots[idx].body_md);
        self.slots[idx].body_md = restored;
        self.slots[idx].updated_at = backup.updated_at;
        self.active_slot = backup.slot;
        self.freeLastCleared();
        self.revision +%= 1;
        try self.persist();
        return true;
    }

    pub fn deriveTitle(body_md: []const u8, buf: *[model.max_title * 4]u8) []const u8 {
        var lines = std.mem.splitScalar(u8, body_md, '\n');
        while (lines.next()) |raw_line| {
            var line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            // Strip leading markdown heading markers (`# `, `## `, ...).
            while (line.len > 0 and line[0] == '#') line = line[1..];
            line = std.mem.trim(u8, line, " \t");
            if (line.len == 0) continue;
            var chars: usize = 0;
            var end: usize = 0;
            var view = std.unicode.Utf8View.initUnchecked(line);
            var it = view.iterator();
            while (it.nextCodepointSlice()) |cp| {
                if (chars >= 60 or end + cp.len > buf.len) break;
                @memcpy(buf[end .. end + cp.len], cp);
                end += cp.len;
                chars += 1;
            }
            if (end > 0) return buf[0..end];
        }
        return "临时笔记";
    }

    /// Archives a scratchpad slot into a managed Notes library.
    /// Defaults to the dedicated AI-isolated `"临时归档"` library unless an
    /// explicit `requested_library_id` is supplied.
    pub fn archiveToLibrary(
        self: *ScratchpadStore,
        slot: u8,
        notes_store: *Store,
        requested_library_id: ?model.LibraryId,
    ) !ArchiveResult {
        const idx = try validateSlot(slot);
        const content = self.slots[idx].body_md;
        if (std.mem.trim(u8, content, " \t\r\n").len == 0) return error.EmptyScratchpad;
        const notes_store_mod = @import("store.zig");
        if (content.len > notes_store_mod.max_note_bytes) return error.RecordTooLarge;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var lib_id: ?model.LibraryId = requested_library_id;
        var lib_name: ?[]const u8 = null;
        if (lib_id) |id| {
            if (notes_store.loadLibrary(a, id, .active)) |parsed| {
                defer parsed.deinit();
                lib_name = try a.dupe(u8, parsed.value.name);
            } else |_| {
                lib_id = null;
            }
        }
        if (lib_id == null) {
            const ids = try notes_store.listLibraryIds(a, .active);
            for (ids) |id| {
                var parsed = notes_store.loadLibrary(a, id, .active) catch continue;
                defer parsed.deinit();
                if (std.mem.eql(u8, parsed.value.name, "临时归档") and !parsed.value.ai_readable and !parsed.value.ai_writable) {
                    lib_id = id;
                    lib_name = try a.dupe(u8, parsed.value.name);
                    break;
                }
            }
            if (lib_id == null) {
                const created = try notes_store.createLibrary("临时归档");
                lib_id = created;
                lib_name = "临时归档";
            }
        }

        var title_buf: [model.max_title * 4]u8 = undefined;
        const title = deriveTitle(content, &title_buf);
        const key = try notes_store.createNote(lib_id.?, null, title);
        _ = try notes_store.changeNote(key, 1, .{ .save = .{ .title = title, .body_md = content } });
        return .{
            .key = key,
            .library_name = try self.allocator.dupe(u8, lib_name orelse "笔记库"),
        };
    }

    fn loadExisting(self: *ScratchpadStore) !void {
        const info = self.dir.statFile(self.io, state_filename, .{ .follow_symlinks = false }) catch return;
        if (info.kind != .file or info.size > max_state_bytes) return;
        const file = try self.dir.openFile(self.io, state_filename, .{ .allow_directory = false, .follow_symlinks = false });
        defer file.close(self.io);
        var buf: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buf);
        const bytes = try reader.interface.allocRemaining(self.allocator, .limited(max_state_bytes + 1));
        defer self.allocator.free(bytes);
        if (bytes.len > max_state_bytes) return;
        var parsed = try std.json.parseFromSlice(PersistedState, self.allocator, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value.schema_version != schema_version) return;
        if (parsed.value.active_slot < slot_count) self.active_slot = parsed.value.active_slot;
        self.window_mode = std.enums.fromInt(WindowMode, parsed.value.window_mode) orelse .floating;
        if (parsed.value.frame) |f| {
            if (std.math.isFinite(f.x) and std.math.isFinite(f.y) and
                std.math.isFinite(f.w) and std.math.isFinite(f.h) and
                f.w >= 200 and f.h >= 180)
            {
                self.frame = f;
            }
        }
        const count = @min(parsed.value.slots.len, slot_count);
        for (0..count) |i| {
            const src = parsed.value.slots[i];
            if (src.body_md.len <= max_slot_bytes and std.unicode.utf8ValidateSlice(src.body_md)) {
                const copy = try self.allocator.dupe(u8, src.body_md);
                self.allocator.free(self.slots[i].body_md);
                self.slots[i] = .{ .body_md = copy, .updated_at = src.updated_at };
            }
        }
    }

    pub fn applyBackupSlot(self: *ScratchpadStore, slot: u8, markdown: []const u8, updated_at: i64, only_if_empty: bool) !bool {
        const idx = try validateSlot(slot);
        if (markdown.len > max_slot_bytes) return error.SlotTooLarge;
        if (!std.unicode.utf8ValidateSlice(markdown)) return error.InvalidUtf8;
        if (std.mem.trim(u8, markdown, " \t\r\n").len == 0) return false;
        if (only_if_empty and self.hasContent(slot)) return false;
        if (std.mem.eql(u8, self.slots[idx].body_md, markdown)) return false;
        const copy = try self.allocator.dupe(u8, markdown);
        self.allocator.free(self.slots[idx].body_md);
        self.slots[idx].body_md = copy;
        self.slots[idx].updated_at = if (updated_at > 0) updated_at else self.now();
        self.revision +%= 1;
        return true;
    }

    pub fn persist(self: *ScratchpadStore) !void {
        var persisted_slots: [slot_count]PersistedSlot = undefined;
        for (0..slot_count) |i| {
            persisted_slots[i] = .{
                .body_md = self.slots[i].body_md,
                .updated_at = self.slots[i].updated_at,
            };
        }
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, PersistedState{
            .schema_version = schema_version,
            .active_slot = self.active_slot,
            .window_mode = @intFromEnum(self.window_mode),
            .frame = self.frame,
            .slots = &persisted_slots,
        }, .{});
        defer self.allocator.free(encoded);
        if (encoded.len > max_state_bytes) return error.StateTooLarge;
        var atomic = try self.dir.createFileAtomic(self.io, state_filename, .{ .replace = true, .permissions = private_file });
        defer atomic.deinit(self.io);
        var buf: [4096]u8 = undefined;
        var writer = atomic.file.writer(self.io, &buf);
        try writer.interface.writeAll(encoded);
        try writer.interface.flush();
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);
    }
};

fn ensureDir(io: std.Io, parent: Dir, name: []const u8) !Dir {
    parent.createDir(io, name, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const stat = try parent.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .directory) return error.UnsafeScratchpadDirectory;
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    const opened = try dir.stat(io);
    if ((@backingInt(opened.permissions) & 0o7777) != 0o700) {
        try dir.setPermissions(io, private_dir);
    }
    return dir;
}

test "scratchpad store persists slots, mode, frame, clip, clear/undo, and archives safely" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var store = try ScratchpadStore.init(a, io, tmp.dir);
        defer store.deinit();
        try store.updateBody(0, "# 常用命令\nssh root@10.0.0.1");
        try store.setActiveSlot(1);
        const clipped_slot = try store.appendClip("curl -I https://example.com");
        try std.testing.expectEqual(@as(u8, 1), clipped_slot);
        try store.setWindowMode(.desktop_sticky);
        try store.setFrame(.{ .x = 120, .y = 80, .w = 440, .h = 540 });
        try std.testing.expectEqual(@as(u8, 0b00011), store.occupiedMask());
    }

    var reopened = try ScratchpadStore.init(a, io, tmp.dir);
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u8, 1), reopened.active_slot);
    try std.testing.expectEqual(WindowMode.desktop_sticky, reopened.window_mode);
    try std.testing.expectEqual(@as(f64, 440), reopened.frame.?.w);
    try std.testing.expectEqualStrings("# 常用命令\nssh root@10.0.0.1", reopened.body(0));
    try std.testing.expectEqualStrings("curl -I https://example.com", reopened.body(1));

    // Clear and undo restore previous content.
    try reopened.clearSlot(1);
    try std.testing.expect(!reopened.hasContent(1));
    try std.testing.expect(try reopened.undoClear());
    try std.testing.expectEqualStrings("curl -I https://example.com", reopened.body(1));

    // Even when another AI-readable library exists, default archive targets
    // a dedicated AI-isolated "临时归档" library instead of ids[0].
    var notes_store = try Store.init(a, io, tmp.dir);
    defer notes_store.deinit();
    const other_lib = try notes_store.createLibrary("常规笔记");
    var other_loaded = try notes_store.loadLibrary(a, other_lib, .active);
    defer other_loaded.deinit();
    _ = try notes_store.changeLibrary(other_lib, other_loaded.value.revision, .{ .ai_writable = true });
    const archived = try reopened.archiveToLibrary(0, &notes_store, null);
    defer archived.deinit(a);
    try std.testing.expectEqualStrings("临时归档", archived.library_name);
    var lib = try notes_store.loadLibrary(a, archived.key.library_id, .active);
    defer lib.deinit();
    try std.testing.expect(!lib.value.ai_readable);
    try std.testing.expect(!lib.value.ai_writable);
    var note = try notes_store.loadNote(a, archived.key, .active);
    defer note.deinit();
    try std.testing.expectEqualStrings("常用命令", note.value.title);
    try std.testing.expectEqualStrings("# 常用命令\nssh root@10.0.0.1", note.value.body_md);
}
