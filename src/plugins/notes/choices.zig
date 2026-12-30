//! Metadata-only, local chooser. A selected entry is a pointer, not a grant.
//! The picker owns one arena per invocation; keystrokes filter that snapshot.
const std = @import("std");
const storage = @import("store.zig");
const model = @import("model.zig");
const local_files = @import("local_files.zig");

pub const Choice = struct { key: model.NoteKey, title: []const u8, path: []const u8 };

pub fn load(store: *storage.Store, a: std.mem.Allocator) ![]const Choice {
    var items: std.ArrayList(Choice) = .empty;
    var local_state = store.loadLocalLibraryState(a) catch null;
    defer if (local_state) |*s| s.deinit();
    if (local_state) |s| {
        if (s.value.ai_readable and s.value.entries.len > 0) {
            var title_buf: [model.max_title * 4]u8 = undefined;
            for (s.value.entries) |entry| {
                const title = try a.dupe(u8, local_files.titleFromPath(entry.path, &title_buf));
                const path = try std.fmt.allocPrint(a, "{s} · {s}", .{ local_files.library_name, entry.path });
                try items.append(a, .{
                    .key = .{ .library_id = local_files.library_id, .note_id = entry.id },
                    .title = title,
                    .path = path,
                });
            }
        }
    }
    const libs = try store.listLibraryIds(a, .active);
    for (libs) |id| {
        const lib = store.loadLibrary(a, id, .active) catch |err| switch (err) {
            error.Unavailable, error.FileNotFound => continue,
            else => return err,
        };
        defer lib.deinit();
        if (!lib.value.ai_readable) continue;
        const notes = try store.listNoteSummaries(a, id, .active);
        for (notes) |note| {
            var parts: [model.max_folder_depth + 1][]const u8 = undefined;
            parts[0] = lib.value.name;
            var depth: usize = 0;
            var cursor = note.folder_id;
            while (cursor) |folder_id| {
                if (1 + depth >= parts.len) break;
                const folder = lib.value.folders[lib.value.folderIndex(folder_id) orelse break];
                parts[1 + depth] = folder.name;
                depth += 1;
                cursor = folder.parent_id;
            }
            std.mem.reverse([]const u8, parts[1 .. 1 + depth]);
            const path = try std.mem.join(a, " / ", parts[0 .. 1 + depth]);
            try items.append(a, .{ .key = .{ .library_id = id, .note_id = note.id }, .title = note.title, .path = path });
        }
    }
    std.mem.sort(Choice, items.items, {}, struct {
        fn less(_: void, x: Choice, y: Choice) bool {
            const title = std.mem.order(u8, x.title, y.title);
            if (title != .eq) return title == .lt;
            const path = std.mem.order(u8, x.path, y.path);
            if (path != .eq) return path == .lt;
            return std.mem.order(u8, &x.key.note_id.bytes, &y.key.note_id.bytes) == .lt;
        }
    }.less);
    for (items.items, 0..) |item, i| {
        if (i == 0 or !std.mem.eql(u8, items.items[i - 1].title, item.title) or !std.mem.eql(u8, items.items[i - 1].path, item.path)) continue;
        // Even same-title notes inside the same folder are distinct.
        var end = i + 1;
        while (end < items.items.len and std.mem.eql(u8, items.items[end].title, item.title) and std.mem.eql(u8, items.items[end].path, item.path)) end += 1;
        for (items.items[i - 1 .. end]) |*duplicate| {
            duplicate.path = try std.fmt.allocPrint(a, "{s} · {s}", .{ duplicate.path, std.fmt.bytesToHex(duplicate.key.note_id.bytes[0..4].*, .lower) });
        }
    }
    return items.toOwnedSlice(a);
}
