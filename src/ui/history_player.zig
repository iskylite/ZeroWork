//! On-demand Ghostty VT replay backed by a compact raw event log.
//! Implements read-only `terminal.Service` so both archived sessions and live
//! `@log` views render through the full `TerminalSurface` pipeline without
//! eager per-event search snapshots or flattened duplicate row lists.
const std = @import("std");
const Adapter = @import("../vt/ghostty_adapter.zig").Adapter;
const TextSlot = @import("../vt/text_slot.zig").TextSlot;
const vt = @import("../vt/snapshot.zig");
const vt_timeline = @import("../vt/timeline.zig");
const recording_manifest = @import("../vt/recording_manifest.zig");
const terminal = @import("../host/terminal_service.zig");
const session = @import("../host/session_host.zig");
const identity = @import("../host/identity.zig");
const terminal_document = @import("terminal_document.zig");

pub const default_limit: usize = 128 * 1024 * 1024;

pub const EventKind = enum(u8) { output, resize, application };

pub const Event = struct {
    time_ms: i64,
    wall_clock_ms: ?i64 = null,
    kind: EventKind,
    cols: u16 = 0,
    rows: u16 = 0,
    payload_start: usize = 0,
    payload_len: usize = 0,
    generation: u64 = 1,
    reset_before: bool = false,
};

pub const Player = struct {
    allocator: std.mem.Allocator,
    owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 },
    initial_cols: u16,
    initial_rows: u16,
    frame_time_mode: bool,
    has_manifest: bool,
    has_application_events: bool = false,
    limit: usize = default_limit,
    payloads: []u8,
    events: []Event,
    commands: std.ArrayList(vt.Command) = .empty,
    command_events: std.ArrayList(usize) = .empty,
    command_generations: std.ArrayList(u64) = .empty,
    command_has_location: std.ArrayList(bool) = .empty,
    command_index: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    command_bytes: usize = 0,
    adapter: Adapter,
    current_event: usize = 0,
    text_slot: TextSlot,
    geometry_revision: u64 = 1,
    applied_theme: ?terminal.Theme = null,
    applied_theme_revision: u64 = 0,

    pub fn initFromCast(
        allocator: std.mem.Allocator,
        cast: []const u8,
        cancel: ?*const std.atomic.Value(bool),
        metadata: ?recording_manifest.Manifest,
    ) !*Player {
        var lines = std.mem.splitScalar(u8, cast, '\n');
        const header = try std.json.parseFromSlice(std.json.Value, allocator, lines.next() orelse return error.InvalidCast, .{});
        defer header.deinit();
        if (header.value != .object) return error.InvalidCast;
        const version = header.value.object.get("version") orelse return error.InvalidCast;
        const initial_cols = try parseDimension(header.value.object.get("width") orelse return error.InvalidCast);
        const initial_rows = try parseDimension(header.value.object.get("height") orelse return error.InvalidCast);
        if (version != .integer or version.integer != 2) return error.InvalidCast;
        if (header.value.object.get("zerowork")) |header_metadata| {
            if (header_metadata != .object) return error.InvalidCast;
            if (header_metadata.object.get("replay_baseline")) |baseline| {
                if (baseline != .string) return error.InvalidCast;
                if (std.mem.eql(u8, baseline.string, "unavailable")) return error.RecordingBaselineUnavailable;
                return error.UnsupportedRecordingBaseline;
            }
        }

        var payloads: std.ArrayList(u8) = .empty;
        errdefer payloads.deinit(allocator);
        var events: std.ArrayList(Event) = .empty;
        errdefer events.deinit(allocator);

        var previous_ms: i64 = 0;
        var cast_line: u64 = 0;
        var generation: u64 = 1;
        var generation_index: usize = 0;
        var has_application_events = false;

        while (lines.next()) |line| {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            if (std.mem.trim(u8, line, " \r\t").len == 0) continue;
            cast_line += 1;
            const previous_generation = generation;
            if (metadata) |manifest| {
                var sequence: u64 = 0;
                for (manifest.events) |ev| if (ev.cast_line == cast_line) {
                    sequence = ev.sequence;
                    break;
                };
                const generations = manifest.recording.generations;
                while (generation_index + 1 < generations.len and sequence >= generations[generation_index + 1].event_sequence_start) {
                    generation_index += 1;
                    generation = generations[generation_index].recording_generation;
                }
            }
            const reset_before = generation != previous_generation;

            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            if (parsed.value != .array or parsed.value.array.items.len != 3) return error.InvalidCast;
            const items = parsed.value.array.items;
            const seconds: f64 = switch (items[0]) {
                .integer => |v| @floatFromInt(v),
                .float => |v| v,
                else => return error.InvalidCast,
            };
            if (!std.math.isFinite(seconds) or seconds < 0 or seconds > 1e12) return error.InvalidCast;
            const ms: i64 = @intFromFloat(seconds * 1000);
            if (ms < previous_ms) return error.InvalidCast;
            previous_ms = ms;
            if (items[1] != .string or items[2] != .string) return error.InvalidCast;

            if (std.mem.eql(u8, items[1].string, "r")) {
                const dims = try parseResize(items[2].string);
                if (payloads.items.len + (events.items.len + 1) * @sizeOf(Event) > default_limit) return error.HistoryRecordingTooLarge;
                try events.append(allocator, .{
                    .time_ms = ms,
                    .wall_clock_ms = null,
                    .kind = .resize,
                    .cols = dims.cols,
                    .rows = dims.rows,
                    .generation = generation,
                    .reset_before = reset_before,
                });
            } else if (std.mem.eql(u8, items[1].string, "o")) {
                const bytes = items[2].string;
                if (payloads.items.len + bytes.len + (events.items.len + 1) * @sizeOf(Event) > default_limit) return error.HistoryRecordingTooLarge;
                const start = payloads.items.len;
                try payloads.appendSlice(allocator, bytes);
                try events.append(allocator, .{
                    .time_ms = ms,
                    .wall_clock_ms = null,
                    .kind = .output,
                    .payload_start = start,
                    .payload_len = bytes.len,
                    .generation = generation,
                    .reset_before = reset_before,
                });
            } else if (std.mem.eql(u8, items[1].string, "a")) {
                const json = items[2].string;
                const record = try std.json.parseFromSlice(terminal.ApplicationRecord, allocator, json, .{});
                record.deinit();
                if (payloads.items.len + json.len + (events.items.len + 1) * @sizeOf(Event) > default_limit) return error.HistoryRecordingTooLarge;
                const start = payloads.items.len;
                try payloads.appendSlice(allocator, json);
                has_application_events = true;
                try events.append(allocator, .{
                    .time_ms = ms,
                    .wall_clock_ms = null,
                    .kind = .application,
                    .payload_start = start,
                    .payload_len = json.len,
                    .generation = generation,
                    .reset_before = reset_before,
                });
            } else {
                continue;
            }
        }
        if (events.items.len == 0) return error.EmptyRecording;

        const owned_payloads = try payloads.toOwnedSlice(allocator);
        errdefer allocator.free(owned_payloads);
        const owned_events = try events.toOwnedSlice(allocator);
        errdefer allocator.free(owned_events);

        const self = try createBase(allocator, initial_cols, initial_rows, true, metadata != null, has_application_events, owned_payloads, owned_events);
        errdefer self.destroy();
        try self.indexEvents(metadata, null, cancel);
        return self;
    }

    pub fn initFromTimeline(
        allocator: std.mem.Allocator,
        timeline: *const vt_timeline.Timeline,
        initial_cols: u16,
        initial_rows: u16,
    ) !*Player {
        if (timeline.evicted_events > 0) return error.RecordingBaselineUnavailable;
        if (initial_cols == 0 or initial_rows == 0 or initial_cols > 1000 or initial_rows > 1000) return error.InvalidGeometry;

        var payloads: std.ArrayList(u8) = .empty;
        errdefer payloads.deinit(allocator);
        var events: std.ArrayList(Event) = .empty;
        errdefer events.deinit(allocator);
        var has_application_events = false;

        for (timeline.eventSlice()) |ev| {
            switch (ev.kind) {
                .boundary => continue,
                .output => {
                    if (payloads.items.len + ev.payload.len + (events.items.len + 1) * @sizeOf(Event) > default_limit) return error.HistoryRecordingTooLarge;
                    const start = payloads.items.len;
                    try payloads.appendSlice(allocator, ev.payload);
                    try events.append(allocator, .{
                        .time_ms = ev.timestamp_ms,
                        .wall_clock_ms = if (ev.timestamp_ms > 0) ev.timestamp_ms else null,
                        .kind = .output,
                        .payload_start = start,
                        .payload_len = ev.payload.len,
                    });
                },
                .resize => {
                    const dims = try parseResize(ev.payload);
                    if (payloads.items.len + (events.items.len + 1) * @sizeOf(Event) > default_limit) return error.HistoryRecordingTooLarge;
                    try events.append(allocator, .{
                        .time_ms = ev.timestamp_ms,
                        .wall_clock_ms = if (ev.timestamp_ms > 0) ev.timestamp_ms else null,
                        .kind = .resize,
                        .cols = dims.cols,
                        .rows = dims.rows,
                    });
                },
                .application => {
                    if (payloads.items.len + ev.payload.len + (events.items.len + 1) * @sizeOf(Event) > default_limit) return error.HistoryRecordingTooLarge;
                    const start = payloads.items.len;
                    try payloads.appendSlice(allocator, ev.payload);
                    has_application_events = true;
                    try events.append(allocator, .{
                        .time_ms = ev.timestamp_ms,
                        .wall_clock_ms = if (ev.timestamp_ms > 0) ev.timestamp_ms else null,
                        .kind = .application,
                        .payload_start = start,
                        .payload_len = ev.payload.len,
                    });
                },
            }
        }
        if (events.items.len == 0) return error.EmptyRecording;

        const owned_payloads = try payloads.toOwnedSlice(allocator);
        errdefer allocator.free(owned_payloads);
        const owned_events = try events.toOwnedSlice(allocator);
        errdefer allocator.free(owned_events);

        const self = try createBase(allocator, initial_cols, initial_rows, false, true, has_application_events, owned_payloads, owned_events);
        errdefer self.destroy();
        try self.indexEvents(null, timeline.command_history.items, null);
        return self;
    }

    fn createBase(
        allocator: std.mem.Allocator,
        initial_cols: u16,
        initial_rows: u16,
        frame_time_mode: bool,
        has_manifest: bool,
        has_application_events: bool,
        payloads: []u8,
        events: []Event,
    ) !*Player {
        const self = try allocator.create(Player);
        errdefer allocator.destroy(self);
        var adapter = try Adapter.init(allocator, initial_rows, initial_cols);
        errdefer adapter.destroy();
        adapter.wall_clock_override_ms = 0;
        var slot = try TextSlot.init(allocator, 1);
        errdefer slot.deinit(allocator);
        self.* = .{
            .allocator = allocator,
            .initial_cols = initial_cols,
            .initial_rows = initial_rows,
            .frame_time_mode = frame_time_mode,
            .has_manifest = has_manifest,
            .has_application_events = has_application_events,
            .payloads = payloads,
            .events = events,
            .adapter = adapter,
            .text_slot = slot,
        };
        return self;
    }

    pub fn destroy(self: *Player) void {
        const allocator = self.allocator;
        self.adapter.destroy();
        self.text_slot.deinit(allocator);
        for (self.commands.items) |cmd| if (cmd.command) |text| allocator.free(text);
        self.commands.deinit(allocator);
        self.command_events.deinit(allocator);
        self.command_generations.deinit(allocator);
        self.command_has_location.deinit(allocator);
        self.command_index.deinit(allocator);
        allocator.free(self.events);
        allocator.free(self.payloads);
        allocator.destroy(self);
    }

    fn indexEvents(
        self: *Player,
        metadata: ?recording_manifest.Manifest,
        live_commands: ?[]const recording_manifest.CommandExecution,
        cancel: ?*const std.atomic.Value(bool),
    ) !void {
        var indexer: Indexer = .{
            .player = self,
            .metadata = metadata,
            .live_commands = live_commands,
        };
        self.adapter.setCommandObserver(.{ .context = &indexer, .changed = Indexer.observed });
        defer self.adapter.setCommandObserver(null);

        for (self.events, 0..) |ev, idx| {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            indexer.event_index = idx;
            indexer.generation = ev.generation;
            if (ev.reset_before) self.adapter.resetForReconnect();
            self.adapter.wall_clock_override_ms = ev.wall_clock_ms orelse 0;
            switch (ev.kind) {
                .output => _ = try self.adapter.feed(self.payloads[ev.payload_start..][0..ev.payload_len]),
                .resize => {
                    try self.adapter.resize(ev.cols, ev.rows);
                    self.geometry_revision +|= 1;
                },
                .application => {},
            }
            if (indexer.failure) |err| return err;
        }
        self.adapter.wall_clock_override_ms = 0;
        self.adapter.scroll(.bottom) catch {};
        self.current_event = self.events.len - 1;

        var final_projection = try self.adapter.copyProjection(self.allocator);
        defer final_projection.deinit(self.allocator);
        for (self.commands.items, 0..) |*cmd, i| {
            cmd.screen_row = null;
            cmd.col = null;
            cmd.input_end_row = null;
            cmd.input_end_col = null;
            cmd.output_start_row = null;
            cmd.output_start_col = null;
            for (final_projection.commands) |native| {
                if (native.id == cmd.id) {
                    cmd.screen_row = native.screen_row;
                    cmd.col = native.col;
                    cmd.input_end_row = native.input_end_row;
                    cmd.input_end_col = native.input_end_col;
                    cmd.output_start_row = native.output_start_row;
                    cmd.output_start_col = native.output_start_col;
                    if (native.screen_row != null) self.command_has_location.items[i] = true;
                    break;
                }
            }
        }
    }

    const Indexer = struct {
        player: *Player,
        metadata: ?recording_manifest.Manifest,
        live_commands: ?[]const recording_manifest.CommandExecution,
        event_index: usize = 0,
        generation: u64 = 1,
        failure: ?anyerror = null,

        fn observed(raw: *anyopaque, native: vt.Command) void {
            const self: *Indexer = @ptrCast(@alignCast(raw));
            if (self.failure != null) return;
            var cmd = native;
            cmd.start_ms = 0;
            cmd.end_ms = null;
            cmd.elapsed_ms = null;
            cmd.exit_code = null;
            cmd.state = .unknown;
            cmd.ai_execution_id = null;

            var command_generation = self.generation;
            if (self.metadata) |manifest| {
                for (manifest.command_history) |saved| {
                    if (saved.recording_generation != self.generation or saved.value.id != native.id) continue;
                    if (saved.value.command) |text| {
                        const captured = native.command orelse break;
                        if (!std.mem.eql(u8, text, captured)) break;
                    }
                    cmd.start_ms = saved.value.start_ms;
                    cmd.end_ms = saved.value.end_ms;
                    cmd.elapsed_ms = saved.value.elapsed_ms;
                    cmd.exit_code = saved.value.exit_code;
                    cmd.state = saved.value.state;
                    cmd.ai_execution_id = saved.value.ai_execution_id;
                    recording_manifest.applyPrivateCommandEvidence(&cmd, self.generation, manifest.execution_ranges);
                    break;
                }
            } else if (self.live_commands) |history| {
                var matched: ?recording_manifest.CommandExecution = null;
                for (history) |saved| {
                    if (saved.value.id != native.id) continue;
                    if (saved.value.command) |text| {
                        const captured = native.command orelse continue;
                        if (!std.mem.eql(u8, text, captured)) continue;
                    }
                    matched = saved;
                }
                if (matched) |saved| {
                    command_generation = saved.recording_generation;
                    cmd.start_ms = saved.value.start_ms;
                    cmd.end_ms = saved.value.end_ms;
                    cmd.elapsed_ms = saved.value.elapsed_ms;
                    cmd.exit_code = saved.value.exit_code;
                    cmd.state = saved.value.state;
                    cmd.ai_execution_id = saved.value.ai_execution_id;
                } else {
                    cmd.start_ms = native.start_ms;
                    cmd.end_ms = native.end_ms;
                    cmd.elapsed_ms = native.elapsed_ms;
                    cmd.exit_code = native.exit_code;
                    cmd.state = native.state;
                }
            }

            self.player.recordCommand(cmd, self.event_index, command_generation, native.screen_row != null) catch |err| {
                self.failure = err;
            };
        }
    };

    fn recordCommand(self: *Player, value: vt.Command, event_index: usize, generation: u64, has_location: bool) !void {
        const owned_text = if (value.command) |text| try self.allocator.dupe(u8, text) else null;
        errdefer if (owned_text) |text| self.allocator.free(text);
        var cmd = value;
        cmd.command = owned_text;

        if (self.command_index.get(cmd.id)) |slot| {
            if (self.commands.items[slot].command) |old| {
                self.command_bytes -= old.len;
                self.allocator.free(old);
            }
            self.commands.items[slot] = cmd;
            self.command_events.items[slot] = event_index;
            self.command_generations.items[slot] = generation;
            if (has_location) self.command_has_location.items[slot] = true;
            if (owned_text) |text| self.command_bytes += text.len;
            return;
        }

        try self.commands.ensureUnusedCapacity(self.allocator, 1);
        try self.command_events.ensureUnusedCapacity(self.allocator, 1);
        try self.command_generations.ensureUnusedCapacity(self.allocator, 1);
        try self.command_has_location.ensureUnusedCapacity(self.allocator, 1);
        try self.command_index.ensureUnusedCapacity(self.allocator, 1);

        const slot = self.commands.items.len;
        self.commands.appendAssumeCapacity(cmd);
        self.command_events.appendAssumeCapacity(event_index);
        self.command_generations.appendAssumeCapacity(generation);
        self.command_has_location.appendAssumeCapacity(has_location);
        self.command_index.putAssumeCapacity(cmd.id, slot);
        self.command_bytes += @sizeOf(vt.Command) + @sizeOf(usize) + @sizeOf(u64) + @sizeOf(bool) + (if (owned_text) |text| text.len else @as(usize, 0));
    }

    pub fn syncApplicationRecords(self: *Player, composite: *terminal_document.Document) !void {
        const target = self.current_event;
        try self.rebuildAdapter(composite);
        try self.replayRange(0, target, composite);
        self.adapter.wall_clock_override_ms = 0;
        self.adapter.scroll(.bottom) catch {};
        composite.follow = true;
        composite.pixel_scrolling = false;
        composite.pixel_offset = 0;
        self.current_event = target;
        self.geometry_revision +|= 1;
        self.bumpGeneration();
    }

    pub fn seekTo(self: *Player, target_index: usize, composite: ?*terminal_document.Document) !void {
        if (self.events.len == 0) return;
        const target = @min(target_index, self.events.len - 1);
        if (target == self.current_event) return;
        if (target > self.current_event) {
            try self.replayRange(self.current_event + 1, target, composite);
        } else {
            try self.rebuildAdapter(composite);
            try self.replayRange(0, target, composite);
        }
        self.adapter.wall_clock_override_ms = 0;
        self.adapter.scroll(.bottom) catch {};
        if (composite) |doc| {
            doc.follow = true;
            doc.pixel_scrolling = false;
            doc.pixel_offset = 0;
        }
        self.current_event = target;
        self.geometry_revision +|= 1;
        self.bumpGeneration();
    }

    fn rebuildAdapter(self: *Player, composite: ?*terminal_document.Document) !void {
        var fresh = try Adapter.init(self.allocator, self.initial_rows, self.initial_cols);
        errdefer fresh.destroy();
        // Release anchors while the previous adapter is still alive.
        if (composite) |doc| doc.resetForReplay();
        const prev_version = self.adapter.version;
        const prev_seq = self.adapter.output_sequence;
        self.adapter.destroy();
        self.adapter = fresh;
        self.adapter.version = prev_version +| 1;
        self.adapter.output_sequence = prev_seq +| 1;
        self.adapter.published_version.store(self.adapter.version, .release);
        self.adapter.wall_clock_override_ms = 0;
        if (self.applied_theme) |theme| {
            self.adapter.setTheme(theme) catch {};
        }
    }

    fn replayRange(self: *Player, start: usize, end_inclusive: usize, composite: ?*terminal_document.Document) !void {
        var batch_start: usize = 0;
        var batch_end: usize = 0;
        var batch_wall: ?i64 = null;
        var has_batch = false;

        var i = start;
        while (i <= end_inclusive) : (i += 1) {
            const ev = self.events[i];
            if (ev.reset_before) {
                if (has_batch) {
                    self.adapter.wall_clock_override_ms = batch_wall orelse 0;
                    _ = try self.adapter.feed(self.payloads[batch_start..batch_end]);
                    has_batch = false;
                }
                self.adapter.resetForReconnect();
            }
            switch (ev.kind) {
                .output => {
                    if (has_batch and batch_wall == ev.wall_clock_ms and ev.payload_start == batch_end) {
                        batch_end += ev.payload_len;
                    } else {
                        if (has_batch) {
                            self.adapter.wall_clock_override_ms = batch_wall orelse 0;
                            _ = try self.adapter.feed(self.payloads[batch_start..batch_end]);
                        }
                        batch_start = ev.payload_start;
                        batch_end = ev.payload_start + ev.payload_len;
                        batch_wall = ev.wall_clock_ms;
                        has_batch = true;
                    }
                },
                .resize => {
                    if (has_batch) {
                        self.adapter.wall_clock_override_ms = batch_wall orelse 0;
                        _ = try self.adapter.feed(self.payloads[batch_start..batch_end]);
                        has_batch = false;
                    }
                    self.adapter.wall_clock_override_ms = ev.wall_clock_ms orelse 0;
                    try self.adapter.resize(ev.cols, ev.rows);
                },
                .application => {
                    if (has_batch) {
                        self.adapter.wall_clock_override_ms = batch_wall orelse 0;
                        _ = try self.adapter.feed(self.payloads[batch_start..batch_end]);
                        has_batch = false;
                    }
                    if (composite) |doc| {
                        self.adapter.wall_clock_override_ms = ev.wall_clock_ms orelse 0;
                        const json = self.payloads[ev.payload_start..][0..ev.payload_len];
                        const parsed = try std.json.parseFromSlice(terminal.ApplicationRecord, self.allocator, json, .{});
                        defer parsed.deinit();
                        try doc.restore(parsed.value);
                    }
                },
            }
        }
        if (has_batch) {
            self.adapter.wall_clock_override_ms = batch_wall orelse 0;
            _ = try self.adapter.feed(self.payloads[batch_start..batch_end]);
        }
    }

    pub fn fraction(self: *const Player) f32 {
        if (self.events.len <= 1) return 1;
        return @as(f32, @floatFromInt(self.current_event)) / @as(f32, @floatFromInt(self.events.len - 1));
    }

    pub fn currentTimeMs(self: *const Player) i64 {
        if (self.events.len == 0) return 0;
        return self.events[self.current_event].time_ms;
    }

    pub fn eventIndexForFraction(self: *const Player, progress: f32) usize {
        if (self.events.len <= 1) return 0;
        return @intFromFloat(@round(std.math.clamp(progress, 0, 1) * @as(f32, @floatFromInt(self.events.len - 1))));
    }

    pub fn commandEvent(self: *const Player, id: u64) ?usize {
        const slot = self.command_index.get(id) orelse return null;
        return self.command_events.items[slot];
    }

    pub fn commandLocationAvailable(self: *const Player, id: u64) bool {
        const slot = self.command_index.get(id) orelse return false;
        return self.command_has_location.items[slot] or self.commands.items[slot].screen_row != null;
    }

    pub fn storageBytes(self: *const Player) usize {
        return self.payloads.len + self.events.len * @sizeOf(Event) + self.command_bytes;
    }

    pub fn bumpGeneration(self: *Player) void {
        _ = self.text_slot.generation.fetchAdd(1, .release);
        self.text_slot.notifyPresentation();
    }

    pub fn service(self: *Player) terminal.Service {
        return .{
            .binding = .{
                .resource_owner = .{ .session = self.owner },
                .origin_session = self.owner,
                .kind = .terminal,
                .binding_id = 1,
                .binding_generation = self.owner.generation,
            },
            .context = self,
            .vtable = &vtable,
        };
    }

    fn get(raw: *anyopaque, binding: session.ServiceHandle) !*Player {
        const self: *Player = @ptrCast(@alignCast(raw));
        if (!self.service().binding.eql(binding)) return error.StaleOwner;
        return self;
    }

    fn overlayCommands(self: *const Player, commands: []vt.Command) void {
        const current_wall = self.events[self.current_event].wall_clock_ms orelse 0;
        for (commands) |*cmd| {
            if (!self.has_manifest) {
                cmd.start_ms = 0;
                cmd.end_ms = null;
                cmd.elapsed_ms = null;
                cmd.exit_code = null;
                cmd.state = .unknown;
                cmd.ai_execution_id = null;
                continue;
            }
            const slot = self.command_index.get(cmd.id) orelse continue;
            const saved = self.commands.items[slot];
            if (cmd.state == .running) {
                cmd.exit_code = null;
                cmd.end_ms = null;
                cmd.start_ms = saved.start_ms;
                cmd.ai_execution_id = saved.ai_execution_id;
                cmd.elapsed_ms = if (saved.start_ms > 0 and current_wall >= saved.start_ms)
                    @intCast(current_wall - saved.start_ms)
                else
                    saved.elapsed_ms;
            } else {
                cmd.start_ms = saved.start_ms;
                cmd.end_ms = saved.end_ms;
                cmd.elapsed_ms = saved.elapsed_ms;
                cmd.exit_code = saved.exit_code;
                cmd.state = saved.state;
                cmd.ai_execution_id = saved.ai_execution_id;
            }
        }
    }

    fn snapshotFn(raw: *anyopaque, binding: session.ServiceHandle, allocator: std.mem.Allocator) !terminal.TerminalSnapshot {
        const self = try get(raw, binding);
        const proj = try self.adapter.tryCopyProjection(allocator);
        self.overlayCommands(@constCast(proj.commands));
        return .{
            .owner = self.owner,
            .geometry_revision = self.geometry_revision,
            .input_revision = 1,
            .read_only = true,
            .eof_seen = true,
            .applied_theme_revision = self.applied_theme_revision,
            .projection = proj,
        };
    }

    fn searchTailFn(raw: *anyopaque, binding: session.ServiceHandle, request: terminal.SearchTail, allocator: std.mem.Allocator) !terminal.SearchSnapshot {
        const self = try get(raw, binding);
        return .{ .owner = self.owner, .document = try self.adapter.searchTail(allocator, request.start_row, request.max_rows, request.version) };
    }

    fn searchSnapshotFn(raw: *anyopaque, binding: session.ServiceHandle, allocator: std.mem.Allocator) !terminal.SearchSnapshot {
        const self = try get(raw, binding);
        return .{ .owner = self.owner, .document = try self.adapter.searchSnapshot(allocator) };
    }

    fn searchAsyncFn(_: *anyopaque, _: session.ServiceHandle) !*terminal.SearchTask {
        return error.SearchAsyncUnavailable;
    }

    fn createAnchorFn(raw: *anyopaque, binding: session.ServiceHandle, point: terminal.Point) !terminal.Anchor {
        const self = try get(raw, binding);
        if (point.source_version) |v| if (v != self.adapter.snapshot().version) return error.StaleProjection;
        return .{ .owner = self.owner, .id = try self.adapter.createAnchor(point) };
    }

    fn resolveAnchorFn(raw: *anyopaque, binding: session.ServiceHandle, anchor: terminal.Anchor) !?terminal.AnchorPosition {
        const self = try get(raw, binding);
        if (!self.owner.eql(anchor.owner)) return error.StaleOwner;
        var result = (try self.adapter.resolveAnchor(anchor.id)) orelse return null;
        result.source_version = self.adapter.snapshot().version;
        return result;
    }

    fn releaseAnchorFn(raw: *anyopaque, binding: session.ServiceHandle, anchor: terminal.Anchor) !void {
        const self = try get(raw, binding);
        if (!self.owner.eql(anchor.owner)) return error.StaleOwner;
        return self.adapter.releaseAnchor(anchor.id);
    }

    fn selectionTextFn(raw: *anyopaque, binding: session.ServiceHandle, selected: terminal.Selection, allocator: std.mem.Allocator, limit: usize) ![]u8 {
        const self = try get(raw, binding);
        if (!self.owner.eql(selected.start.owner) or !self.owner.eql(selected.end.owner)) return error.StaleOwner;
        return self.adapter.selectionFromAnchors(.{ .start = selected.start.id, .end = selected.end.id, .rectangle = selected.rectangle }, allocator, limit);
    }

    fn scrollFn(raw: *anyopaque, binding: session.ServiceHandle, value: terminal.Scroll) !void {
        const self = try get(raw, binding);
        return self.adapter.scroll(switch (value) {
            .top => .top,
            .bottom => .bottom,
            .delta => |d| .{ .delta = d },
            .anchor => |a| .{ .anchor = a.id },
        });
    }

    fn linesFn(raw: *anyopaque, binding: session.ServiceHandle, limits: terminal.LineLimits, allocator: std.mem.Allocator) !terminal.Lines {
        const self = try get(raw, binding);
        return self.adapter.readLines(limits, allocator);
    }

    fn statusFn(raw: *anyopaque, binding: session.ServiceHandle) !terminal.Status {
        const self = try get(raw, binding);
        const state = self.adapter.snapshot();
        return .{
            .owner = self.owner,
            .writable = false,
            .eof_seen = true,
            .geometry = .{ .revision = self.geometry_revision, .cols = state.cols, .rows = state.rows },
            .output_sequence = state.output_sequence,
            .bell_count = state.bell_count,
            .pending_input_bytes = 0,
            .mode_revision = state.mode_revision,
            .modes = state.modes,
            .applied_theme_revision = self.applied_theme_revision,
        };
    }

    fn textSlotFn(raw: *anyopaque, binding: session.ServiceHandle) !*TextSlot {
        const self = try get(raw, binding);
        return &self.text_slot;
    }

    fn themeFn(raw: *anyopaque, binding: session.ServiceHandle, theme: terminal.Theme) !void {
        const self = try get(raw, binding);
        try self.adapter.setTheme(theme);
        self.applied_theme = theme;
        self.applied_theme_revision = theme.revision;
        self.bumpGeneration();
    }

    fn commandHistorySnapshotFn(raw: *anyopaque, binding: session.ServiceHandle, allocator: std.mem.Allocator) !terminal.CommandHistorySnapshot {
        const self = try get(raw, binding);
        const records = try allocator.alloc(recording_manifest.CommandExecution, self.commands.items.len);
        var count: usize = 0;
        errdefer {
            for (records[0..count]) |item| if (item.value.command) |text| allocator.free(text);
            allocator.free(records);
        }
        for (self.commands.items, self.command_generations.items, records) |cmd, gen, *out| {
            var copy = cmd;
            copy.command = if (cmd.command) |text| try allocator.dupe(u8, text) else null;
            out.* = .{ .recording_generation = gen, .value = copy };
            count += 1;
        }
        return .{ .owner = self.owner, .records = records, .revision = 1, .persistent = self.has_manifest };
    }

    fn applicationRecordFn(_: *anyopaque, _: session.ServiceHandle, _: terminal.ApplicationRecord) !void {}

    fn writeFn(_: *anyopaque, _: session.ServiceHandle, _: terminal.WriteRequest) !terminal.Submission {
        return error.ReadOnlyDocument;
    }
    fn resizeFn(_: *anyopaque, _: session.ServiceHandle, _: terminal.Geometry) !void {
        return error.ReadOnlyDocument;
    }
    fn readFn(_: *anyopaque, _: session.ServiceHandle, _: []u8) !terminal.Read {
        return error.ReadOnlyDocument;
    }
    fn receiptFn(_: *anyopaque, _: session.ServiceHandle) !?terminal.WriteReceipt {
        return null;
    }
    fn preparePasteFn(_: *anyopaque, _: session.ServiceHandle, _: std.mem.Allocator, _: []const u8) !terminal.Paste {
        return error.ReadOnlyDocument;
    }
    fn commitPasteFn(_: *anyopaque, _: session.ServiceHandle, _: terminal.Paste, _: u64, _: bool) !terminal.Submission {
        return error.ReadOnlyDocument;
    }
    fn keyFn(_: *anyopaque, _: session.ServiceHandle, _: terminal.KeyRequest) !terminal.Submission {
        return error.ReadOnlyDocument;
    }
    fn mouseFn(_: *anyopaque, _: session.ServiceHandle, _: terminal.MouseRequest) !terminal.Submission {
        return error.ReadOnlyDocument;
    }

    const vtable: terminal.Service.VTable = .{
        .command_history_snapshot = commandHistorySnapshotFn,
        .write = writeFn,
        .resize = resizeFn,
        .read = readFn,
        .receipt = receiptFn,
        .status = statusFn,
        .text_slot = textSlotFn,
        .snapshot = snapshotFn,
        .prepare_paste = preparePasteFn,
        .commit_paste = commitPasteFn,
        .key = keyFn,
        .mouse = mouseFn,
        .create_anchor = createAnchorFn,
        .resolve_anchor = resolveAnchorFn,
        .release_anchor = releaseAnchorFn,
        .selection_text = selectionTextFn,
        .scroll = scrollFn,
        .read_lines = linesFn,
        .theme = themeFn,
        .application_record = applicationRecordFn,
        .search_snapshot = searchSnapshotFn,
        .search_async = searchAsyncFn,
        .search_tail = searchTailFn,
    };
};

fn parseDimension(value: std.json.Value) !u16 {
    if (value != .integer or value.integer < 1 or value.integer > 1000) return error.InvalidCast;
    return @intCast(value.integer);
}

fn parseResize(text: []const u8) !struct { cols: u16, rows: u16 } {
    const separator = std.mem.indexOfScalar(u8, text, 'x') orelse return error.InvalidCast;
    const width = std.fmt.parseInt(u16, text[0..separator], 10) catch return error.InvalidCast;
    const height = std.fmt.parseInt(u16, text[separator + 1 ..], 10) catch return error.InvalidCast;
    if (width == 0 or height == 0 or width > 1000 or height > 1000) return error.InvalidCast;
    return .{ .cols = width, .rows = height };
}

test "history player keeps compact raw log for high-frequency progress bars and seeks cleanly" {
    const a = std.testing.allocator;
    var cast: std.ArrayList(u8) = .empty;
    defer cast.deinit(a);
    try cast.appendSlice(a, "{\"version\":2,\"width\":80,\"height\":24}\n");
    for (0..200) |i| {
        try cast.print(a, "[{d}.0,\"o\",\"line-{d}\\r\\n\"]\n", .{ i, i });
    }
    for (0..2000) |i| {
        try cast.print(a, "[{d}.1,\"o\",\"\\rRunning Base Benchmark \\u2501\\u2501\\u2501 {d}%\"]\n", .{ 200 + i, i % 100 });
    }
    try cast.appendSlice(a, "[3000.0,\"o\",\"\\r\\u001b[2Kdone\\r\\n\"]\n");
    const player = try Player.initFromCast(a, cast.items, null, null);
    defer player.destroy();
    try std.testing.expectEqual(@as(usize, 2201), player.events.len);
    try std.testing.expect(player.storageBytes() < 2 * 1024 * 1024);

    // Final state has no progress bar clutter.
    var final_doc = try player.adapter.searchSnapshot(a);
    defer final_doc.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, final_doc.text, "Running Base Benchmark") == null);
    try std.testing.expect(std.mem.indexOf(u8, final_doc.text, "done") != null);

    // Seeking backward reveals the real intermediate progress bar frame.
    const prev_version = player.adapter.version;
    try player.seekTo(500, null);
    try std.testing.expect(player.adapter.version > prev_version);
    var mid_doc = try player.adapter.searchSnapshot(a);
    defer mid_doc.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, mid_doc.text, "Running Base Benchmark") != null);

    // Seeking forward batches contiguous output cleanly back to completion.
    try player.seekTo(player.events.len - 1, null);
    var end_doc = try player.adapter.searchSnapshot(a);
    defer end_doc.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, end_doc.text, "Running Base Benchmark") == null);
    try std.testing.expect(std.mem.indexOf(u8, end_doc.text, "done") != null);
}

test "history player preserves alternate screen transitions on seek" {
    const a = std.testing.allocator;
    const cast =
        "{\"version\":2,\"width\":40,\"height\":8}\n" ++
        "[0.0,\"o\",\"shell-line\\r\\n\"]\n" ++
        "[1.0,\"o\",\"\\u001b[?1049h\\u001b[2J\\u001b[HINSIDE-TUI\"]\n" ++
        "[2.0,\"o\",\"\\u001b[?1049lafter-tui\\r\\n\"]\n";
    const player = try Player.initFromCast(a, cast, null, null);
    defer player.destroy();
    var end_snap = try player.service().snapshot(a);
    defer end_snap.deinit(a);
    try std.testing.expect(!end_snap.projection.modes.alternate_screen);
    try player.seekTo(1, null);
    var mid_snap = try player.service().snapshot(a);
    defer mid_snap.deinit(a);
    try std.testing.expect(mid_snap.projection.modes.alternate_screen);
    try player.seekTo(0, null);
    var start_snap = try player.service().snapshot(a);
    defer start_snap.deinit(a);
    try std.testing.expect(!start_snap.projection.modes.alternate_screen);
}
