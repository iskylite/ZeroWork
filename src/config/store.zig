const std = @import("std");
const config = @import("config.zig");
const workspace_layout = @import("workspace_layout.zig");
pub const credentials = @import("credential_store.zig");
pub const plugin_credential_references = @import("plugin_credential_references.zig");
pub const CleanupStatus = plugin_credential_references.CleanupStatus;

/// Paths identify the other owned file in the same credential scope. Legacy
/// callers use config.toml/hosts.toml beside the file being saved. A provider is
/// borrowed only for this operation and may be omitted before plugin bootstrap.
pub const CredentialOptions = struct {
    provider: ?plugin_credential_references.Provider = null,
    config_path: ?[]const u8 = null,
    hosts_path: ?[]const u8 = null,
    expected_config: ?ConfigBaseline = null,
    defer_credentials: bool = false,
};

const ConfigDigest = [std.crypto.hash.sha2.Sha256.digest_length]u8;
pub const ConfigBaseline = struct {
    digest: ?ConfigDigest = null,

    pub fn fromSource(source: ?[]const u8) ConfigBaseline {
        const bytes = source orelse return .{};
        var digest: ConfigDigest = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return .{ .digest = digest };
    }
};

pub const SavedConfig = struct { value: config.Config, cleanup: CleanupStatus, baseline: ConfigBaseline };

pub const max_config_bytes = 256 * 1024;
pub const private_permissions: std.Io.File.Permissions = @fromBackingInt(@intCast(0o600));

/// Writes a complete configuration snapshot and atomically replaces the old file.
/// The temporary and final file are owner read/write only, independent of umask.
pub fn save(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, value: config.Config) !void {
    observeCleanup(try saveWithOptions(io, dir, sub_path, value, .{}));
}

pub fn saveWithOptions(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, value: config.Config, options: CredentialOptions) !CleanupStatus {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    return (try saveWithCredentialRefsWithOptions(io, dir, sub_path, value, arena.allocator(), options)).cleanup;
}

/// Returns the committed provider slice and credential refs in allocator;
/// other configuration fields borrow value. Returned ownership is allocated
/// before the atomic replacement.
pub fn saveWithCredentialRefs(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, value: config.Config, allocator: std.mem.Allocator, expected: ConfigBaseline) !SavedConfig {
    const saved = try saveWithCredentialRefsWithOptions(io, dir, sub_path, value, allocator, .{ .expected_config = expected });
    observeCleanup(saved.cleanup);
    return saved;
}

pub fn saveWithCredentialRefsWithOptions(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, value: config.Config, allocator: std.mem.Allocator, options: CredentialOptions) !SavedConfig {
    try value.validate();
    if (value.ai.extensions.skills.len != 0) {
        var skill_root = try dir.openDir(io, std.fs.path.dirname(sub_path) orelse ".", .{});
        defer skill_root.close(io);
        for (value.ai.extensions.skills) |skill| {
            const content = try @import("../ai/local_skills.zig").read(std.heap.page_allocator, io, skill_root, skill, "SKILL.md");
            std.heap.page_allocator.free(content);
        }
    }
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var disk = value;
    disk.ai.providers = try allocator.dupe(config.AiProvider, value.ai.providers);
    const baseline_source = try readConfigSource(io, dir, a, sub_path);
    if (options.expected_config) |expected| {
        if (!std.meta.eql(expected, ConfigBaseline.fromSource(baseline_source))) return error.ConfigFileConflict;
    }
    const baseline = if (baseline_source) |source| try parseConfig(a, source, null) else null;
    // Preserve unsupported assignments from the exact on-disk revision being
    // replaced, including for direct store callers without a loaded snapshot.
    if (baseline) |old| try disk.cloneUnknownFields(allocator, old.unknown_fields);
    var tx = try credentials.Transaction.init();
    defer tx.deinit();
    for (disk.ai.providers[0..disk.ai.provider_count], 0..) |*provider, index| {
        var old = provider.api_key_ref;
        if (baseline) |old_config| {
            for (old_config.ai.providers[0..old_config.ai.provider_count], 0..) |previous, old_index| {
                if ((provider.name.len != 0 and std.mem.eql(u8, provider.name, previous.name)) or (provider.name.len == 0 and index == old_index)) {
                    old = previous.api_key_ref;
                    break;
                }
            }
        }
        provider.api_key_ref = try tx.stageSetting(io, allocator, provider.api_key, provider.api_key_ref, old);
    }
    disk.ai.extensions = try value.ai.extensions.clone(allocator);
    for (disk.ai.extensions.servers) |*server| inline for (.{ "environment", "headers" }) |key| for (@field(server, key)) |*entry| if (entry.secret) {
        const secret = entry.value;
        entry.secret_ref = try tx.stageSetting(io, allocator, secret, entry.secret_ref, entry.secret_ref);
    };
    var previous = plugin_credential_references.References.init(a);
    defer previous.deinit();
    if (baseline) |old| try addConfigReferences(&previous, old);
    var keep = plugin_credential_references.References.init(a);
    defer keep.deinit();
    try addConfigReferences(&keep, disk);
    const hosts_path = options.hosts_path orelse try siblingPath(a, sub_path, "hosts.toml");
    try addHostFileReferences(io, dir, hosts_path, &keep, options.provider);
    const cleanup = try finishCredentialStaging(&tx, &previous, &keep);
    const encoded_buffer = try std.heap.page_allocator.alloc(u8, max_config_bytes);
    defer std.heap.page_allocator.free(encoded_buffer);
    const encoded = try disk.format(encoded_buffer);

    var atomic_buffer: [16 * 1024]u8 = undefined;
    var atomic = try dir.createFileAtomic(io, sub_path, .{
        .permissions = private_permissions,
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);

    var writer = atomic.file.writer(io, &atomic_buffer);
    try writer.interface.writeAll(encoded);
    try writer.interface.flush();
    try atomic.file.sync(io);
    if (options.expected_config) |expected| {
        const current = try readConfigSource(io, dir, a, sub_path);
        if (!std.meta.eql(expected, ConfigBaseline.fromSource(current))) return error.ConfigFileConflict;
    }
    try atomic.replace(io);
    tx.commit();
    return .{ .value = disk, .cleanup = cleanup, .baseline = ConfigBaseline.fromSource(encoded) };
}

/// Loads and validates one configuration snapshot. The returned config borrows
/// strings from source, which the caller owns and must retain while using it.
pub fn load(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8) !LoadedConfig {
    return loadWithOptions(io, dir, allocator, sub_path, .{});
}

pub fn loadWithOptions(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8, options: CredentialOptions) !LoadedConfig {
    const source = (try readConfigSource(io, dir, allocator, sub_path)) orelse return error.FileNotFound;
    errdefer allocator.free(source);
    var loaded = try decodeConfigWithCredentials(allocator, source, !options.defer_credentials);
    errdefer loaded.arena.deinit();
    if (options.defer_credentials) return loaded;
    for (loaded.value.ai.providers[0..loaded.value.ai.provider_count]) |provider| {
        if (provider.api_key_ref != null or provider.api_key.len == 0) continue;
        var checked = options;
        checked.expected_config = ConfigBaseline.fromSource(source);
        observeCleanup(try saveWithOptions(io, dir, sub_path, loaded.value, checked));
        const migrated = try loadWithOptions(io, dir, allocator, sub_path, options);
        loaded.deinit(allocator);
        return migrated;
    }
    return loaded;
}

pub fn readConfigSource(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8) !?[]u8 {
    return dir.readFileAlloc(io, sub_path, allocator, std.Io.Limit.limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Validate the authoritative configuration and, once, import any missing
/// layout fields from the old sidecar. The original TOML bytes (including
/// comments and credential references) are preserved around the insertion.
pub fn prepareWorkspaceLayout(io: std.Io, dir: std.Io.Dir, config_path: []const u8, config_line: *?usize) !void {
    config_line.* = null;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try readConfigSource(io, dir, a, config_path);
    var details: config.ParseDetails = .{};
    var loaded: ?LoadedConfig = null;
    defer if (loaded) |*value| value.deinit(a);
    if (source) |bytes| {
        loaded = decodeWithDetails(a, bytes, false, &details) catch |err| {
            config_line.* = details.line;
            return err;
        };
    }
    // A fully populated TOML is authoritative, even if an old sidecar remains.
    if (details.layout.complete()) return;
    const saved = (workspace_layout.load(io, dir, config_path) catch |err| {
        std.log.warn("old workspace layout could not be imported: {s}", .{@errorName(err)});
        return;
    }) orelse return;
    const defaults: config.Ui = .{};
    const bytes = source orelse "";
    const insert_at = details.ui_insert_offset orelse bytes.len;
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    const writer = &output.writer;
    try writer.writeAll(bytes[0..insert_at]);
    if (insert_at != 0 and bytes[insert_at - 1] != '\n') try writer.writeByte('\n');
    if (details.ui_insert_offset == null) try writer.writeAll("[ui]\n");
    if (!details.layout.ai_dock_width) try writer.print("ai_dock_width = {d}\n", .{saved.ai_dock_width orelse defaults.ai_dock_width});
    if (!details.layout.ai_dock_preferred) try writer.print("ai_dock_preferred = {}\n", .{saved.ai_dock_preferred});
    if (!details.layout.mascot_anchor_x) try writer.print("mascot_anchor_x = {d}\n", .{saved.mascot_anchor_x orelse defaults.mascot_anchor_x});
    if (!details.layout.mascot_anchor_y) try writer.print("mascot_anchor_y = {d}\n", .{saved.mascot_anchor_y orelse defaults.mascot_anchor_y});
    try writer.writeAll(bytes[insert_at..]);
    if (output.written().len >= max_config_bytes) return error.ConfigTooLarge;
    try replaceLayoutImport(io, dir, a, config_path, source, output.written());
}

fn replaceLayoutImport(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, config_path: []const u8, source: ?[]const u8, updated: []const u8) !void {
    var parent = try dir.openDir(io, std.fs.path.dirname(config_path) orelse ".", .{ .follow_symlinks = false });
    defer parent.close(io);
    const name = std.fs.path.basename(config_path);
    var atomic = try parent.createFileAtomic(io, name, .{ .permissions = private_permissions, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, updated);
    try atomic.file.sync(io);
    const current_file: ?std.Io.File = parent.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (current_file) |file| {
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.nlink != 1) return error.ConfigFileConflict;
        var reader = file.reader(io, &.{});
        const current = try reader.interface.allocRemaining(allocator, .limited(max_config_bytes));
        defer allocator.free(current);
        const expected = source orelse return error.ConfigFileConflict;
        if (!std.mem.eql(u8, current, expected)) return error.ConfigFileConflict;
    } else if (source != null) return error.ConfigFileConflict;
    try atomic.replace(io);
    try workspace_layout.syncParent(parent);
}

test "workspace layout import keeps TOML values comments and credential references" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const tail = "# preserve comment\r\nai_dock_preferred = false; mascot_anchor_y = 0.25 # chosen\r\nfont_size = 17\r\n[[ai.providers]]\r\nid = \"fixture\"\r\napi_key_ref = \"zw1_0000000000000000000000000000000000000000000000000000000000000000\"\r\n";
    const source = "[ui]\r\n" ++ tail;
    const old = "{\"version\":1,\"preferences\":{\"ai_dock_width\":520,\"ai_dock_preferred\":true,\"mascot_anchor_x\":0.3,\"mascot_anchor_y\":0.9}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = workspace_layout.filename, .data = old });
    var line: ?usize = null;
    try prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line);
    const updated = (try readConfigSource(io, tmp.dir, std.testing.allocator, "config.toml")).?;
    defer std.testing.allocator.free(updated);
    try std.testing.expect(std.mem.startsWith(u8, updated, "[ui]\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, updated, tail));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try config.Config.parseWithAllocator(arena.allocator(), updated);
    try std.testing.expectEqual(@as(f32, 520), parsed.ui.ai_dock_width);
    try std.testing.expect(!parsed.ui.ai_dock_preferred);
    try std.testing.expectEqual(@as(f32, 0.3), parsed.ui.mascot_anchor_x);
    try std.testing.expectEqual(@as(f32, 0.25), parsed.ui.mascot_anchor_y);
    try std.testing.expectEqual(@as(u8, 17), parsed.ui.font_size);
    try std.testing.expectEqualStrings("zw1_0000000000000000000000000000000000000000000000000000000000000000", parsed.ai.providers[0].api_key_ref.?);
    var old_buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(old, try tmp.dir.readFile(io, workspace_layout.filename, &old_buffer));
    // A complete TOML is authoritative even if the retained sidecar changes.
    try tmp.dir.writeFile(io, .{ .sub_path = workspace_layout.filename, .data = "invalid old backup" });
    try prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line);
    const again = (try readConfigSource(io, tmp.dir, std.testing.allocator, "config.toml")).?;
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(updated, again);
}

test "workspace layout import persists defaults and startup reports bad TOML lines" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const old = "{\"version\":1,\"preferences\":{\"ai_dock_width\":null,\"ai_dock_preferred\":false,\"mascot_anchor_x\":null,\"mascot_anchor_y\":0.7}}";
    try tmp.dir.writeFile(io, .{ .sub_path = workspace_layout.filename, .data = old });
    var line: ?usize = null;
    try prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line);
    const bytes = (try readConfigSource(io, tmp.dir, std.testing.allocator, "config.toml")).?;
    defer std.testing.allocator.free(bytes);
    const parsed = try config.Config.parse(bytes);
    try std.testing.expectEqual(@import("workspace_layout.zig").default_ai_dock_width, parsed.ui.ai_dock_width);
    try std.testing.expect(!parsed.ui.ai_dock_preferred);
    try std.testing.expectEqual(@as(f32, 1), parsed.ui.mascot_anchor_x);
    try std.testing.expectEqual(@as(f32, 0.7), parsed.ui.mascot_anchor_y);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "ai_dock_preferred = false") != null);
    const invalid = "[ui]\nai_dock_width = 480\nmascot_anchor_y = 2\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = invalid });
    try std.testing.expectError(error.OutOfRange, prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line));
    try std.testing.expectEqual(@as(?usize, 3), line);
    const unchanged = (try readConfigSource(io, tmp.dir, std.testing.allocator, "config.toml")).?;
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings(invalid, unchanged);
}

test "workspace layout import detects conflicts and refuses an oversized configuration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const changed = "[ui]\nfont_size=18\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = changed });
    try std.testing.expectError(error.ConfigFileConflict, replaceLayoutImport(io, tmp.dir, std.testing.allocator, "config.toml", "[ui]\nfont_size=17\n", "replacement"));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(changed, try tmp.dir.readFile(io, "config.toml", &buf));
    const large = try std.testing.allocator.alloc(u8, max_config_bytes - 32);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    large[0] = '#';
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = large });
    const old = "{\"version\":1,\"preferences\":{}}";
    try tmp.dir.writeFile(io, .{ .sub_path = workspace_layout.filename, .data = old });
    var line: ?usize = null;
    try std.testing.expectError(error.ConfigTooLarge, prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line));
    const unchanged = (try readConfigSource(io, tmp.dir, std.testing.allocator, "config.toml")).?;
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings(large, unchanged);
    try std.testing.expectEqualStrings(old, try tmp.dir.readFile(io, workspace_layout.filename, &buf));
}

test "workspace layout import ignores unusable old backups and preserves TOML" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const source = "[ui]\nai_dock_preferred = false\nfont_size = 17\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = source });
    var line: ?usize = null;
    for ([_][]const u8{ "bad json", "{\"version\":2,\"preferences\":{}}" }) |backup| {
        try tmp.dir.writeFile(io, .{ .sub_path = workspace_layout.filename, .data = backup });
        try prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line);
        var buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings(source, try tmp.dir.readFile(io, "config.toml", &buf));
        try std.testing.expectEqualStrings(backup, try tmp.dir.readFile(io, workspace_layout.filename, &buf));
        try std.testing.expectEqual(@as(?usize, null), line);
    }
}

test "unknown configuration fields warn at startup and survive ordinary saves" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const source = "[ui]\nfont_size=17\nfuture_width = 480\n[notify]\nfuture_alert = true\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = source });
    var line: ?usize = null;
    try prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line);
    try std.testing.expectEqual(@as(?usize, null), line);
    var loaded = try loadWithOptions(io, tmp.dir, std.testing.allocator, "config.toml", .{ .defer_credentials = true });
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 17), loaded.value.ui.font_size);
    try std.testing.expectEqual(@as(usize, 2), loaded.value.unknown_fields.len);
    try std.testing.expectEqual(@as(usize, 3), loaded.value.unknown_fields[0].line);
    // A direct save should also retain assignments from the on-disk revision.
    var candidate: config.Config = .{};
    candidate.ui.font_size = 18;
    try save(io, tmp.dir, "config.toml", candidate);
    var reopened = try loadWithOptions(io, tmp.dir, std.testing.allocator, "config.toml", .{ .defer_credentials = true });
    defer reopened.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 18), reopened.value.ui.font_size);
    try std.testing.expectEqual(@as(usize, 2), reopened.value.unknown_fields.len);
    try std.testing.expect(std.mem.indexOf(u8, reopened.source, "future_width = 480") != null);
    try std.testing.expect(std.mem.indexOf(u8, reopened.source, "future_alert = true") != null);
    var refs = plugin_credential_references.References.init(std.testing.allocator);
    defer refs.deinit();
    try addConfigReferences(&refs, reopened.value);
    try std.testing.expectEqual(CleanupStatus.deferred, refs.status);
}

test "startup validation still reports malformed or invalid known fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var line: ?usize = null;
    const bad = "[ui]\nfuture_width = 480\nfont_size = \"wrong\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = bad });
    try std.testing.expectError(error.InvalidValue, prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line));
    try std.testing.expectEqual(@as(?usize, 3), line);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[ui]\nfuture_width\n" });
    try std.testing.expectError(error.InvalidAssignment, prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line));
    try std.testing.expectEqual(@as(?usize, 2), line);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[[ai.providers]]\nid = \"fixture\"\napi_key_ref = \"invalid\"\n" });
    try std.testing.expectError(error.InvalidCredentialReference, prepareWorkspaceLayout(io, tmp.dir, "config.toml", &line));
    try prepareWorkspaceLayout(io, tmp.dir, "missing.toml", &line);
    try std.testing.expectEqual(@as(?usize, null), line);
}

/// Decode owned file bytes without rewriting the file or migrating credentials.
/// On success the returned snapshot owns the bytes; on failure the caller does.
pub fn decodeConfig(allocator: std.mem.Allocator, source: []u8) !LoadedConfig {
    return decodeConfigWithCredentials(allocator, source, true);
}

pub fn decodeConfigWithCredentials(allocator: std.mem.Allocator, source: []u8, resolve: bool) !LoadedConfig {
    return decodeWithDetails(allocator, source, resolve, null);
}

fn parseConfig(allocator: std.mem.Allocator, source: []const u8, details: ?*config.ParseDetails) !config.Config {
    var local: config.ParseDetails = .{};
    const diagnostic = details orelse &local;
    diagnostic.allow_unknown = true;
    return config.Config.parseWithDetails(allocator, source, diagnostic);
}

fn decodeWithDetails(allocator: std.mem.Allocator, source: []u8, resolve: bool, details: ?*config.ParseDetails) !LoadedConfig {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    var value = try parseConfig(arena.allocator(), source, details);
    for (value.ai.providers[0..value.ai.provider_count]) |*provider| {
        if (provider.api_key_ref) |reference| {
            if (!credentials.validReference(reference)) return error.InvalidCredentialReference;
            if (provider.api_key.len != 0) return error.AmbiguousCredential;
            if (resolve) provider.api_key = (try credentials.getIfPresent(arena.allocator(), reference)) orelse "";
        }
    }
    for (value.ai.extensions.servers) |*server| inline for (.{ "environment", "headers" }) |key| for (@field(server, key)) |*entry| if (entry.secret_ref) |reference| {
        if (entry.value.len != 0) return error.AmbiguousCredential;
        if (resolve) entry.value = (try credentials.getIfPresent(arena.allocator(), reference)) orelse "";
    };
    return .{ .source = source, .arena = arena, .value = value };
}

pub const LoadedConfig = struct {
    source: []u8,
    arena: std.heap.ArenaAllocator,
    value: config.Config,

    pub fn deinit(self: *LoadedConfig, allocator: std.mem.Allocator) void {
        for (self.value.ai.extensions.servers) |server| inline for (.{ "environment", "headers" }) |key| for (@field(server, key)) |entry| if (entry.secret) {
            std.crypto.secureZero(u8, @constCast(entry.value));
        };
        self.arena.deinit();
        allocator.free(self.source);
        self.* = undefined;
    }
};

/// Atomically writes the host registry with the same private permissions as config.toml.
pub fn saveHosts(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, registry: config.hosts.Registry) !void {
    observeCleanup(try saveHostsWithOptions(io, dir, sub_path, registry, .{}));
}

pub fn saveHostsWithOptions(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, registry: config.hosts.Registry, options: CredentialOptions) !CleanupStatus {
    return saveHostsWithBaseline(io, dir, sub_path, registry, options, null);
}

fn saveHostsWithBaseline(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, registry: config.hosts.Registry, options: CredentialOptions, expected: ?HostBaseline) !CleanupStatus {
    if (expected) |source| try checkHostsBaseline(io, dir, sub_path, source);
    var staged = try registry.clone(std.heap.page_allocator);
    defer staged.deinit();
    var tx = try credentials.Transaction.init();
    defer tx.deinit();
    var baseline = try readHostBaseline(io, dir, sub_path);
    defer if (baseline) |*old| old.deinit();
    const cleanup = try stageHosts(io, dir, sub_path, &tx, &staged, if (baseline) |*old| old else null, options);
    const encoded = try staged.encode(std.heap.page_allocator);
    defer std.heap.page_allocator.free(encoded);
    if (encoded.len > max_config_bytes) return error.HostRegistryTooLarge;
    const lock = try lockHosts(io, dir, sub_path);
    defer lock.close(io);
    try writeHostsEncoded(io, dir, sub_path, encoded, expected);
    tx.commit();
    return cleanup;
}

const HostBaseline = struct { hash: ?config.hosts.Digest };

/// One advisory lock per file, retained across atomic replacement of the data
/// inode. Participating writers serialize; non-cooperating external edits are
/// detected by exact-byte hashes before staging and immediately before rename.
fn lockHosts(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !std.Io.File {
    if (std.fs.path.dirname(sub_path)) |parent| try dir.createDirPath(io, parent);
    const path = try std.fmt.allocPrint(std.heap.page_allocator, "{s}.lock", .{sub_path});
    defer std.heap.page_allocator.free(path);
    return dir.createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = private_permissions });
}

fn checkHostsBaseline(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, expected: HostBaseline) !void {
    const bytes = dir.readFileAlloc(io, sub_path, std.heap.page_allocator, std.Io.Limit.limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => if (expected.hash == null) return else return error.FileConflict,
        else => return err,
    };
    defer std.heap.page_allocator.free(bytes);
    if (!std.meta.eql(expected.hash, @as(?config.hosts.Digest, config.hosts.digest(bytes)))) return error.FileConflict;
}

fn writeHostsEncoded(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, encoded: []const u8, expected: ?HostBaseline) !void {
    if (expected) |baseline| try checkHostsBaseline(io, dir, sub_path, baseline);
    var atomic_buffer: [16 * 1024]u8 = undefined;
    var atomic = try dir.createFileAtomic(io, sub_path, .{
        .permissions = private_permissions,
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);

    var file_writer = atomic.file.writer(io, &atomic_buffer);
    file_writer.interface.writeAll(encoded) catch |err| return file_writer.err orelse err;
    file_writer.flush() catch |err| return file_writer.err orelse err;
    try atomic.file.sync(io);
    if (expected) |baseline| try checkHostsBaseline(io, dir, sub_path, baseline);
    try atomic.replace(io);
}

/// An owned candidate of the existing Registry, not a second asset store.
/// Mutate `candidate`, then commit against the captured live/file baseline.
/// Failure retains both the draft and live registry; success publishes once.
pub const HostsTransaction = struct {
    candidate: ?config.hosts.Registry,
    baseline_revision: u64,
    baseline_hash: ?config.hosts.Digest,

    pub fn init(allocator: std.mem.Allocator, live: *const config.hosts.Registry) !HostsTransaction {
        return .{ .candidate = try live.clone(allocator), .baseline_revision = live.revision, .baseline_hash = live.source_hash };
    }

    pub fn deinit(self: *HostsTransaction) void {
        if (self.candidate) |*candidate| candidate.deinit();
        self.candidate = null;
    }

    pub fn commit(self: *HostsTransaction, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, live: *config.hosts.Registry) !void {
        observeCleanup(try self.commitWithOptions(io, dir, sub_path, live, .{}));
    }

    pub fn commitWithOptions(self: *HostsTransaction, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, live: *config.hosts.Registry, options: CredentialOptions) !CleanupStatus {
        const candidate = if (self.candidate) |*value| value else return error.TransactionConsumed;
        if (live.revision != self.baseline_revision or !std.meta.eql(live.source_hash, self.baseline_hash)) return error.RevisionConflict;
        var next = try candidate.clone(candidate.arena.child_allocator);
        errdefer next.deinit();
        next.revision = try config.hosts.identity.advance(self.baseline_revision);
        next.needs_migration = false;
        var tx = try credentials.Transaction.init();
        defer tx.deinit();
        const cleanup = try stageHosts(io, dir, sub_path, &tx, &next, live, options);
        const encoded = try next.encode(std.heap.page_allocator);
        defer std.heap.page_allocator.free(encoded);
        if (encoded.len > max_config_bytes) return error.HostRegistryTooLarge;
        next.source_hash = config.hosts.digest(encoded);
        const lock = try lockHosts(io, dir, sub_path);
        defer lock.close(io);
        try writeHostsEncoded(io, dir, sub_path, encoded, .{ .hash = self.baseline_hash });
        // Everything after the successful rename is infallible ownership
        // transfer: a memory allocation cannot leave disk/live half committed.
        tx.commit();
        live.deinit();
        live.* = next;
        candidate.deinit();
        self.candidate = null;
        return cleanup;
    }
};

/// Loads hosts.toml into an owned registry. The source buffer is discarded after parsing.
pub fn loadHosts(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8) !config.hosts.Registry {
    return loadHostsWithOptions(io, dir, allocator, sub_path, .{});
}
pub fn loadHostsWithOptions(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8, options: CredentialOptions) !config.hosts.Registry {
    return loadHostsInternal(io, dir, allocator, sub_path, null, options);
}
/// Import sources are read-only. Persistence happens when the registry is saved.
pub fn loadHostsForImport(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8, skipped_credentials: *usize) !config.hosts.Registry {
    skipped_credentials.* = 0;
    return loadHostsInternal(io, dir, allocator, sub_path, skipped_credentials, .{});
}
fn loadHostsInternal(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8, skipped_credentials: ?*usize, options: CredentialOptions) anyerror!config.hosts.Registry {
    const source = try dir.readFileAlloc(io, sub_path, allocator, std.Io.Limit.limited(max_config_bytes));
    defer allocator.free(source);
    var registry = try config.hosts.Registry.parse(allocator, source);
    errdefer registry.deinit();
    var migrate = false;
    for (registry.hosts) |*host| {
        inline for (.{ .{ "password", "password_ref" }, .{ "key_passphrase", "key_passphrase_ref" }, .{ "totp_secret", "totp_secret_ref" } }) |fields| {
            if (@field(host, fields[1])) |reference| {
                if (@field(host, fields[0]) != null) return error.AmbiguousCredential;
                if (!options.defer_credentials) {
                    @field(host, fields[0]) = try credentials.getIfPresent(registry.arena.allocator(), reference);
                    if (@field(host, fields[0]) == null) if (skipped_credentials) |count| {
                        @field(host, fields[1]) = null;
                        count.* += 1;
                    };
                }
            } else if (@field(host, fields[0]) != null) migrate = true;
        }
        try host.validate();
    }
    if (migrate and skipped_credentials == null and !options.defer_credentials) {
        // Migration must not replace external edits made after this read.
        observeCleanup(try saveHostsWithBaseline(io, dir, sub_path, registry, options, .{ .hash = config.hosts.digest(source) }));
        const migrated = try loadHostsWithOptions(io, dir, allocator, sub_path, options);
        registry.deinit();
        return migrated;
    }
    return registry;
}

fn readHostBaseline(io: std.Io, dir: std.Io.Dir, path: []const u8) !?config.hosts.Registry {
    const source = dir.readFileAlloc(io, path, std.heap.page_allocator, std.Io.Limit.limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer std.heap.page_allocator.free(source);
    return try config.hosts.Registry.parse(std.heap.page_allocator, source);
}
fn stageHosts(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, tx: *credentials.Transaction, next: *config.hosts.Registry, baseline: ?*const config.hosts.Registry, options: CredentialOptions) !CleanupStatus {
    const a = next.arena.allocator();
    for (next.hosts) |*host| {
        var old: ?config.hosts.HostConfig = null;
        if (baseline) |previous| for (previous.hosts) |candidate| {
            if (candidate.connection_id == host.connection_id) {
                old = candidate;
                break;
            }
        };
        inline for (.{ .{ "password", "password_ref" }, .{ "key_passphrase", "key_passphrase_ref" }, .{ "totp_secret", "totp_secret_ref" } }) |fields| {
            const reference = if (old) |value| @field(value, fields[1]) else @field(host, fields[1]);
            try tx.stageHost(io, a, &@field(host, fields[0]), &@field(host, fields[1]), reference);
        }
    }
    var previous = plugin_credential_references.References.init(a);
    defer previous.deinit();
    if (baseline) |old| try previous.addRegistry(old, options.provider);
    var keep = plugin_credential_references.References.init(a);
    defer keep.deinit();
    try keep.addRegistry(next, options.provider);
    const config_path = options.config_path orelse try siblingPath(a, sub_path, "config.toml");
    try addConfigFileReferences(io, dir, config_path, &keep);
    return finishCredentialStaging(tx, &previous, &keep);
}
/// Union of the two owned files' refs, used only after both loads succeed.
pub fn reconcileCredentials(value: config.Config, registry: *const config.hosts.Registry) !void {
    observeCleanup(try reconcileCredentialsWithProvider(value, registry, null));
}

pub fn reconcileCredentialsWithProvider(value: config.Config, registry: *const config.hosts.Registry, provider: ?plugin_credential_references.Provider) !CleanupStatus {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var keep = plugin_credential_references.References.init(arena.allocator());
    defer keep.deinit();
    try addConfigReferences(&keep, value);
    try keep.addRegistry(registry, provider);
    if (keep.status == .complete) try credentials.reconcileScope(keep.items.items);
    return keep.status;
}

/// Bootstrap must call this after filesystem migration and scope initialization,
/// before mounting windows. Unknown payloads defer cleanup while still allowing
/// startup; source-file, credential-access, and migration failures remain errors.
pub fn prepareCredentials(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, config_path: []const u8, hosts_path: []const u8) !void {
    observeCleanup(try prepareCredentialsWithOptions(io, dir, allocator, config_path, hosts_path, .{}));
}

pub fn prepareCredentialsWithOptions(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, config_path: []const u8, hosts_path: []const u8, options: CredentialOptions) !CleanupStatus {
    var paths = options;
    paths.config_path = config_path;
    paths.hosts_path = hosts_path;
    var cleanup: CleanupStatus = .complete;
    var sources_complete = true;
    // Validate both source files before collecting unreferenced crash leftovers.
    // A backend cleanup failure still blocks staging; an unavailable payload
    // enumerator instead preserves the scope until a registry is available.
    {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = dir.readFileAlloc(io, config_path, a, std.Io.Limit.limited(max_config_bytes)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        const raw_config: config.Config = if (source) |text| try parseConfig(a, text, null) else .{};
        const host_source = try readHostBaseline(io, dir, hosts_path);
        sources_complete = source != null and host_source != null;
        var raw_hosts = host_source orelse try config.hosts.Registry.parse(allocator, "");
        defer raw_hosts.deinit();
        // A missing file is not an authoritative empty snapshot. It may have
        // been moved by an uninstaller and can still be restored with its refs.
        cleanup = if (sources_complete) try reconcileCredentialsWithProvider(raw_config, &raw_hosts, paths.provider) else .deferred;
    }
    var loaded: ?LoadedConfig = loadWithOptions(io, dir, allocator, config_path, paths) catch |err| switch (err) {
        error.FileNotFound => blk: {
            sources_complete = false;
            break :blk null;
        },
        else => return err,
    };
    defer if (loaded) |*value| value.deinit(allocator);
    var registry = loadHostsWithOptions(io, dir, allocator, hosts_path, paths) catch |err| switch (err) {
        error.FileNotFound => blk: {
            sources_complete = false;
            break :blk try config.hosts.Registry.parse(allocator, "");
        },
        else => return err,
    };
    defer registry.deinit();
    if (!sources_complete) return .deferred;
    const final_cleanup = try reconcileCredentialsWithProvider(if (loaded) |value| value.value else .{}, &registry, paths.provider);
    return if (cleanup == .deferred or final_cleanup == .deferred) .deferred else .complete;
}

fn observeCleanup(status: CleanupStatus) void {
    if (status == .deferred) std.log.warn("credential cleanup deferred: reference enumeration is incomplete", .{});
}

fn siblingPath(allocator: std.mem.Allocator, path: []const u8, sibling: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ std.fs.path.dirname(path) orelse ".", sibling });
}

fn addConfigReferences(references: *plugin_credential_references.References, value: config.Config) !void {
    // Unsupported assignments may reference credentials understood by a
    // newer build. Preserve them and defer collection until we know the full scope.
    if (value.unknown_fields.len != 0) references.deferCleanup();
    for (value.ai.providers[0..value.ai.provider_count]) |provider| if (provider.api_key_ref) |reference| try references.add(reference);
    for (value.ai.extensions.servers) |server| inline for (.{ "environment", "headers" }) |key| for (@field(server, key)) |entry| if (entry.secret_ref) |reference| try references.add(reference);
    if (value.mcp_server.token_ref) |reference| try references.add(reference);
}

fn addHostFileReferences(io: std.Io, dir: std.Io.Dir, path: []const u8, references: *plugin_credential_references.References, provider: ?plugin_credential_references.Provider) !void {
    var registry = readHostBaseline(io, dir, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            references.deferCleanup();
            return;
        },
    };
    defer if (registry) |*value| value.deinit();
    if (registry) |*value| try references.addRegistry(value, provider);
}

fn addConfigFileReferences(io: std.Io, dir: std.Io.Dir, path: []const u8, references: *plugin_credential_references.References) !void {
    const allocator = references.allocator;
    const source = dir.readFileAlloc(io, path, allocator, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            references.deferCleanup();
            return;
        },
    };
    defer allocator.free(source);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const value = parseConfig(arena.allocator(), source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            references.deferCleanup();
            return;
        },
    };
    try addConfigReferences(references, value);
}

fn finishCredentialStaging(tx: *credentials.Transaction, previous: *const plugin_credential_references.References, keep: *const plugin_credential_references.References) !CleanupStatus {
    if (previous.status == .deferred or keep.status == .deferred) {
        // stage() also queues replaced structured secrets. With an incomplete
        // union, even those may still belong to an opaque plugin payload.
        while (tx.retired.items.len != 0) tx.retain(tx.retired.items[0]);
        return .deferred;
    }
    for (previous.items.items) |reference| if (!keep.contains(reference)) try tx.retire(reference);
    for (keep.items.items) |reference| tx.retain(reference);
    return .complete;
}

test "config persistence is atomic private and round trips" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var expected: config.Config = .{};
    expected.ui.font_size = 16;
    expected.ai.permission_mode = .auto;

    try save(std.testing.io, tmp.dir, "nested/config.toml", expected);

    var file = try tmp.dir.openFile(std.testing.io, "nested/config.toml", .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    var loaded = try load(std.testing.io, tmp.dir, std.testing.allocator, "nested/config.toml");
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 16), loaded.value.ui.font_size);
    try std.testing.expectEqual(config.PermissionMode.auto, loaded.value.ai.permission_mode);
}

test "configuration values larger than four kibibytes persist" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const long_font = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(long_font);
    @memset(long_font, 'x');
    var expected: config.Config = .{};
    expected.ui.font_family = long_font;
    try save(std.testing.io, tmp.dir, "config.toml", expected);

    var loaded = try load(std.testing.io, tmp.dir, std.testing.allocator, "config.toml");
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 8192), loaded.value.ui.font_family.len);
}

test "replacement never leaves stale content or broadens permissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var first: config.Config = .{};
    first.ui.font_family = "a deliberately longer font family name";
    try save(std.testing.io, tmp.dir, "config.toml", first);
    try save(std.testing.io, tmp.dir, "config.toml", .{});

    var loaded = try load(std.testing.io, tmp.dir, std.testing.allocator, "config.toml");
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Monaco", loaded.value.ui.font_family);

    var file = try tmp.dir.openFile(std.testing.io, "config.toml", .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "host registry larger than four kibibytes persists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for (0..64) |index| {
        try source.writer.print("[[hosts]]\nname=\"node-{d}\"\nhost=\"10.0.0.{d}\"\nuser=\"ops\"\nauth={{password=\"secret-{d}\"}}\nstartup_commands=[\"uptime\",\"df -h\"]\n\n", .{ index, index, index });
    }
    try std.testing.expect(source.written().len > 4096);
    var registry = try config.hosts.Registry.parse(std.testing.allocator, source.written());
    defer registry.deinit();
    try saveHosts(std.testing.io, tmp.dir, "hosts.toml", registry);

    var loaded = try loadHosts(std.testing.io, tmp.dir, std.testing.allocator, "hosts.toml");
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 64), loaded.hosts.len);
    try std.testing.expectEqualStrings("node-63", loaded.hosts[63].name);
}

test "host registry persists atomically with private permissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source = "[[hosts]]; name=\"node\"; host=\"10.0.0.8\"; user=\"ops\"; auth={password=\"secret\"}; startup_commands=[\"uptime\"]";
    var registry = try config.hosts.Registry.parse(std.testing.allocator, source);
    defer registry.deinit();
    try saveHosts(std.testing.io, tmp.dir, "nested/hosts.toml", registry);

    var loaded = try loadHosts(std.testing.io, tmp.dir, std.testing.allocator, "nested/hosts.toml");
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.hosts.len);
    try std.testing.expectEqualStrings("secret", loaded.hosts[0].password.?);
    try std.testing.expectEqualStrings("uptime", loaded.hosts[0].startup_commands[0]);

    var file = try tmp.dir.openFile(std.testing.io, "nested/hosts.toml", .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "host migration refuses to overwrite a changed source file" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stale = try config.hosts.Registry.parse(a, "");
    defer stale.deinit();
    const replacement = "# external edit\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "hosts.toml", .data = replacement });
    try std.testing.expectError(error.FileConflict, saveHostsWithBaseline(io, tmp.dir, "hosts.toml", stale, .{}, .{ .hash = config.hosts.digest("") }));
    const actual = try tmp.dir.readFileAlloc(io, "hosts.toml", a, .limited(128));
    defer a.free(actual);
    try std.testing.expectEqualStrings(replacement, actual);
}
