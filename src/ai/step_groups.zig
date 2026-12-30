//! Display groups follow timeline prose boundaries, never provider rounds.
const std = @import("std");
const turns = @import("conversation_turn.zig");
const events = @import("step_events.zig");

/// Stable ownership keeps disclosure state alive through streaming rebuilds,
/// history moves, and disposal of a view after a provider retry.
pub const State = struct {
    allocator: std.mem.Allocator,
    references: usize = 1,
    first: usize,
    expanded: bool,
    pub fn create(a: std.mem.Allocator, first: usize, expanded: bool) !*State {
        const self = try a.create(State);
        self.* = .{ .allocator = a, .first = first, .expanded = expanded };
        return self;
    }
    pub fn retain(self: *State) void {
        self.references += 1;
    }
    pub fn release(self: *State) void {
        self.references -= 1;
        if (self.references == 0) self.allocator.destroy(self);
    }
};

pub fn boundary(item: turns.TimelineItem) bool {
    // Independent host notices must remain visible in chronological position.
    return switch (item) {
        .message => |segment| std.mem.trim(u8, @import("history_environment.zig").assistantText(segment.text.items), " \t\r\n").len != 0,
        .notice, .input => true,
        else => false,
    };
}
pub fn rangeEnd(turn: *const turns.Turn, first: usize) usize {
    var end = first;
    while (end < turn.timeline.items.len and !boundary(turn.timeline.items[end])) : (end += 1) {}
    return end;
}
pub fn toolVisible(step: events.Step) bool {
    // Only pending confirmation controls need an always-accessible surface.
    // Every settled outcome belongs to the same consecutive step group.
    return step.phase != .assembling and step.phase != .approval;
}
pub const Summary = struct {
    count: usize = 0,
    latest: ?turns.TimelineItem = null,
    elapsed_ms: u64 = 0,
    phase: events.Phase = .succeeded,
    live: bool = false,
    thinking_projection: ?[]const u8 = null,
};
/// Shared with the thinking card: project the latest line of the streamed
/// content. Completed thinking never overrides the group's normal summary.
pub fn thinkingProjection(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |offset| trimmed[offset + 1 ..] else trimmed;
}
pub fn summarize(turn: *const turns.Turn, first: usize, end: usize, now: u64) Summary {
    const clock = turn.displayClock(now);
    var result: Summary = .{};
    for (turn.timeline.items[first..end]) |item| {
        var phase: events.Phase = .succeeded;
        switch (item) {
            .thinking => |segment| {
                result.elapsed_ms +|= (segment.ended_ms orelse clock) -| segment.started_ms;
                if (segment.ended_ms == null) {
                    phase = .running;
                    const projection = thinkingProjection(segment.text.items);
                    if (projection.len != 0) result.thinking_projection = projection;
                }
            },
            .tool => |index| {
                const step = turn.steps.items[index];
                if (!toolVisible(step)) continue;
                phase = step.phase;
                result.elapsed_ms +|= step.elapsedAt(clock);
            },
            else => continue,
        }
        result.count += 1;
        result.latest = item;
        if (phase == .running or phase == .approved) result.live = true;
        // A later cancellation or completed step must not hide an earlier failure.
        if (phase == .failed or (phase == .rejected and result.phase != .failed) or (phase == .cancelled and result.phase != .failed and result.phase != .rejected)) result.phase = phase;
    }
    if (result.phase == .succeeded and result.live) result.phase = .running;
    if (turn.restored_interrupted) result.live = false;
    return result;
}
pub const Tone = @import("execution_result_projection.zig").Tone;
pub const Outcome = struct {
    phase: events.Phase,
    tone: Tone,
    status: ?[]const u8 = null,
};

pub fn phaseTone(phase: events.Phase) Tone {
    return switch (phase) {
        .failed => .danger,
        .rejected => .warning,
        .succeeded => .ok,
        else => .neutral,
    };
}

/// Resolves group header phase, semantic tone, and status wording across all
/// visible steps in `first..end`, including execution exit codes/warnings from
/// live tool_results or persisted step details.
pub fn resolveOutcome(
    allocator: std.mem.Allocator,
    turn: *const turns.Turn,
    results: ?*const @import("tool_results.zig").Store,
    first: usize,
    end: usize,
    summary: Summary,
) !Outcome {
    const execution_projection = @import("execution_result_projection.zig");
    var has_danger = false;
    var has_warning = false;
    var has_rejected = false;
    var has_cancelled = false;
    var has_neutral_exec = false;
    var latest_status: ?[]const u8 = null;
    var latest_tone: ?Tone = null;
    const latest_tool_index: ?usize = if (summary.latest) |latest| if (latest == .tool) latest.tool else null else null;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    for (turn.timeline.items[first..end]) |entry| {
        if (entry != .tool) continue;
        const step_index = entry.tool;
        const step = turn.steps.items[step_index];
        if (!toolVisible(step)) continue;

        var step_tone: Tone = phaseTone(step.phase);
        var step_status: ?[]const u8 = null;
        var step_is_rejected = step.phase == .rejected;
        var step_is_cancelled = step.phase == .cancelled;
        var handled = false;

        if (results) |store| {
            if (store.findCall(turn.id, step.call_id)) |record| {
                handled = true;
                if (store.executionProjection(record)) |fact| {
                    step_tone = fact.tone();
                    step_status = fact.statusLabel();
                    step_is_rejected = fact.call_status == .rejected;
                    step_is_cancelled = fact.call_status == .cancelled_unsent or fact.state == .cancelled_unsent or (fact.input_result and fact.input_receipt != null and fact.input_receipt.?.stage == .cancelled_unsent);
                } else {
                    step_tone = record.tone();
                    step_is_rejected = record.error_status == .rejected or (record.host != null and record.host.?.status == .rejected);
                    if (!step_is_rejected) {
                        for (record.targets) |target| if (target.result.status == .rejected) {
                            step_is_rejected = true;
                            break;
                        };
                    }
                }
            }
        }
        if (!handled and execution_projection.supports(step.name)) {
            if (try execution_projection.fromStep(arena.allocator(), step)) |fact| {
                handled = true;
                step_tone = fact.tone();
                step_status = fact.statusLabel();
                step_is_rejected = fact.call_status == .rejected;
                step_is_cancelled = fact.call_status == .cancelled_unsent or fact.state == .cancelled_unsent or (fact.input_result and fact.input_receipt != null and fact.input_receipt.?.stage == .cancelled_unsent);
            } else if (step.phase == .succeeded) {
                handled = true;
                step_tone = .warning;
                step_status = "执行状态待核实";
            }
        }
        if (!handled and step.activity_started_ms == null and (step.phase == .failed or step.phase == .rejected or step.phase == .cancelled or step.phase == .skipped)) {
            const description = try @import("step_failure.zig").describe(arena.allocator(), step);
            step_tone = description.tone;
        }

        if (step_tone == .danger) has_danger = true;
        if (step_tone == .warning) has_warning = true;
        if (step_is_rejected) has_rejected = true;
        if (step_is_cancelled) has_cancelled = true;
        if (step_tone == .neutral and (step.phase == .succeeded or (summary.count == 1 and step.phase == .skipped))) has_neutral_exec = true;

        if (latest_tool_index != null and step_index == latest_tool_index.?) {
            latest_tone = step_tone;
            latest_status = step_status;
        }
    }

    const tone: Tone = if (has_danger)
        .danger
    else if (has_warning)
        .warning
    else if (summary.live or has_cancelled or has_neutral_exec)
        .neutral
    else
        .ok;
    const phase: events.Phase = if (has_danger)
        .failed
    else if (has_rejected)
        .rejected
    else if (has_cancelled)
        .cancelled
    else if (summary.live)
        .running
    else
        .succeeded;
    const status: ?[]const u8 = if (summary.thinking_projection == null and latest_status != null and (summary.count == 1 or latest_tone == tone))
        latest_status
    else
        null;

    return .{ .phase = phase, .tone = tone, .status = status };
}

pub fn find(turn: *const turns.Turn, first: usize) ?*State {
    for (turn.step_groups.items) |state| if (state.first == first) return state;
    return null;
}
/// Called for every display event, so a changed setting affects only new groups.
pub fn sync(a: std.mem.Allocator, turn: *turns.Turn, expanded: bool) !void {
    var first: usize = 0;
    while (first < turn.timeline.items.len) {
        if (boundary(turn.timeline.items[first])) {
            first += 1;
            continue;
        }
        const end = rangeEnd(turn, first);
        if (summarize(turn, first, end, 0).count != 0 and find(turn, first) == null) {
            const state = try State.create(a, first, expanded);
            errdefer state.release();
            try turn.step_groups.append(a, state);
        }
        first = end;
    }
}
