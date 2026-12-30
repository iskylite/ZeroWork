//! MCP schemas use a full JSON Schema validator, separate from the compact
//! schema subset used to register the host's own static tools.
const std = @import("std");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;
extern fn zw_mcp_schema_create([*:0]const u8) ?*anyopaque;
extern fn zw_mcp_schema_close(*anyopaque) void;
extern fn zw_mcp_schema_validate(*anyopaque, [*:0]const u8, ?[*:0]const u8) c_int;

var pool_mutex: UnfairMutex = .unlocked;
var pool: [2]?*anyopaque = .{ null, null };
var pool_len: usize = 0;

fn acquireContext() ?*anyopaque {
    pool_mutex.lock();
    if (pool_len > 0) {
        pool_len -= 1;
        const ctx = pool[pool_len];
        pool[pool_len] = null;
        pool_mutex.unlock();
        return ctx;
    }
    pool_mutex.unlock();
    return zw_mcp_schema_create(@embedFile("vendor/mcp_schema.js"));
}

fn releaseContext(ctx: *anyopaque) void {
    pool_mutex.lock();
    if (pool_len < pool.len) {
        pool[pool_len] = ctx;
        pool_len += 1;
        pool_mutex.unlock();
        return;
    }
    pool_mutex.unlock();
    zw_mcp_schema_close(ctx);
}

pub const Validator = struct {
    context: ?*anyopaque = null,
    pub fn deinit(self: *Validator) void {
        if (self.context) |ctx| releaseContext(ctx);
        self.context = null;
    }
    pub fn validate(self: *Validator, a: std.mem.Allocator, schema: []const u8, instance: ?std.json.Value) !void {
        if (!std.unicode.utf8ValidateSlice(schema) or std.mem.indexOfScalar(u8, schema, 0) != null) return error.InvalidMcpSchema;
        if (self.context == null) self.context = acquireContext() orelse return error.McpSchemaValidatorUnavailable;
        const schema_z = try a.dupeSentinel(u8, schema, 0);
        defer a.free(schema_z);
        var instance_buf: std.ArrayList(u8) = .empty;
        defer instance_buf.deinit(a);
        var instance_z: ?[:0]u8 = null;
        if (instance) |value| {
            var writer: std.Io.Writer.Allocating = .init(a);
            defer writer.deinit();
            try std.json.Stringify.value(value, .{}, &writer.writer);
            try writer.writer.writeByte(0);
            const slice = try writer.toOwnedSlice();
            instance_buf = std.ArrayList(u8).fromOwnedSlice(slice);
            instance_z = instance_buf.items[0 .. instance_buf.items.len - 1 :0];
        }
        switch (zw_mcp_schema_validate(self.context.?, schema_z, if (instance_z) |bytes| bytes.ptr else null)) {
            1 => {},
            0 => return error.InvalidToolArguments,
            else => {
                // Discard the JSContext on runtime exception/timeout rather than returning
                // potentially dirty Ajv state back to the shared pool.
                if (self.context) |ctx| zw_mcp_schema_close(ctx);
                self.context = null;
                return error.InvalidMcpSchema;
            },
        }
    }
};
