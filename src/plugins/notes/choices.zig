//! Metadata-only, local chooser. A selected entry is a pointer, not a grant.
//! The picker owns one arena per invocation; keystrokes filter that snapshot.
const std = @import("std");
const storage = @import("store.zig");
const model = @import("model.zig");

pub const Choice = struct { key: model.NoteKey, title: []const u8, path: []const u8 };

pub fn load(store: *storage.Store, a: std.mem.Allocator) ![]const Choice {
    var items: std.ArrayList(Choice) = .empty;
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
            var parts: [3][]const u8 = .{ lib.value.name, "", "" };
            var len: usize = 1;
            if (note.folder_id) |folder_id| {
                const folder = lib.value.folders[lib.value.folderIndex(folder_id) orelse continue];
                if (folder.parent_id) |parent_id| {
                    parts[len] = lib.value.folders[lib.value.folderIndex(parent_id) orelse continue].name;
                    len += 1;
                }
                parts[len] = folder.name;
                len += 1;
            }
            const path = try std.mem.join(a, " / ", parts[0..len]);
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
