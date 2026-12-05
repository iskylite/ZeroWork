const std = @import("std");

pub const Location = struct { page: usize, query: []const u8 = "" };
pub const History = struct {
    entries: std.ArrayList(Location) = .empty,
    index: usize = 0,

    pub fn reset(self: *History, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.query);
        self.entries.deinit(allocator);
        self.* = .{};
    }

    pub fn record(self: *History, allocator: std.mem.Allocator, location: Location, refine_search: bool) !void {
        const entries = self.entries.items;
        if (entries.len > 0) {
            const current = entries[self.index];
            if (current.page == location.page and std.mem.eql(u8, current.query, location.query)) return;
            if (refine_search and self.index + 1 == entries.len and current.query.len > 0 and location.query.len > 0) {
                const next = try allocator.dupe(u8, location.query);
                allocator.free(current.query);
                entries[self.index] = .{ .page = location.page, .query = next };
                return;
            }
        }
        const query = try allocator.dupe(u8, location.query);
        errdefer allocator.free(query);
        try self.entries.ensureUnusedCapacity(allocator, 1);
        const next_index = if (entries.len == 0) 0 else self.index + 1;
        for (self.entries.items[next_index..]) |forward| allocator.free(forward.query);
        self.entries.shrinkRetainingCapacity(next_index);
        self.entries.appendAssumeCapacity(.{ .page = location.page, .query = query });
        self.index = next_index;
    }

    pub fn target(self: History, forward: bool) ?usize {
        if (forward) return if (self.index + 1 < self.entries.items.len) self.index + 1 else null;
        return if (self.index > 0) self.index - 1 else null;
    }
};

test "settings history keeps the final search and discards the forward branch after a new destination" {
    const allocator = std.testing.allocator;
    var history: History = .{};
    defer history.reset(allocator);
    try history.record(allocator, .{ .page = 0 }, false);
    try history.record(allocator, .{ .page = 1 }, false);
    try history.record(allocator, .{ .page = 1, .query = "f" }, true);
    try history.record(allocator, .{ .page = 1, .query = "font_smoothing" }, true);
    try std.testing.expectEqual(@as(usize, 3), history.entries.items.len);
    try std.testing.expectEqualStrings("font_smoothing", history.entries.items[2].query);
    history.index = history.target(false).?;
    try std.testing.expectEqual(@as(usize, 1), history.entries.items[history.index].page);
    try std.testing.expectEqual(@as(?usize, 2), history.target(true));
    try history.record(allocator, .{ .page = 10 }, false);
    try std.testing.expectEqual(@as(usize, 10), history.entries.items[2].page);
    try std.testing.expectEqual(@as(?usize, null), history.target(true));
}
