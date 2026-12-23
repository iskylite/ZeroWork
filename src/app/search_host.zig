//! Sidebar search box host extracted from `src/main.zig`.
const std = @import("std");
const ws = @import("../ui/workspace.zig");

pub const SearchHost = struct {
    allocator: std.mem.Allocator,
    workspace: *ws.Workspace,

    pub fn onChange(self: *SearchHost, text: []const u8) void {
        self.workspace.setSearch(text);
    }

    pub fn cleanup(self: *SearchHost) void {
        self.allocator.destroy(self);
    }
};
