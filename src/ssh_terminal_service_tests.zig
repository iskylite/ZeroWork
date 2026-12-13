const std = @import("std");
const terminal = @import("host/terminal_service.zig");
const Provider = @import("plugins/ssh/terminal_service.zig").Provider;
const Native = @import("ui/session_runtime.zig").SessionRuntime;
const Worker = @import("vt/ssh_worker.zig").SshWorker;
const Thread = @import("vt/ssh_worker_thread.zig").Thread;
const a = std.testing.allocator;
test {
    _ = @import("vt/search_executor.zig");
    _ = @import("proto/ssh/bootstrap.zig");
    _ = @import("ssh_bootstrap_protocol_tests.zig");
    _ = @import("ssh_execution_recording_tests.zig");
}
const owner: @import("host/identity.zig").SessionHandle = .{ .session_id = @fromBackingInt(17) };
const operation: @import("host/operation.zig").OperationKey = .{ .owner = .{ .session = owner }, .operation_id = 1, .attempt_id = 1 };
const Fixture = struct {
    worker: Worker = undefined,
    thread: Thread = undefined,
    native: Native = undefined,
    provider: Provider = undefined,
    fn init(self: *@This()) !void {
        self.worker.allocator = a;
        self.worker.pty_transfer = .{};
        self.worker.execution_mutex = .unlocked;
        self.worker.execution = null;
        self.worker.shell_execution = null;
        self.worker.options = .{ .host = "fixture", .user = "fixture", .auth = .{ .password = "unused" }, .operation_key = operation };
        self.worker.vt = try @import("vt/ghostty_adapter.zig").Adapter.init(a, 4, 80);
        self.worker.text = try @import("vt/text_slot.zig").TextSlot.init(a, 4096);
        self.worker.input = try @import("vt/input_queue.zig").InputQueue.init(a, 256);
        self.worker.replay = try @import("vt/reconnect_replay.zig").Replay.init(a, 8192);
        self.worker.replay.configure(operation, true, true);
        self.worker.reconnect = try @import("vt/reconnect.zig").Machine.init(1, &.{1});
        self.worker.presentation_attached = .init(true);
        self.worker.timeline = try @import("vt/timeline.zig").Timeline.init(a, 64, 65536);
        self.thread = .{ .worker = &self.worker, .thread = undefined, .reconnect_control = .init(operation) };
        self.native.allocator = a;
        self.native.torn_down = false;
        self.native.worker = &self.worker;
        self.native.thread = &self.thread;
        self.provider = Provider.init(&self.native, owner);
    }
    fn deinit(self: *@This()) void {
        self.provider.deinit();
        self.provider.finishSearches();
        self.provider.disposeSearches();
        self.worker.timeline.deinit();
        self.worker.pty_transfer.deinit();
        self.worker.replay.deinit();
        self.worker.input.deinit(a);
        self.worker.text.deinit(a);
        self.worker.vt.destroy();
    }
};
test "terminal timestamp records admitted SSH Return and explicit submission without stamping typing or rejected input" {
    const Clock = struct {
        var now: i64 = 1000;
        fn read() i64 {
            return now;
        }
    };
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.worker.vt.wall_clock_ms = Clock.read;
    const service = f.provider.service();
    _ = try f.worker.vt.feed("$ ");
    var projection = try f.worker.vt.copyProjection(a);
    try std.testing.expectEqual(@as(?i64, null), projection.visible_rows[0].submitted_wallclock_ms);
    projection.deinit(a);
    const mode = f.worker.vt.snapshot().mode_revision;
    _ = try service.write(.{ .input_sequence = 1, .mode_revision = mode, .bytes = "true" });
    projection = try f.worker.vt.copyProjection(a);
    try std.testing.expectEqual(@as(?i64, null), projection.visible_rows[0].submitted_wallclock_ms);
    projection.deinit(a);
    Clock.now = 5000;
    try std.testing.expectError(error.StaleInput, service.writeKey(.{ .input_sequence = 1, .mode_revision = mode, .event = .{ .key = .enter } }));
    projection = try f.worker.vt.copyProjection(a);
    try std.testing.expectEqual(@as(?i64, null), projection.visible_rows[0].submitted_wallclock_ms);
    projection.deinit(a);
    _ = try service.writeKey(.{ .input_sequence = 2, .mode_revision = mode, .event = .{ .key = .enter } });
    projection = try f.worker.vt.copyProjection(a);
    try std.testing.expectEqual(@as(?i64, 1000), projection.visible_rows[0].received_wallclock_ms);
    try std.testing.expectEqual(@as(?i64, 5000), projection.visible_rows[0].submitted_wallclock_ms);
    projection.deinit(a);
    Clock.now = 9000;
    _ = try f.worker.vt.feed("true\r\n$ ");
    _ = try service.write(.{ .input_sequence = 3, .mode_revision = mode, .bytes = "\r", .submission = true });
    projection = try f.worker.vt.copyProjection(a);
    defer projection.deinit(a);
    try std.testing.expectEqual(@as(?i64, 5000), projection.visible_rows[0].submitted_wallclock_ms);
    try std.testing.expectEqual(@as(?i64, 9000), projection.visible_rows[1].submitted_wallclock_ms);
}

test "SSH terminal async search reconnect keeps owner storage stable across generations and drains close" {
    const work = @import("vt/search_task.zig");
    const pool = @import("vt/search_executor.zig");
    const before = work.live_count.load(.acquire);
    {
        var f: Fixture = .{};
        try f.init();
        defer f.deinit();
        var current = owner;
        for (1..5) |generation| {
            const old_service = f.provider.service();
            f.worker.vt.mutex.lock();
            var locked = true;
            defer if (locked) f.worker.vt.mutex.unlock();
            const old_task = try old_service.beginSearch();
            defer old_task.release();
            current.generation = owner.generation + @as(u64, @intCast(generation));
            f.worker.replay.configure(.{ .owner = .{ .session = current }, .operation_id = generation + 1, .attempt_id = 1 }, true, true);
            try std.testing.expectError(error.WorkerBusy, f.provider.rebindOwner(current));
            try std.testing.expect(old_task.cancelled.load(.acquire));
            try std.testing.expect(old_task.owner.eql(old_service.binding.resource_owner.session));
            f.worker.vt.mutex.unlock();
            locked = false;
            var remaining: usize = 10000;
            while (!old_task.done.load(.acquire) and remaining > 0) : (remaining -= 1) {
                var delay: std.c.timespec = .{ .sec = 0, .nsec = 100_000 };
                _ = std.c.nanosleep(&delay, null);
            }
            try std.testing.expect(old_task.done.load(.acquire));
            while (true) {
                f.provider.rebindOwner(current) catch |err| {
                    if (err != error.WorkerBusy) return err;
                    continue;
                };
                break;
            }
            try std.testing.expectError(error.StaleOwner, old_service.beginSearch());
            var next: ?*terminal.SearchTask = null;
            remaining = 10000;
            while (remaining > 0) : (remaining -= 1) {
                next = f.provider.service().beginSearch() catch |err| {
                    if (err != error.WorkerBusy) return err;
                    var delay: std.c.timespec = .{ .sec = 0, .nsec = 100_000 };
                    _ = std.c.nanosleep(&delay, null);
                    continue;
                };
                break;
            }
            const task = next orelse return error.SearchDidNotDrain;
            defer task.release();
            remaining = 10000;
            while (!task.done.load(.acquire) and remaining > 0) : (remaining -= 1) {
                var delay: std.c.timespec = .{ .sec = 0, .nsec = 100_000 };
                _ = std.c.nanosleep(&delay, null);
            }
            try std.testing.expect(task.done.load(.acquire));
            var result = task.take() orelse return error.MissingSearchResult;
            defer result.document.deinit(work.allocator);
            try std.testing.expect(result.owner.eql(current));
        }
    }
    const final = pool.stats();
    try std.testing.expectEqual(before, work.live_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), final.owners);
    try std.testing.expectEqual(@as(usize, 0), final.workers);
    try std.testing.expectEqual(@as(usize, 0), final.queued);
    try std.testing.expectEqual(@as(usize, 0), final.running);
}

test "SSH terminal service uses native graphemes and rejects stale modes owners and geometry" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const service = f.provider.service();
    _ = try f.worker.vt.feed("\x1b[1;3;9;53m界e\u{301}👩‍💻\x1b[0m\x1b[?1h\x1b[?1000h\x1b[?1006h");
    var snapshot = try service.snapshot(a);
    defer snapshot.deinit(a);
    try std.testing.expectEqualStrings("界", snapshot.projection.grapheme(snapshot.projection.cells[0]));
    try std.testing.expect(snapshot.projection.cells[0].attributes & (1 << 8) != 0);
    try std.testing.expect(snapshot.projection.cells[0].attributes & (1 << 5) != 0);
    const mode = snapshot.projection.mode_revision;
    try std.testing.expectError(error.StaleMode, service.writeKey(.{ .input_sequence = 1, .mode_revision = mode - 1, .event = .{ .key = .arrow_up } }));
    _ = try service.writeKey(.{ .input_sequence = 1, .mode_revision = mode, .event = .{ .key = .arrow_up } });
    var bytes: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\x1bOA", f.worker.input.drain(&bytes));
    try std.testing.expectError(error.StaleInput, service.writeKey(.{ .input_sequence = 1, .mode_revision = mode, .event = .{ .key = .enter } }));
    var stale = service;
    stale.binding.binding_generation += 1;
    try std.testing.expectError(error.StaleOwner, stale.snapshot(a));
    try std.testing.expectError(error.StaleGeometry, service.writeMouse(.{ .input_sequence = 2, .mode_revision = mode, .geometry_revision = 2, .event = .{ .action = .press, .button = .right, .x = 10, .y = 10, .screen_width = 640, .screen_height = 80, .cell_width = 8, .cell_height = 20 } }));
    _ = try service.writeMouse(.{ .input_sequence = 2, .mode_revision = mode, .geometry_revision = 1, .event = .{ .action = .press, .button = .right, .x = 10, .y = 10, .screen_width = 640, .screen_height = 80, .cell_width = 8, .cell_height = 20 } });
    try std.testing.expectEqualStrings("\x1b[<2;2;1M", f.worker.input.drain(&bytes));
}
test "SSH terminal Option arrows queue word navigation repeats and preserve keyboard protocols" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const service = f.provider.service();
    var sequence: u64 = 0;
    const Event = terminal.KeyEvent;
    const cases = [_]struct { event: Event, expected: []const u8 }{
        .{ .event = .{ .key = .arrow_left, .modifiers = .{ .alt = true } }, .expected = "\x1bb" },
        .{ .event = .{ .key = .arrow_right, .action = .repeat, .modifiers = .{ .alt = true } }, .expected = "\x1bf" },
        .{ .event = .{ .key = .arrow_left, .action = .release, .modifiers = .{ .alt = true } }, .expected = "" },
        .{ .event = .{ .key = .arrow_left, .composing = true, .modifiers = .{ .alt = true } }, .expected = "" },
        .{ .event = .{ .key = .arrow_left, .modifiers = .{ .alt = true, .shift = true } }, .expected = "\x1b[1;4D" },
        .{ .event = .{ .key = .arrow_right, .modifiers = .{ .alt = true, .control = true } }, .expected = "\x1b[1;7C" },
    };
    var bytes: [256]u8 = undefined;
    for (cases) |case| {
        sequence += 1;
        _ = try service.writeKey(.{ .input_sequence = sequence, .mode_revision = f.worker.vt.snapshot().mode_revision, .event = case.event });
        try std.testing.expectEqualStrings(case.expected, f.worker.input.drain(&bytes));
    }
    for ([_]struct { enable: []const u8, expected: []const u8 }{
        // Flag 1 still uses the legacy-looking arrow sequence: the protocol
        // guard must prevent remapping it even without an event-type suffix.
        .{ .enable = "\x1b[>1u", .expected = "\x1b[1;3D" },
        .{ .enable = "\x1b[>3u", .expected = "\x1b[1;3:1D" },
    }) |protocol| {
        _ = try f.worker.vt.feed(protocol.enable);
        sequence += 1;
        _ = try service.writeKey(.{ .input_sequence = sequence, .mode_revision = f.worker.vt.snapshot().mode_revision, .event = cases[0].event });
        try std.testing.expectEqualStrings(protocol.expected, f.worker.input.drain(&bytes));
        _ = try f.worker.vt.feed("\x1b[<u");
    }
    sequence += 1;
    _ = try service.writeKey(.{ .input_sequence = sequence, .mode_revision = f.worker.vt.snapshot().mode_revision, .event = cases[0].event });
    try std.testing.expectEqualStrings("\x1bb", f.worker.input.drain(&bytes));
}

test "SSH terminal service streams bounded bracketed paste without interleaving or reconnect replay" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const service = f.provider.service();
    _ = try f.worker.vt.feed("\x1b[?2004h");
    const input = try a.alloc(u8, 130000);
    defer a.free(input);
    @memset(input, 'x');
    var paste = try service.preparePaste(a, input);
    defer paste.deinit(a);
    _ = try service.commitPaste(paste, 1, false);
    try std.testing.expectError(error.InputFull, service.write(.{ .input_sequence = 2, .mode_revision = paste.mode_revision, .bytes = "interleave" }));
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(a);
    var bytes: [256]u8 = undefined;
    while (f.provider.pending_paste != null or f.worker.input.pending() != 0) {
        try std.testing.expect(try service.takeWriteReceipt() == null);
        try result.appendSlice(a, f.worker.input.drain(&bytes));
    }
    try std.testing.expectEqualStrings("\x1b[200~", result.items[0..6]);
    try std.testing.expectEqualSlices(u8, input, result.items[6..][0..input.len]);
    try std.testing.expectEqualStrings("\x1b[201~", result.items[6 + input.len ..]);
    var again = try service.preparePaste(a, "two\nlines");
    defer again.deinit(a);
    try std.testing.expectError(error.ConfirmationRequired, service.commitPaste(again, 2, false));
    _ = try service.commitPaste(again, 2, true);
    _ = try f.worker.vt.feed("\x1b[?2004l");
    const receipt = (try service.takeWriteReceipt()).?;
    try std.testing.expectEqual(terminal.WriteFailure.stale_mode, receipt.failure.?);
    try std.testing.expectEqual(@as(usize, 0), f.worker.input.pending());
}

test "SSH terminal paste cleanup preserves composed snapshots during sustained output" {
    const Document = @import("ui/terminal_document.zig").Document;
    const Capture = struct {
        fn settled(f: *Fixture, document: *Document) !terminal.TerminalSnapshot {
            for (0..10000) |_| {
                var snapshot = document.service().snapshot(a) catch |err| {
                    if (err != error.WorkerBusy) return err;
                    var delay: std.c.timespec = .{ .sec = 0, .nsec = 100_000 };
                    _ = std.c.nanosleep(&delay, null);
                    continue;
                };
                if (document.source_complete and document.search_task == null and
                    document.source_cache.?.source_version == f.worker.vt.publishedVersion()) return snapshot;
                snapshot.deinit(a);
                var delay: std.c.timespec = .{ .sec = 0, .nsec = 100_000 };
                _ = std.c.nanosleep(&delay, null);
            }
            return error.DocumentDidNotRefresh;
        }
    };
    for ([_]bool{ false, true }) |stale_mode| {
        var f: Fixture = .{};
        try f.init();
        defer f.deinit();
        const service = f.provider.service();
        var document = Document.init(a, service, owner);
        defer document.deinit();
        // Exercise the history-composition path that needs background captures,
        // rather than a raw viewport snapshot which would hide this regression.
        document.enabled = true;
        _ = try f.worker.vt.feed("fixture> ");
        var initial = try Capture.settled(&f, &document);
        const initial_sequence = initial.output_sequence;
        initial.deinit(a);

        var paste = try service.preparePaste(a, "zip -r archive.zip hdf5");
        defer paste.deinit(a);
        _ = try service.commitPaste(paste, 1, false);
        if (stale_mode) _ = try f.worker.vt.feed("\x1b[?2004h");
        const receipt = try service.takeWriteReceipt();
        if (stale_mode) {
            try std.testing.expectEqual(terminal.WriteFailure.stale_mode, receipt.?.failure.?);
            try std.testing.expectEqual(@as(usize, 0), f.worker.input.pending());
        } else {
            try std.testing.expect(receipt == null);
            var bytes: [256]u8 = undefined;
            try std.testing.expectEqualStrings(paste.text, f.worker.input.drain(&bytes));
        }
        try std.testing.expect(f.provider.pending_paste == null);

        var sequence = initial_sequence;
        for (0..8) |batch| {
            // Each burst exceeds the bounded incremental tail, forcing another
            // full capture after paste cleanup. Advance its budget without a sleep.
            document.full_capture_eligible_at_ns = 0;
            for (0..64) |_| _ = try f.worker.vt.feed("\r\n  adding: hdf5/example.c (deflated 70%)");
            var marker_buffer: [64]u8 = undefined;
            const marker = try std.fmt.bufPrint(&marker_buffer, "zip-output-{d}-done", .{batch});
            _ = try f.worker.vt.feed("\r\n");
            _ = try f.worker.vt.feed(marker);
            var snapshot = try Capture.settled(&f, &document);
            defer snapshot.deinit(a);
            try std.testing.expect(snapshot.output_sequence > sequence);
            try std.testing.expect(std.mem.indexOf(u8, snapshot.projection.graphemes, marker) != null);
            try std.testing.expect(std.mem.indexOf(u8, document.cached.?.text, marker) != null);
            sequence = snapshot.output_sequence;
        }
        try std.testing.expect(document.background_scans >= 9);
        f.provider.deinit();
        try std.testing.expectError(error.SessionClosed, service.beginSearch());
    }
}

test "SSH terminal service retains only ordinary reconnect input and keeps paste out of replay" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const service = f.provider.service();
    const mode = f.worker.vt.snapshot().mode_revision;
    f.worker.replay.disconnected(&f.worker.input);
    f.worker.reconnect.suspect(null);
    _ = try service.write(.{ .input_sequence = 1, .mode_revision = mode, .bytes = "ordinary" });
    try std.testing.expectEqual(@as(usize, 0), f.worker.input.pending());
    try std.testing.expect((try service.status()).writable);
    try std.testing.expectError(error.SessionNotWritable, service.preparePaste(a, "paste"));
    f.worker.replay.ended(&f.worker.input);
    try std.testing.expect(!(try service.status()).writable);
    try std.testing.expectError(error.SessionNotWritable, service.write(.{ .input_sequence = 2, .mode_revision = mode, .bytes = "late" }));
}

test "SSH terminal service uses the selected built-in function key policy" {
    for (@import("vt/terminal_type.zig").builtin) |entry| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.worker.vt.configureTerminalType(entry.name);
        const service = f.provider.service();
        const mode = f.worker.vt.snapshot().mode_revision;
        _ = try service.writeKey(.{ .input_sequence = 1, .mode_revision = mode, .event = .{ .key = .f5 } });
        var bytes: [256]u8 = undefined;
        try std.testing.expectEqualStrings(if (entry.kind == .vt100) "\x1bOt" else "\x1b[15~", f.worker.input.drain(&bytes));
    }
}

test "SSH terminal structured snapshot stays coherent while parser is busy" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.worker.text.enableStructured();
    _ = try f.worker.vt.feed("published");
    _ = try f.worker.text.publishOwnedProjection(try f.worker.vt.copyProjection(std.heap.page_allocator), 1);
    _ = try f.worker.vt.feed("unpublished");
    try std.testing.expect(f.worker.vt.mutex.tryLock());
    defer f.worker.vt.mutex.unlock();
    const service = f.provider.service();
    try std.testing.expectError(error.WorkerBusy, service.status());
    var value = try service.snapshot(a);
    defer value.deinit(a);
    try std.testing.expectEqual(@as(u64, 1), value.output_sequence);
    try std.testing.expectEqualStrings("p", value.projection.grapheme(value.projection.cells[0]));
    try std.testing.expectEqual(@as(usize, 0), value.projection.grapheme(value.projection.cells[9]).len);
}

test "SSH terminal structured resize waits for acknowledged geometry and matching cells" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const service = f.provider.service();
    f.worker.resize_dims = .init(0);
    f.worker.resize_seq = .init(0);
    f.worker.text.enableStructured();
    _ = try f.worker.text.publishOwnedProjection(try f.worker.vt.copyProjection(std.heap.page_allocator), 1);
    try service.resize(.{ .revision = 2, .cols = 100, .rows = 5 });
    try std.testing.expectError(error.WorkerBusy, service.snapshot(a));
    // Surface.refresh acknowledges the pending generation before asking for
    // matching cells. An old grid may remain readable but cannot hold the
    // worker's next geometry/theme publication behind display backpressure.
    try std.testing.expect(!f.worker.text.canPublish());
    _ = f.worker.text.acknowledge(0);
    try std.testing.expect(f.worker.text.canPublish());
    try f.worker.vt.resize(100, 5);
    const status = try service.status();
    try std.testing.expectEqual(@as(u64, 2), status.geometry.revision);
    try std.testing.expectError(error.WorkerBusy, service.snapshot(a));
    // Returning to the old size must not let the old frame acknowledge the
    // successor request before the live VT has actually applied it.
    try service.resize(.{ .revision = 3, .cols = 80, .rows = 4 });
    try std.testing.expectError(error.WorkerBusy, service.snapshot(a));
    try std.testing.expectEqual(@as(u64, 3), f.provider.pending_geometry.?.revision);
    try f.worker.vt.resize(80, 4);
    _ = try service.status();
    _ = try f.worker.text.publishOwnedProjection(try f.worker.vt.copyProjection(std.heap.page_allocator), 1);
    var value = try service.snapshot(a);
    defer value.deinit(a);
    try std.testing.expectEqual(@as(u64, 3), value.geometry_revision);
    try std.testing.expectEqual(@as(u16, 80), value.projection.cols);
    try std.testing.expectEqual(@as(u16, 4), value.projection.rows);
}

test "SSH terminal ended and disconnected presentation publishes theme without transport IO" {
    for ([_]bool{ true, false }) |shell_ended| {
        var f: Fixture = .{};
        try f.init();
        defer f.deinit();
        const service = f.provider.service();
        f.worker.io.feed = .{ .engine = @import("vt/engine.zig").VtEngine.from(@import("vt/ghostty_adapter.zig").Adapter, &f.worker.vt), .text_slot = &f.worker.text };
        f.worker.text.enableStructured();
        // One unconsumed structured frame occupies the display handoff. Cover
        // a theme request deferred behind it; only the paused worker publishes.
        _ = try f.worker.text.publishOwnedProjection(try f.worker.vt.copyProjection(std.heap.page_allocator), 1);
        try std.testing.expect(!f.worker.text.canPublish());
        if (shell_ended) f.thread.reconnect_control.ended(operation, .released, 0) else f.thread.reconnect_control.lost(operation, .released, error.ConnectionClosed);
        try service.setTheme(.{ .revision = 2, .foreground = 0xeeeeeeff, .background = 0x112233ff, .cursor = 0xffffffff, .selection = 0x666666ff, .ansi = @splat(0x777777ff) });
        f.worker.publishPendingPresentation();
        try std.testing.expect(f.worker.io.feed.republish_pending);
        _ = f.worker.text.acknowledge(0);
        f.worker.publishPendingPresentation();
        try std.testing.expect(!f.worker.io.feed.republish_pending);
        var value = try service.snapshot(a);
        defer value.deinit(a);
        try std.testing.expectEqual(@as(u64, 2), value.applied_theme_revision);
        try std.testing.expectEqual(@as(u24, 0x112233), value.projection.colors.background);
    }
}

test "SSH terminal loss settles an unapplied resize before publishing the final theme" {
    for ([_]bool{ true, false }) |shell_ended| {
        var f: Fixture = .{};
        try f.init();
        defer f.deinit();
        const service = f.provider.service();
        f.worker.resize_dims = .init(0);
        f.worker.resize_seq = .init(0);
        f.worker.io.feed = .{ .engine = @import("vt/engine.zig").VtEngine.from(@import("vt/ghostty_adapter.zig").Adapter, &f.worker.vt), .text_slot = &f.worker.text };
        f.worker.text.enableStructured();
        try service.resize(.{ .revision = 2, .cols = 100, .rows = 5 });
        // The transport ends before the worker can apply the requested grid.
        f.worker.presentation_attached.store(false, .release);
        if (shell_ended) f.thread.reconnect_control.ended(operation, .released, 0) else f.thread.reconnect_control.lost(operation, .released, error.ConnectionClosed);
        const status = try service.status();
        try service.setTheme(.{ .revision = 2, .foreground = 0xeeeeeeff, .background = 0x112233ff, .cursor = 0xffffffff, .selection = 0x666666ff, .ansi = @splat(0x777777ff) });
        f.worker.publishPendingPresentation();
        var value = try service.snapshot(a);
        defer value.deinit(a);
        try std.testing.expect(f.provider.pending_geometry == null);
        try std.testing.expectEqual(status.geometry.revision, value.geometry_revision);
        try std.testing.expectEqual(@as(u16, 80), value.projection.cols);
        try std.testing.expectEqual(@as(u16, 4), value.projection.rows);
        try std.testing.expectEqual(@as(u64, 2), value.applied_theme_revision);
    }
}

test "nonblocking terminal reads yield on worker contention and recover unchanged ownership" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var runtime = @import("plugins/ssh/runtime_binding.zig").borrow(&f.native);
    const service = f.provider.service();
    _ = try f.worker.vt.feed("\x1b]133;A\x07");
    const version = f.worker.vt.snapshot().version;
    const sequence = f.worker.vt.semanticSequence();
    try std.testing.expect(sequence > 0);
    try std.testing.expect(f.worker.vt.mutex.tryLock());
    {
        defer f.worker.vt.mutex.unlock();
        try std.testing.expectEqual(version, runtime.sourceVersion());
        try std.testing.expectEqual(sequence, runtime.semanticSequence());
        try std.testing.expectError(error.WorkerBusy, runtime.copyCwd(a));
        try std.testing.expectError(error.WorkerBusy, runtime.copyProjection(a));
        try std.testing.expectError(error.WorkerBusy, service.snapshot(a));
        try std.testing.expectError(error.WorkerBusy, f.provider.source.service().snapshot(a));
    }
    _ = try f.worker.vt.feed("after contention");
    var snapshot = try runtime.copyProjection(a);
    defer snapshot.deinit(a);
    try std.testing.expectEqualStrings("a", snapshot.grapheme(snapshot.cells[0]));
    try std.testing.expect(runtime.sourceVersion() > version);
    try std.testing.expectEqual(snapshot.version, runtime.sourceVersion());
    try std.testing.expect((try runtime.copyCwd(a)) == null);
    var recovered = try service.snapshot(a);
    defer recovered.deinit(a);
    try std.testing.expect(recovered.owner.eql(owner));
}

test "SSH trusted execution fails before input without BootstrapV1 and preserves normal terminal" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const service = f.provider.service();
    const snapshot = try service.executionSnapshot();
    try std.testing.expect(snapshot.owner.eql(owner));
    try std.testing.expect(!snapshot.interactive_execution and snapshot.state == .unavailable);
    try std.testing.expectEqualStrings("IntegrationUnavailable", snapshot.failure.?);
    try std.testing.expectError(error.IntegrationUnavailable, service.executionRequest(.{ .execution_id = .generate(), .task_id = .generate(), .expected_input_epoch = 0, .ownership_revision = 1, .command = "touch never", .command_hash = terminal.execution.digest("touch never") }));
    try std.testing.expectEqual(@as(usize, 0), f.worker.input.pending());
    try std.testing.expectEqual(@as(u64, 0), f.provider.input_sequence);
    var stale = service;
    stale.binding.binding_generation += 1;
    try std.testing.expectError(error.StaleOwner, stale.executionSnapshot());
}

test "SSH recording identity uses exact ordinary recording generation without execution capability" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.worker.native_mutex = .unlocked;
    f.worker.execution_recording = null;
    f.worker.recording_id = @import("host/identity.zig").RecordingId.generate();
    f.worker.recording_generations = .empty;
    defer f.worker.recording_generations.deinit(a);
    try f.worker.recording_generations.append(a, .{ .recording_generation = 4, .session_id = @backingInt(owner.session_id), .session_generation = owner.generation, .initial_cols = 80, .initial_rows = 4, .receive_time_origin = 1, .raw_offset_start = 0, .event_sequence_start = 1 });
    f.worker.recording_generation_failed = false;
    f.worker.io.timeline = &f.worker.timeline;
    f.native.recording_manifest_failure = null;
    const service = f.provider.service();
    const metadata = try service.recordingIdentity();
    try std.testing.expect(metadata.available and metadata.owner.eql(owner));
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(f.worker.recording_id.bytes, .lower), &metadata.recording_id.?);
    try std.testing.expectEqual(@as(u64, 4), metadata.recording_generation);
    try std.testing.expect(f.worker.execution == null);
    try std.testing.expect(f.worker.native_mutex.tryLock());
    try std.testing.expectError(error.WorkerBusy, service.recordingIdentity());
    f.worker.native_mutex.unlock();
    f.worker.recording_generations.items[0].session_generation += 1;
    try std.testing.expectError(error.StaleOwner, service.recordingIdentity());
    f.worker.recording_generations.items[0].session_generation = owner.generation;
    f.worker.io.timeline = null;
    const absent = try service.recordingIdentity();
    try std.testing.expect(!absent.available and absent.recording_id == null);
    try std.testing.expectEqualStrings("RecordingDisabled", absent.failure.?);
    f.native.recording_manifest_failure = "RecordingUnavailable";
    const failed = try service.recordingIdentity();
    try std.testing.expect(!failed.available and failed.recording_id == null);
    try std.testing.expectEqualStrings("RecordingUnavailable", failed.failure.?);
}

test "SSH terminal failed reconnect keeps scrollback selectable and read only" {
    const ui = @import("ui");
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.native.terminal_provider = null;
    defer if (f.native.terminal_provider) |*provider| {
        provider.deinit();
        provider.finishSearches();
        provider.disposeSearches();
    };
    f.worker.replay.configure(operation, false, true);
    f.worker.io.feed = .{ .engine = @import("vt/engine.zig").VtEngine.from(@import("vt/ghostty_adapter.zig").Adapter, &f.worker.vt), .text_slot = &f.worker.text };
    f.worker.text.enableStructured();
    _ = try f.worker.io.feed.feedAndPublish("history\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8", 1);

    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 100);
    var view = try @import("ui/terminal_view.zig").TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var runtime = @import("plugins/ssh/runtime_binding.zig").borrow(&f.native);
    try runtime.mountTerminal(&view, view.root);
    defer view.removeFrameHook(cx);
    // Drive the real presentation manually without the worker's IO polling.
    const hook = view.frame_hook.?;
    cx.removeAfterLayoutHook(hook);
    _ = cx.render();
    _ = try view.consumeWorkerText(cx, &runtime, hook.seen_generation, hook.scratch);
    try std.testing.expect(view.terminal_surface.?.snapshot.?.projection.scrollback.viewport_offset > 0);

    const next: @TypeOf(operation) = .{ .owner = .{ .session = try owner.nextGeneration() }, .operation_id = 2, .attempt_id = 2 };
    f.worker.presentation_attached.store(false, .release);
    f.worker.reconnect.suspect(null);
    f.worker.replay.disconnected(&f.worker.input);
    const control = &f.thread.reconnect_control;
    control.lost(operation, .released, error.ConnectionClosed);
    try control.request(operation, next);
    _ = control.take().?;
    try f.worker.replay.authorize(operation, next);
    f.worker.replay.disconnected(&f.worker.input);
    control.lost(next, .released, error.ConnectFailed);
    _ = try view.consumeWorkerText(cx, &runtime, hook.seen_generation, hook.scratch);
    _ = cx.render();
    const surface = view.terminal_surface.?;
    try std.testing.expect(surface.owner.eql(next.owner.session));
    try std.testing.expectError(error.ReadOnlyTerminal, surface.queueText("no"));
    const bounds = surface.root.globalRect();
    cx.handleScroll(.{ .x = bounds.x + bounds.w / 2, .y = bounds.y + bounds.h / 2, .dx = 0, .dy = 1000 });
    // The first wheel event waits for the provider's asynchronous history capture.
    for (0..1000) |_| {
        _ = try view.consumeWorkerText(cx, &runtime, hook.seen_generation, hook.scratch);
        if (surface.snapshot.?.projection.scrollback.viewport_offset == 0) break;
        var delay: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = std.c.nanosleep(&delay, null);
    }
    _ = cx.render();
    try std.testing.expectEqual(0, surface.snapshot.?.projection.scrollback.viewport_offset);
    const row = surface.rows.items[0].root.globalRect();
    const x = row.x + surface.bodyX();
    cx.handleMouseDownEx(x, row.y + 2, .left, .{});
    cx.handleMouseMoveEx(x + 7 * surface.options.cell_width, row.y + 2, .{});
    const copied = (try view.copySelectionText(a)).?;
    defer a.free(copied);
    try std.testing.expectEqualStrings("history", copied);
}
