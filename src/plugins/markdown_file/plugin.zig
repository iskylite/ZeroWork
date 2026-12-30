//! Bundled plugin for in-place editing of external Markdown files on disk.
//! Strictly isolated from managed Notes libraries and AI tools.
const std = @import("std");
const registry = @import("../../host/plugin_registry.zig");
const session = @import("../../host/session_host.zig");
const contract = @import("../../host/plugin_ui_contract.zig");
const notes = @import("../notes/plugin.zig");
const config = @import("config.zig");

pub const id = config.protocol_id;

pub const Plugin = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    notes_plugin: *notes.Plugin,
    pending: std.ArrayList(session.Accepted) = .empty,
    reveal_in_finder: ?*const fn ([]const u8) bool = null,

    pub fn deinit(self: *Plugin) void {
        self.pending.deinit(self.allocator);
    }

    pub fn manifest(self: *Plugin) registry.PluginManifest {
        return .{
            .id = id,
            .display_name = "Markdown 文档",
            .order = 26,
            .icons = .{ .settings = "file_text", .protocol = "markdown_logo", .tab = "markdown_logo" },
            .quick_create = .{ .validate_payload = config.validate },
            .session_factory = .{ .context = self, .vtable = &factory, .poll = poll },
            .workspace_kind = id,
            .content_renderer = id,
            .integration = .{ .ai = false },
            .workspace_chrome = .{ .show_host_sidebar = false },
        };
    }

    pub fn renderer(self: *Plugin) contract.RendererDefinition {
        return .{ .kind = id, .context = self, .mount = mount };
    }

    fn from(raw: *anyopaque) *Plugin {
        return @ptrCast(@alignCast(raw));
    }

    fn create(raw: *anyopaque, request: session.CreateRequest) !void {
        const self = from(raw);
        if (request.purpose != .interactive or request.spec != .plugin) return error.InvalidMarkdownSession;
        try config.validate(request.spec.plugin.payload);
        try self.pending.append(self.allocator, .{ .handle = request.handle, .operation = request.key });
    }

    fn poll(raw: *anyopaque, host: *session.SessionHost) !bool {
        const self = from(raw);
        var changed = false;
        while (self.pending.items.len != 0) {
            const attempt = self.pending.items[0];
            changed = (try host.readyPlugin(attempt.handle, attempt.operation, &.{})) or changed;
            self.remove(attempt.operation);
        }
        return changed;
    }

    fn remove(self: *Plugin, key: session.OperationKey) void {
        for (self.pending.items, 0..) |attempt, index| if (attempt.operation.eql(key)) {
            _ = self.pending.orderedRemove(index);
            return;
        };
    }

    fn cancel(raw: *anyopaque, key: session.OperationKey) session.CloseReceipt {
        from(raw).remove(key);
        return .released;
    }

    fn close(_: *anyopaque, _: session.SessionHandle, _: session.OperationKey) !session.CloseReceipt {
        return .released;
    }

    fn stale(raw: *anyopaque, _: session.SessionHandle, key: session.OperationKey) void {
        from(raw).remove(key);
    }

    fn mount(raw: ?*anyopaque, request: contract.ContentMount) !contract.RendererInstance {
        const self = from(raw orelse return error.MarkdownPluginUnavailable);
        return @import("view.zig").mount(self, request);
    }

    const factory: session.Adapter.VTable = .{
        .create = create,
        .cancel = cancel,
        .close = close,
        .release_stale = stale,
    };
};
