//! Submitted composer pointers are identifiers, never ambient access grants.
//! Nothing here reads a store. Only the authorized host.notes_read handler does.
const std = @import("std");
const ref = @import("../plugins/notes/reference.zig");
const model = @import("../plugins/notes/model.zig");
const provider = @import("provider.zig");

pub fn promptBytes(text: []const u8) usize {
    return if (std.mem.indexOf(u8, text, ref.prefix) != null) text.len else 0;
}

pub const Selection = struct {
    keys: [8]model.NoteKey = undefined,
    len: usize = 0,

    pub fn add(self: *Selection, message: provider.Message) !void {
        if (message.origin != .user_or_tool or message.role != .user or message.note_prompt_bytes == 0) return;
        if (message.note_prompt_bytes > message.content.len) return error.InvalidSubmission;
        const text = message.content[0..message.note_prompt_bytes];
        var rest = text;
        while (std.mem.indexOf(u8, rest, ref.prefix)) |start| {
            const candidate = rest[start..];
            rest = candidate[ref.prefix.len..];
            if (!boundaryBefore(text, candidate)) continue;
            if (candidate.len < ref.uri_len) continue;
            if (candidate.len > ref.uri_len and !boundaryAfter(candidate[ref.uri_len..])) continue;
            const key = ref.parse(candidate[0..ref.uri_len]) catch continue;
            rest = candidate[ref.uri_len..];
            for (self.keys[0..self.len]) |prev| {
                if (std.meta.eql(prev, key)) break;
            } else {
                if (self.len == self.keys.len) return error.TooManyNoteReferences;
                self.keys[self.len] = key;
                self.len += 1;
            }
        }
    }

    pub fn args(key: model.NoteKey, a: std.mem.Allocator) ![]const u8 {
        const lib = std.fmt.bytesToHex(key.library_id.bytes, .lower);
        const note = std.fmt.bytesToHex(key.note_id.bytes, .lower);
        return std.json.Stringify.valueAlloc(a, .{ .library_id = @as([]const u8, &lib), .note_id = @as([]const u8, &note), .max_bytes = @as(usize, 4096) }, .{});
    }
};

fn boundaryBefore(text: []const u8, candidate: []const u8) bool {
    const i = @intFromPtr(candidate.ptr) - @intFromPtr(text.ptr);
    if (i == 0) return true;
    const b = text[i - 1];
    return b >= 128 or std.ascii.isWhitespace(b) or std.mem.indexOfScalar(u8, "([<{\"'`", b) != null;
}
fn boundaryAfter(s: []const u8) bool {
    const b = s[0];
    if (std.ascii.isWhitespace(b) or std.mem.indexOfScalar(u8, ")]>}\"'`", b) != null) return true;
    if (std.mem.indexOfScalar(u8, ".,;!", b) != null) return s.len == 1 or std.ascii.isWhitespace(s[1]) or s[1] >= 128;
    return b >= 128;
}

test "only explicit composer pointers resolve, never attachments/history notices; deduplicate and reject extended URLs" {
    const key: model.NoteKey = .{ .library_id = .{ .bytes = @splat(0x11) }, .note_id = .{ .bytes = @splat(0x22) } };
    const url = ref.uri(key);
    const a = std.testing.allocator;
    const text = try std.fmt.allocPrint(a, "参考 [标题]({s}) 和 {s}。", .{ url, url });
    defer a.free(text);
    var found: Selection = .{};
    try found.add(.{ .content = text, .note_prompt_bytes = promptBytes(text) });
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(key, found.keys[0]);
    for ([_][]const u8{ "/extra", "#hash", "?query", "%20", "A" }) |suffix| {
        const extended = try std.mem.concat(a, u8, &.{ &url, suffix });
        defer a.free(extended);
        var rejected: Selection = .{};
        try rejected.add(.{ .content = extended, .note_prompt_bytes = extended.len });
        try std.testing.expectEqual(@as(usize, 0), rejected.len);
    }
    var excluded: Selection = .{};
    try excluded.add(.{ .content = text, .note_prompt_bytes = 3 });
    try excluded.add(.{ .content = text, .note_prompt_bytes = text.len, .origin = .host_context_notice });
    try excluded.add(.{ .content = text, .note_prompt_bytes = text.len, .role = .tool });
    try std.testing.expectEqual(@as(usize, 0), excluded.len);
}
