//! Bundled, local content. The host owns window attachment and session identity.
const std = @import("std");
const registry = @import("../../host/plugin_registry.zig");
const session = @import("../../host/session_host.zig");
const contract = @import("../../host/plugin_ui_contract.zig");
const Store = @import("store.zig").Store;
const Documents = @import("document_sessions.zig").Sessions;

pub const id = "notes";
pub const payload = "{}";

pub const Plugin = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    data: std.Io.Dir,
    store: ?Store = null,
    documents: ?Documents = null,
    pending: std.ArrayList(session.Accepted) = .empty,
    reveal_in_finder: ?*const fn ([]const u8) bool = null,

    pub fn deinit(self: *Plugin) void {
        if (self.documents) |*documents| documents.deinit();
        if (self.store) |*store| store.deinit();
        self.pending.deinit(self.allocator);
    }

    pub fn openStore(self: *Plugin) !*Store {
        if (self.store == null) self.store = try Store.init(self.allocator, self.io, self.data);
        return &self.store.?;
    }

    pub fn documentSessions(self: *Plugin) !*Documents {
        const store = try self.openStore();
        if (self.documents == null) self.documents = Documents.init(self.allocator, store);
        return &self.documents.?;
    }

    pub fn manifest(self: *Plugin) registry.PluginManifest {
        return .{
            .id = id,
            .display_name = "我的笔记",
            .order = 25,
            .icons = .{ .settings = "notebook", .protocol = "notes_logo", .tab = "notes_logo" },
            .quick_create = .{ .validate_payload = validate },
            .session_factory = .{ .context = self, .vtable = &factory, .poll = poll },
            .workspace_kind = id,
            .content_renderer = id,
            .integration = .{ .ai = true },
            .ai_context = .{ .identity = "Notes knowledge base", .context = self, .summarize = summarizeAiContext },
            .workspace_chrome = .{ .show_host_sidebar = false },
        };
    }

    pub fn renderer(self: *Plugin) contract.RendererDefinition {
        return .{ .kind = id, .context = self, .mount = mount, .supports_window_transfer = true };
    }

    fn from(raw: *anyopaque) *Plugin {
        return @ptrCast(@alignCast(raw));
    }

    fn summarizeAiContext(raw: ?*anyopaque, handle: @import("../../host/identity.zig").SessionHandle, a: std.mem.Allocator) ![]const u8 {
        const self = from(raw orelse return error.PluginUnavailable);
        const store = if (self.store) |*s| s else return a.dupe(u8, "Notes knowledge base tab. Use host.notes_list / host.notes_search / host.notes_read to browse authorized notes.");
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const libs = store.captureQuery(scratch.allocator(), .{ .access = .assistant, .documents = .none }, null) catch return a.dupe(u8, "Notes knowledge base tab. Use host.notes_list / host.notes_search / host.notes_read to browse authorized notes.");
        var writable: usize = 0;
        for (libs) |entry| {
            if (entry.library.ai_writable) writable += 1;
        }
        const candidate_key = (if (self.documents) |*docs| docs.activeKeyForOwner(handle) else null) orelse store.lastNote();
        if (candidate_key) |key| {
            const active = store.captureQuery(scratch.allocator(), .{
                .access = .assistant,
                .library_ids = &.{key.library_id},
                .documents = .{ .one = key.note_id },
            }, null) catch &.{};
            if (active.len != 0 and active[0].notes.len != 0) {
                const note = active[0].notes[0];
                const lib_writable = active[0].library.ai_readable and active[0].library.ai_writable and !note.read_only;
                return std.fmt.allocPrint(a, "Notes knowledge base tab; ai_readable_libraries={d}, ai_writable_libraries={d}, active_note={{library_id={s}, note_id={s}, title=\"{s}\", revision={d}, ai_writable={}}}. No terminal execution is attached; use host.notes_* tools for authorized notes.", .{
                    libs.len,
                    writable,
                    std.fmt.bytesToHex(note.library_id.bytes, .lower),
                    std.fmt.bytesToHex(note.id.bytes, .lower),
                    note.title,
                    note.revision,
                    lib_writable,
                });
            }
        }
        return std.fmt.allocPrint(a, "Notes knowledge base tab; ai_readable_libraries={d}, ai_writable_libraries={d}. No terminal execution is attached; use host.notes_* tools for authorized notes.", .{ libs.len, writable });
    }

    fn validate(value: []const u8) !void {
        if (!std.mem.eql(u8, value, payload)) return error.InvalidNotesPayload;
    }

    fn create(raw: *anyopaque, request: session.CreateRequest) !void {
        const self = from(raw);
        if (request.purpose != .interactive or request.spec != .plugin) return error.InvalidNotesSession;
        try validate(request.spec.plugin.payload);
        _ = try self.documentSessions();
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

    fn rebindContext(_: *anyopaque, owner: session.SessionHandle, context: @import("../../host/host_context.zig").HostContext) !void {
        try context.requireOwner(owner);
    }

    fn mount(raw: ?*anyopaque, request: contract.ContentMount) !contract.RendererInstance {
        const self = from(raw orelse return error.NotesUnavailable);
        const documents = try self.documentSessions();
        return @import("view.zig").mountWithReveal(request, &self.store.?, documents, self.reveal_in_finder);
    }

    const factory: session.Adapter.VTable = .{
        .create = create,
        .cancel = cancel,
        .close = close,
        .release_stale = stale,
        .rebind_context = rebindContext,
    };
};

test "summarizeAiContext includes active_note only when authorized for assistant" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var plugin: Plugin = .{ .allocator = a, .io = std.testing.io, .data = tmp.dir };
    defer plugin.deinit();
    const store = try plugin.openStore();
    const docs = try plugin.documentSessions();

    const private_lib = try store.createLibrary("私密");
    const private_note = try store.createNote(private_lib, null, "私密笔记");
    const public_lib = try store.createLibrary("公开");
    _ = try store.changeLibrary(public_lib, 1, .{ .ai_readable = true });
    const public_note = try store.createNote(public_lib, null, "部署手册");

    const owner: session.SessionHandle = .{ .session_id = @fromBackingInt(42), .generation = 1 };
    _ = try docs.open(private_note, owner);
    const private_summary = try Plugin.summarizeAiContext(&plugin, owner, a);
    defer a.free(private_summary);
    try std.testing.expect(std.mem.indexOf(u8, private_summary, "active_note=") == null);
    try std.testing.expect(std.mem.indexOf(u8, private_summary, "私密笔记") == null);

    const owner2: session.SessionHandle = .{ .session_id = @fromBackingInt(43), .generation = 1 };
    _ = try docs.open(public_note, owner2);
    const public_summary = try Plugin.summarizeAiContext(&plugin, owner2, a);
    defer a.free(public_summary);
    try std.testing.expect(std.mem.indexOf(u8, public_summary, "active_note=") != null);
    try std.testing.expect(std.mem.indexOf(u8, public_summary, "部署手册") != null);
    try std.testing.expect(std.mem.indexOf(u8, public_summary, "ai_writable=false") != null);
}
