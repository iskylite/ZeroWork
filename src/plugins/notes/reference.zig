//! A pointer to a whole note, not a permission grant or historical citation.
const std = @import("std");
const model = @import("model.zig");
pub const prefix = "zerowork://note/";
pub const uri_len = prefix.len + 32 + 1 + 32;

pub fn uri(key: model.NoteKey) [uri_len]u8 {
    var out: [uri_len]u8 = undefined;
    _ = std.fmt.bufPrint(&out, prefix ++ "{s}/{s}", .{ std.fmt.bytesToHex(key.library_id.bytes, .lower), std.fmt.bytesToHex(key.note_id.bytes, .lower) }) catch unreachable;
    return out;
}

pub fn parse(raw: []const u8) !model.NoteKey {
    if (raw.len != uri_len or !std.mem.startsWith(u8, raw, prefix) or raw[prefix.len + 32] != '/') return error.InvalidNoteReference;
    return .{ .library_id = model.LibraryId.parse(raw[prefix.len..][0..32]) catch return error.InvalidNoteReference, .note_id = model.NoteId.parse(raw[prefix.len + 33 ..]) catch return error.InvalidNoteReference };
}

pub fn markdown(a: std.mem.Allocator, title: []const u8, key: model.NoteKey) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    for (title) |byte| {
        if (byte == '\\' or byte == '[' or byte == ']') try out.append(a, '\\');
        try out.append(a, if (byte == '\n' or byte == '\r') ' ' else byte);
    }
    try out.appendSlice(a, "](");
    try out.appendSlice(a, &uri(key));
    try out.append(a, ')');
    return out.toOwnedSlice(a);
}

test "whole note reference escapes titles and round trips immutable scoped IDs" {
    const key: model.NoteKey = .{ .library_id = .{ .bytes = @splat(0x11) }, .note_id = .{ .bytes = @splat(0x22) } };
    const result = try markdown(std.testing.allocator, "a]b\\c[", key);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "[a\\]b\\\\c\\[]("));
    try std.testing.expectEqual(key, try parse(&uri(key)));
    try std.testing.expectError(error.InvalidNoteReference, parse("zerowork://note/same-title"));
}
