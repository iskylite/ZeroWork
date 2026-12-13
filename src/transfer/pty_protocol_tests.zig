//! Run with zig test -lc src/transfer/pty_protocol_tests.zig
const std = @import("std");
const Session = @import("pty_protocol.zig").Session;
const io = std.testing.io;
const alloc = std.testing.allocator;

extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?*anyopaque, term: ?*const anyopaque, size: ?*const anyopaque) c_int;
const Mode = enum { normal, cancel, corrupt, no_python };

fn drive(session: *Session, dir: std.Io.Dir, mode: Mode) !void {
    var master: c_int = undefined;
    var slave: c_int = undefined;
    if (openpty(&master, &slave, null, null, null) != 0) return error.NoPty;
    const terminal: std.Io.File = .{ .handle = slave, .flags = .{ .nonblocking = false } };
    const client: std.Io.File = .{ .handle = master, .flags = .{ .nonblocking = false } };
    defer terminal.close(io);
    defer client.close(io);
    const shell =
        \\saved=$(/bin/stty -g)
        \\if test "$1" = no_python; then PATH=/nonexistent; fi
        \\IFS= read -r command
        \\eval "$command"
        \\test "$saved" = "$(/bin/stty -g)" || exit 2
    ;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", shell, "test", @tagName(mode) },
        .cwd = .{ .dir = dir },
        .stdin = .{ .file = terminal },
        .stdout = .{ .file = terminal },
        .stderr = .{ .file = terminal },
    });
    defer child.kill(io);
    try std.testing.expect(session.output().len < 1024);
    while (!session.done) {
        if (mode == .cancel and session.transferred != 0) session.cancel();
        if (mode == .corrupt and session.proposed != 0 and session.transferred == 0) {
            const byte = &session.buf.tx[session.tag.len + 1];
            byte.* = if (byte.* == 'A') 'B' else 'A';
        }
        while (session.output().len > 0) {
            const n = @min(session.output().len, 511);
            try client.writeStreamingAll(io, session.output()[0..n]);
            session.sent(n);
        }
        var fds = [_]std.c.pollfd{.{ .fd = master, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&fds, 1, 5000) <= 0) return error.TimedOut;
        var block: [1024]u8 = undefined;
        const n = try client.readStreaming(io, &.{&block});
        for (block[0..n]) |byte| {
            if (session.done) break;
            try std.testing.expectEqual(@as(usize, 1), try session.feed(&.{byte}));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), try session.feed("prompt> "));
    const term = try child.wait(io);
    try std.testing.expect(term == .exited and term.exited == 0);
}

test "ZW1 real PTY binary round trip, literal metacharacters, atomic no-clobber and tty restoration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [79643]u8 = undefined;
    io.random(&data);
    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = &data });
    const source = try tmp.dir.realPathFileAlloc(io, "source", alloc);
    defer alloc.free(source);
    const dest = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(source).?, "output" });
    defer alloc.free(dest);
    const target = "中文 file '$(touch bad)' ;*.bin";
    for ([_]bool{ true, false }) |upload| {
        var s = try Session.init(alloc, io, upload, if (upload) source else dest, target);
        defer s.deinit();
        try drive(&s, tmp.dir, .normal);
        try std.testing.expectEqual(null, s.failure);
        try std.testing.expect(s.ready and s.target.len != 0 and !s.cancelled);
        try std.testing.expectEqual(data.len, s.transferred);
        const check = try tmp.dir.readFileAlloc(io, if (upload) target else "output", alloc, .limited(data.len + 1));
        defer alloc.free(check);
        try std.testing.expectEqualSlices(u8, &data, check);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bad", .{}));
    try std.testing.expectError(error.PathAlreadyExists, Session.init(alloc, io, false, dest, target));
    var second = try Session.init(alloc, io, true, source, target);
    defer second.deinit();
    try drive(&second, tmp.dir, .normal);
    try std.testing.expectEqualStrings("PathAlreadyExists", second.failure.?);
}

test "ZW1 real PTY cancellation, corrupted block, missing Python, zero-length file" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const data: [80000]u8 = @splat(42);
    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = &data });
    const source = try tmp.dir.realPathFileAlloc(io, "source", alloc);
    defer alloc.free(source);
    for ([_]Mode{ .cancel, .corrupt, .no_python }) |mode| {
        var s = try Session.init(alloc, io, true, source, "partial");
        defer s.deinit();
        try drive(&s, tmp.dir, mode);
        switch (mode) {
            .cancel => try std.testing.expect(s.cancelled and s.failure == null),
            .corrupt => try std.testing.expectEqualStrings("ChecksumMismatch", s.failure.?),
            .no_python => try std.testing.expectEqualStrings("PythonUnavailable", s.failure.?),
            else => unreachable,
        }
        var it = tmp.dir.iterate();
        while (try it.next(io)) |entry| try std.testing.expectEqualStrings("source", entry.name);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = "short" });
    var last = try Session.init(alloc, io, true, source, "late-cancel");
    defer last.deinit();
    try drive(&last, tmp.dir, .cancel);
    try std.testing.expect(last.cancelled and last.failure == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "late-cancel", .{}));

    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = "" });
    var empty = try Session.init(alloc, io, true, source, "empty");
    defer empty.deinit();
    try drive(&empty, tmp.dir, .normal);
    try std.testing.expectEqual(null, empty.failure);
    try std.testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile(io, "empty", .{})).size);
}

test "ZW1 failed and cancelled downloads leave no staging file, concurrent destination survives" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const data: [80000]u8 = @splat(17);
    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = &data });
    const source = try tmp.dir.realPathFileAlloc(io, "source", alloc);
    defer alloc.free(source);
    const dest = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(source).?, "download" });
    defer alloc.free(dest);
    {
        var missing = try Session.init(alloc, io, false, dest, "missing");
        defer missing.deinit();
        try drive(&missing, tmp.dir, .normal);
        try std.testing.expectEqualStrings("FileNotFound", missing.failure.?);
    }
    {
        var cancel = try Session.init(alloc, io, false, dest, "source");
        defer cancel.deinit();
        try drive(&cancel, tmp.dir, .cancel);
        try std.testing.expect(cancel.cancelled);
    }
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try std.testing.expectEqualStrings("source", entry.name);
    var race = try Session.init(alloc, io, false, dest, "source");
    defer race.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "download", .data = "original" });
    try drive(&race, tmp.dir, .normal);
    try std.testing.expectEqualStrings("PathAlreadyExists", race.failure.?);
    const content = try tmp.dir.readFileAlloc(io, "download", alloc, .limited(16));
    defer alloc.free(content);
    try std.testing.expectEqualStrings("original", content);
}

test "ZW1 duplicate and stale frame markers cannot release a file payload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = "secret" });
    const path = try tmp.dir.realPathFileAlloc(io, "source", alloc);
    defer alloc.free(path);
    var s = try Session.init(alloc, io, true, path, "remote");
    defer s.deinit();
    s.sent(s.output().len);
    const stale = "terminal noise\x1eZW100000000000000000000000000000000:B\r\n";
    try std.testing.expectEqual(stale.len, try s.feed(stale));
    try std.testing.expect(!s.ready and s.output().len == 0);
    const marker = "\x1e".* ++ s.tag ++ "B\n".*;
    try std.testing.expectEqual(marker.len, try s.feed(&marker));
    try std.testing.expect(s.ready);
    try std.testing.expectError(error.ProtocolError, s.feed(&marker));
}
