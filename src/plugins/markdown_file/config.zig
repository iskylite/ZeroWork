//! Payload codec for external in-place Markdown file tabs.
const std = @import("std");
const launch_intent = @import("../../host/launch_intent.zig");

pub const protocol_id = "markdown_file";

pub const Payload = struct {
    path: []const u8,
};

pub fn encode(allocator: std.mem.Allocator, abs_path: []const u8) ![]u8 {
    try validatePath(abs_path);
    return std.json.Stringify.valueAlloc(allocator, Payload{ .path = abs_path }, .{});
}

pub fn decode(allocator: std.mem.Allocator, raw_payload: []const u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(Payload, allocator, raw_payload, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try validatePath(parsed.value.path);
    return allocator.dupe(u8, parsed.value.path);
}

pub fn validate(raw_payload: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const path = try decode(arena.allocator(), raw_payload);
    _ = path;
}

pub fn validatePath(path: []const u8) !void {
    if (path.len == 0 or path[0] != '/') return error.InvalidMarkdownPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidMarkdownPath;
    if (!launch_intent.isMarkdownExtension(path)) return error.UnsupportedMarkdownExtension;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.PathTraversal;
    }
}

test "markdown_file config encodes, decodes, and rejects unsafe paths" {
    const a = std.testing.allocator;
    const encoded = try encode(a, "/tmp/project/README.md");
    defer a.free(encoded);
    try validate(encoded);
    const decoded = try decode(a, encoded);
    defer a.free(decoded);
    try std.testing.expectEqualStrings("/tmp/project/README.md", decoded);
    try std.testing.expectError(error.InvalidMarkdownPath, validatePath("relative.md"));
    try std.testing.expectError(error.UnsupportedMarkdownExtension, validatePath("/tmp/notes.txt"));
    try std.testing.expectError(error.PathTraversal, validatePath("/tmp/../etc/passwd.md"));
}
