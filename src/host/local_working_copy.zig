//! V0.8.1 §4.2 Local working-copy staging and review-before-commit engine.
//! Materializes approved regular workspace files (single hardlink, no symlinks)
//! into an isolated per-task temp directory, computes candidate diffs, and
//! atomically commits only approved paths whose originals match their baseline.
const std = @import("std");

pub const FileBaseline = struct {
    rel_path: []u8,
    device: u64,
    inode: u64,
    size: u64,
    sha256: [32]u8,

    pub fn deinit(self: FileBaseline, allocator: std.mem.Allocator) void {
        allocator.free(self.rel_path);
    }
};

pub const CandidateKind = enum { created, modified, deleted };

pub const CandidateChange = struct {
    rel_path: []u8,
    kind: CandidateKind,
    before_size: u64,
    after_size: u64,
    staged_bytes: ?[]u8,

    pub fn deinit(self: CandidateChange, allocator: std.mem.Allocator) void {
        allocator.free(self.rel_path);
        if (self.staged_bytes) |bytes| allocator.free(bytes);
    }
};

pub const CommitOutcome = enum { applied, conflict, skipped };

pub const CommitEntry = struct {
    rel_path: []u8,
    outcome: CommitOutcome,

    pub fn deinit(self: CommitEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.rel_path);
    }
};

fn validateRelativePath(rel_path: []const u8) !void {
    if (rel_path.len == 0 or std.fs.path.isAbsolute(rel_path)) return error.WorkspaceScopeDenied;
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return error.WorkspaceScopeDenied;
    var parts = std.mem.splitScalar(u8, rel_path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return error.WorkspaceScopeDenied;
        }
    }
}

const FileMeta = struct {
    device: u64,
    inode: u64,
    size: u64,
    sha256: [32]u8,
    bytes: []u8,
};

fn readRegularNoFollow(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, rel_path: []const u8, require_single_link: bool) !FileMeta {
    try validateRelativePath(rel_path);
    // Walk parent directories with follow_symlinks = false to prevent escaping through symlinked dirs.
    var current_dir: std.Io.Dir = dir;
    var owns_current = false;
    defer if (owns_current) current_dir.close(io);

    var remaining = rel_path;
    while (std.mem.indexOfScalar(u8, remaining, '/')) |slash| {
        const component = remaining[0..slash];
        const next = current_dir.openDir(io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir => return error.WorkspaceScopeDenied,
            else => return err,
        };
        if (owns_current) current_dir.close(io);
        current_dir = next;
        owns_current = true;
        remaining = remaining[slash + 1 ..];
    }

    const file = current_dir.openFile(io, remaining, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.SymLinkLoop => return error.WorkspaceScopeDenied,
        else => return err,
    };
    defer file.close(io);

    var st: std.c.Stat = undefined;
    if (std.c.fstat(file.handle, &st) != 0) return error.WorkspaceScopeDenied;
    if ((st.mode & std.c.S.IFMT) != std.c.S.IFREG) return error.WorkspaceScopeDenied;
    if (require_single_link and st.nlink > 1) return error.WorkspaceScopeDenied;

    const size: usize = @intCast(st.size);
    const bytes = try allocator.alloc(u8, size);
    errdefer allocator.free(bytes);

    var read_total: usize = 0;
    while (read_total < size) {
        const n = std.c.read(file.handle, bytes.ptr + read_total, size - read_total);
        if (n < 0) return error.InputOutput;
        if (n == 0) break;
        read_total += @intCast(n);
    }

    const out_bytes = if (read_total == size) bytes else blk: {
        const shrunk = try allocator.realloc(bytes, read_total);
        break :blk shrunk;
    };

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out_bytes, &digest, .{});

    return .{
        .device = @intCast(st.dev),
        .inode = @intCast(st.ino),
        .size = @intCast(read_total),
        .sha256 = digest,
        .bytes = out_bytes,
    };
}

fn ensureParentDirs(io: std.Io, root: std.Io.Dir, rel_path: []const u8) !void {
    if (std.fs.path.dirname(rel_path)) |parent| {
        try root.createDirPath(io, parent);
    }
}

fn atomicWriteFile(io: std.Io, root: std.Io.Dir, rel_path: []const u8, bytes: []const u8) !void {
    try ensureParentDirs(io, root, rel_path);
    var rand_bytes: [8]u8 = undefined;
    std.c.arc4random_buf(&rand_bytes, rand_bytes.len);
    var hex: [16]u8 = undefined;
    const tmp_name = if (std.fs.path.dirname(rel_path)) |parent| blk: {
        break :blk try std.fmt.allocPrint(std.heap.c_allocator, "{s}/.zerowork-wc-{s}.tmp", .{ parent, std.fmt.bytesToHex(&rand_bytes, .lower) });
    } else try std.fmt.allocPrint(std.heap.c_allocator, ".zerowork-wc-{s}.tmp", .{std.fmt.bytesToHex(&rand_bytes, .lower)});
    _ = &hex;
    defer std.heap.c_allocator.free(tmp_name);

    {
        var tmp_file = try root.createFile(io, tmp_name, .{ .exclusive = true });
        errdefer {
            tmp_file.close(io);
            root.deleteFile(io, tmp_name) catch {};
        }
        try tmp_file.writeStreamingAll(io, bytes);
        tmp_file.close(io);
    }
    errdefer root.deleteFile(io, tmp_name) catch {};
    try root.rename(tmp_name, root, rel_path, io);
}

pub const WorkingCopy = struct {
    allocator: std.mem.Allocator,
    workspace_root: [:0]u8,
    staging_path: []u8,
    workspace_dir: std.Io.Dir,
    staging_dir: std.Io.Dir,
    max_bytes: u64,
    used_bytes: u64 = 0,
    baselines: std.ArrayList(FileBaseline) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, workspace_root: []const u8, max_working_copy_mib: u32) !WorkingCopy {
        const canonical_root = try std.Io.Dir.cwd().realPathFileAlloc(io, workspace_root, allocator);
        errdefer allocator.free(canonical_root);

        var rand_bytes: [12]u8 = undefined;
        std.c.arc4random_buf(&rand_bytes, rand_bytes.len);
        const staging_path = try std.fmt.allocPrint(allocator, "/tmp/zerowork-wc-{s}", .{std.fmt.bytesToHex(&rand_bytes, .lower)});
        errdefer allocator.free(staging_path);

        const workspace_dir = try std.Io.Dir.openDirAbsolute(io, canonical_root, .{ .follow_symlinks = false });
        errdefer workspace_dir.close(io);

        try std.Io.Dir.cwd().createDirPath(io, staging_path);
        const staging_dir = try std.Io.Dir.openDirAbsolute(io, staging_path, .{ .iterate = true });
        errdefer {
            staging_dir.close(io);
            std.Io.Dir.cwd().deleteTree(io, staging_path) catch {};
        }

        return .{
            .allocator = allocator,
            .workspace_root = canonical_root,
            .staging_path = staging_path,
            .workspace_dir = workspace_dir,
            .staging_dir = staging_dir,
            .max_bytes = @as(u64, max_working_copy_mib) * 1024 * 1024,
        };
    }

    pub fn deinit(self: *WorkingCopy, io: std.Io) void {
        for (self.baselines.items) |b| b.deinit(self.allocator);
        self.baselines.deinit(self.allocator);
        self.staging_dir.close(io);
        self.workspace_dir.close(io);
        std.Io.Dir.cwd().deleteTree(io, self.staging_path) catch {};
        self.allocator.free(self.staging_path);
        self.allocator.free(self.workspace_root);
        self.* = undefined;
    }

    fn findBaseline(self: *const WorkingCopy, rel_path: []const u8) ?FileBaseline {
        for (self.baselines.items) |b| {
            if (std.mem.eql(u8, b.rel_path, rel_path)) return b;
        }
        return null;
    }

    pub fn materializeFile(self: *WorkingCopy, io: std.Io, rel_path: []const u8) !void {
        const meta = try readRegularNoFollow(self.allocator, io, self.workspace_dir, rel_path, true);
        defer self.allocator.free(meta.bytes);

        if (meta.size > self.max_bytes -| self.used_bytes) return error.WorkingCopyCapacityExceeded;

        try ensureParentDirs(io, self.staging_dir, rel_path);
        var staged = try self.staging_dir.createFile(io, rel_path, .{ .truncate = true });
        defer staged.close(io);
        try staged.writeStreamingAll(io, meta.bytes);

        if (self.findBaseline(rel_path) == null) {
            const owned_path = try self.allocator.dupe(u8, rel_path);
            errdefer self.allocator.free(owned_path);
            try self.baselines.append(self.allocator, .{
                .rel_path = owned_path,
                .device = meta.device,
                .inode = meta.inode,
                .size = meta.size,
                .sha256 = meta.sha256,
            });
            self.used_bytes += meta.size;
        }
    }

    pub fn diffCandidates(self: *const WorkingCopy, allocator: std.mem.Allocator, io: std.Io) ![]CandidateChange {
        var changes: std.ArrayList(CandidateChange) = .empty;
        errdefer {
            for (changes.items) |c| c.deinit(allocator);
            changes.deinit(allocator);
        }

        // Check recorded baselines for modifications or deletions.
        for (self.baselines.items) |baseline| {
            const current = readRegularNoFollow(allocator, io, self.staging_dir, baseline.rel_path, false) catch |err| switch (err) {
                error.FileNotFound => {
                    try changes.append(allocator, .{
                        .rel_path = try allocator.dupe(u8, baseline.rel_path),
                        .kind = .deleted,
                        .before_size = baseline.size,
                        .after_size = 0,
                        .staged_bytes = null,
                    });
                    continue;
                },
                else => return err,
            };
            if (current.size == baseline.size and std.mem.eql(u8, &current.sha256, &baseline.sha256)) {
                allocator.free(current.bytes);
                continue;
            }
            try changes.append(allocator, .{
                .rel_path = try allocator.dupe(u8, baseline.rel_path),
                .kind = .modified,
                .before_size = baseline.size,
                .after_size = current.size,
                .staged_bytes = current.bytes,
            });
        }

        // Walk staging_dir to discover newly created files not in baselines.
        var walker = try self.staging_dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (self.findBaseline(entry.path) != null) continue;
            const created = try readRegularNoFollow(allocator, io, self.staging_dir, entry.path, false);
            try changes.append(allocator, .{
                .rel_path = try allocator.dupe(u8, entry.path),
                .kind = .created,
                .before_size = 0,
                .after_size = created.size,
                .staged_bytes = created.bytes,
            });
        }

        return changes.toOwnedSlice(allocator);
    }

    fn isApproved(approved: []const []const u8, rel_path: []const u8) bool {
        for (approved) |item| {
            if (std.mem.eql(u8, item, rel_path)) return true;
        }
        return false;
    }

    pub fn commitApproved(self: *const WorkingCopy, allocator: std.mem.Allocator, io: std.Io, approved_rel_paths: []const []const u8) ![]CommitEntry {
        const candidates = try self.diffCandidates(allocator, io);
        defer {
            for (candidates) |c| c.deinit(allocator);
            allocator.free(candidates);
        }

        var entries: std.ArrayList(CommitEntry) = .empty;
        errdefer {
            for (entries.items) |e| e.deinit(allocator);
            entries.deinit(allocator);
        }

        for (candidates) |change| {
            const path_copy = try allocator.dupe(u8, change.rel_path);
            errdefer allocator.free(path_copy);

            if (!isApproved(approved_rel_paths, change.rel_path)) {
                try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .skipped });
                continue;
            }

            switch (change.kind) {
                .created => {
                    // Verify original does not exist before creating.
                    if (self.workspace_dir.access(io, change.rel_path, .{})) |_| {
                        try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .conflict });
                        continue;
                    } else |err| switch (err) {
                        error.FileNotFound => {},
                        else => return err,
                    }
                    try atomicWriteFile(io, self.workspace_dir, change.rel_path, change.staged_bytes.?);
                    try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .applied });
                },
                .modified, .deleted => {
                    const baseline = self.findBaseline(change.rel_path) orelse {
                        try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .conflict });
                        continue;
                    };
                    const current = readRegularNoFollow(allocator, io, self.workspace_dir, change.rel_path, true) catch |err| switch (err) {
                        error.FileNotFound => {
                            try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .conflict });
                            continue;
                        },
                        else => return err,
                    };
                    defer allocator.free(current.bytes);
                    const unchanged = current.device == baseline.device and
                        current.inode == baseline.inode and
                        current.size == baseline.size and
                        std.mem.eql(u8, &current.sha256, &baseline.sha256);
                    if (!unchanged) {
                        try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .conflict });
                        continue;
                    }
                    if (change.kind == .modified) {
                        try atomicWriteFile(io, self.workspace_dir, change.rel_path, change.staged_bytes.?);
                    } else {
                        try self.workspace_dir.deleteFile(io, change.rel_path);
                    }
                    try entries.append(allocator, .{ .rel_path = path_copy, .outcome = .applied });
                },
            }
        }

        return entries.toOwnedSlice(allocator);
    }
};

fn findChange(changes: []const CandidateChange, rel_path: []const u8) ?CandidateChange {
    for (changes) |c| {
        if (std.mem.eql(u8, c.rel_path, rel_path)) return c;
    }
    return null;
}

fn findOutcome(entries: []const CommitEntry, rel_path: []const u8) ?CommitOutcome {
    for (entries) |e| {
        if (std.mem.eql(u8, e.rel_path, rel_path)) return e.outcome;
    }
    return null;
}

test "working copy isolates edits, detects diffs, commits approved, and skips unapproved" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/keep.txt", .data = "original-keep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/sub/edit.txt", .data = "v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/remove.txt", .data = "bye" });
    const root = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(root);

    var wc = try WorkingCopy.init(a, io, root, 16);
    defer wc.deinit(io);
    try wc.materializeFile(io, "keep.txt");
    try wc.materializeFile(io, "sub/edit.txt");
    try wc.materializeFile(io, "remove.txt");

    // Mutate only inside staging dir.
    try wc.staging_dir.writeFile(io, .{ .sub_path = "sub/edit.txt", .data = "v2-staged" });
    try wc.staging_dir.writeFile(io, .{ .sub_path = "new.txt", .data = "created" });
    try wc.staging_dir.deleteFile(io, "remove.txt");

    // Original workspace must remain untouched before commit.
    const orig_edit = try tmp.dir.readFileAlloc(io, "ws/sub/edit.txt", a, .limited(1024));
    defer a.free(orig_edit);
    try std.testing.expectEqualStrings("v1", orig_edit);

    const diffs = try wc.diffCandidates(a, io);
    defer {
        for (diffs) |d| d.deinit(a);
        a.free(diffs);
    }
    try std.testing.expectEqual(@as(usize, 3), diffs.len);
    try std.testing.expectEqual(CandidateKind.modified, findChange(diffs, "sub/edit.txt").?.kind);
    try std.testing.expectEqual(CandidateKind.created, findChange(diffs, "new.txt").?.kind);
    try std.testing.expectEqual(CandidateKind.deleted, findChange(diffs, "remove.txt").?.kind);

    // Approve only edit.txt and new.txt; leave remove.txt unapproved.
    const committed = try wc.commitApproved(a, io, &.{ "sub/edit.txt", "new.txt" });
    defer {
        for (committed) |c| c.deinit(a);
        a.free(committed);
    }
    try std.testing.expectEqual(CommitOutcome.applied, findOutcome(committed, "sub/edit.txt").?);
    try std.testing.expectEqual(CommitOutcome.applied, findOutcome(committed, "new.txt").?);
    try std.testing.expectEqual(CommitOutcome.skipped, findOutcome(committed, "remove.txt").?);

    const after_edit = try tmp.dir.readFileAlloc(io, "ws/sub/edit.txt", a, .limited(1024));
    defer a.free(after_edit);
    try std.testing.expectEqualStrings("v2-staged", after_edit);
    const after_new = try tmp.dir.readFileAlloc(io, "ws/new.txt", a, .limited(1024));
    defer a.free(after_new);
    try std.testing.expectEqualStrings("created", after_new);
    try tmp.dir.access(io, "ws/remove.txt", .{});
}

test "working copy reports conflict when original changes externally and blocks traversal/symlinks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/target.txt", .data = "v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "secret" });
    try tmp.dir.symLink(io, "../outside.txt", "ws/link.txt", .{});
    const root = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(root);

    var wc = try WorkingCopy.init(a, io, root, 16);
    defer wc.deinit(io);
    try std.testing.expectError(error.WorkspaceScopeDenied, wc.materializeFile(io, "../outside.txt"));
    try std.testing.expectError(error.WorkspaceScopeDenied, wc.materializeFile(io, "link.txt"));

    try wc.materializeFile(io, "target.txt");
    try wc.staging_dir.writeFile(io, .{ .sub_path = "target.txt", .data = "agent-v2" });
    // External modification in original workspace before commit.
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/target.txt", .data = "user-v2" });

    const committed = try wc.commitApproved(a, io, &.{"target.txt"});
    defer {
        for (committed) |c| c.deinit(a);
        a.free(committed);
    }
    try std.testing.expectEqual(CommitOutcome.conflict, findOutcome(committed, "target.txt").?);
    const preserved = try tmp.dir.readFileAlloc(io, "ws/target.txt", a, .limited(1024));
    defer a.free(preserved);
    try std.testing.expectEqualStrings("user-v2", preserved);
}
