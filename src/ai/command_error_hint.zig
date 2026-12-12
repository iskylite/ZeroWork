//! A failed command is a shell semantic fact, never a match on output words.
const std = @import("std");
const identity = @import("../host/identity.zig");
const vt = @import("../vt/snapshot.zig");

pub const Delivery = enum { quiet, compact, notice, background };
pub const Context = struct {
    foreground: bool = true,
    elapsed_ms: ?u64 = null,
    managed: bool = false,
    interrupt_requested: bool = false,
    closing: bool = false,
};

// Only match the complete simple command, not shell fragments, compound commands,
// process substitutions, pipelines or guesses based on terminal output.
fn expectedFalse(command: []const u8) bool {
    if (command.len == 0 or command.len >= 4096) return false;
    for (command) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, " \t_./-:+", b) == null) return false;
    var words = std.mem.tokenizeAny(u8, command, " \t");
    const name = words.next() orelse return false;
    if (std.mem.eql(u8, name, "test")) return true;
    if (words.next() == null) return false;
    return std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "rg") or std.mem.eql(u8, name, "diff");
}

pub fn classify(code: i32, command: []const u8, smart: bool, context: Context) Delivery {
    if (code == 0 or context.closing or context.managed) return .quiet;
    if (!smart) return .notice;
    // A shell status is not a signal receipt, timeout or disconnect.
    // A matching interrupt intent only changes presentation, never the recorded outcome.
    if (context.interrupt_requested and code == 130) return .quiet;
    if (code == 1 and expectedFalse(command)) return .quiet;
    if (context.foreground) return .compact;
    if ((context.elapsed_ms orelse 0) < 10_000) return .quiet;
    return .background;
}

pub const Hint = struct {
    delivery: Delivery = .notice,
    owner: identity.SessionHandle,
    /// The original owner's OSC output_start sequence identifies this command.
    command_id: u64,
    end_sequence: u64,
    command: []const u8,
    output: []const u8,
    exit_code: i32,
};
pub const Handler = struct {
    context: ?*anyopaque = null,
    /// Borrowed immutable strings are valid for this synchronous call only.
    on_open: *const fn (?*anyopaque, Hint) anyerror!void,
    on_notice: ?*const fn (?*anyopaque, Hint, []const u8) anyerror!void = null,
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    owner: ?identity.SessionHandle = null,
    enabled: bool = false,
    baseline_pending: bool = true,
    seen_sequence: u64 = 0,
    running_id: ?u64 = null,
    command: []u8 = &.{},
    pending: ?Hint = null,
    smart: bool = true,
    foreground: bool = true,
    closing: bool = false,
    metadata_id: ?u64 = null,
    interrupt_at_ns: ?i128 = null,

    /// Only the UI's accepted Ctrl+C for an active, primary-screen command can
    /// quiet its matching status. This is intent, NOT a SIGINT receipt.
    pub fn acceptedInput(self: *Model, owner: identity.SessionHandle, interrupt: bool) void {
        if (self.owner == null or !self.owner.?.eql(owner)) return;
        self.interrupt_at_ns = if (self.running_id != null and self.metadata_id != null and interrupt) @import("../platform/realtime.zig").monotonicNs() else null;
    }

    pub fn init(allocator: std.mem.Allocator) Model {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Model) void {
        self.dismiss();
        self.clearRunning();
    }
    pub fn configure(self: *Model, owner: identity.SessionHandle, enabled: bool) void {
        if (self.owner != null and self.owner.?.eql(owner) and self.enabled == enabled) return;
        self.dismiss();
        self.clearRunning();
        self.owner = owner;
        self.enabled = enabled;
        self.baseline_pending = true;
        self.seen_sequence = 0;
    }
    pub fn resetFacts(self: *Model) void {
        self.dismiss();
        self.clearRunning();
        self.baseline_pending = true;
        self.seen_sequence = 0;
    }
    pub fn primeSequence(self: *Model, owner: identity.SessionHandle, sequence: u64) !void {
        if (self.owner == null or !self.owner.?.eql(owner)) return error.StaleOwner;
        if (!self.baseline_pending) return;
        self.seen_sequence = sequence;
        self.baseline_pending = false;
    }
    /// The first snapshot after binding/enabling establishes a cutoff. Old
    /// failures never become new merely because settings or paint changed.
    pub fn observe(self: *Model, owner: identity.SessionHandle, projection: *const vt.Projection) !bool {
        if (self.owner == null or !self.owner.?.eql(owner)) return error.StaleOwner;
        if (self.baseline_pending) {
            for (projection.events) |event| self.seen_sequence = @max(self.seen_sequence, event.sequence);
            self.baseline_pending = false;
            return false;
        }
        var next: ?struct { id: u64, end: u64, code: i32, delivery: Delivery, command: []u8 } = null;
        errdefer if (next) |candidate| self.allocator.free(candidate.command);
        for (projection.events) |event| {
            if (event.sequence <= self.seen_sequence) continue;
            const gap = self.seen_sequence != 0 and event.sequence > self.seen_sequence +| 1;
            if (gap or event.kind == .output_start) {
                self.clearRunning();
                self.dismiss();
                if (next) |candidate| self.allocator.free(candidate.command);
                next = null;
            }
            self.seen_sequence = event.sequence;
            switch (event.kind) {
                .output_start => {
                    self.command = try copyBounded(self.allocator, event.text, 4096);
                    self.running_id = event.sequence;
                    self.metadata_id = event.metadata_id;
                },
                .command_end => {
                    defer self.clearRunning();
                    const command_id = self.running_id orelse continue;
                    const code = event.exit_code orelse continue;
                    if (!self.enabled or self.metadata_id != event.metadata_id) continue;
                    var ctx = Context{ .foreground = self.foreground, .closing = self.closing };
                    if (self.metadata_id) |id| for (projection.commands) |record| {
                        if (record.id != id or record.exit_code != code) continue;
                        ctx.managed = record.ai_execution_id != null;
                        ctx.elapsed_ms = record.elapsed_ms;
                        if (self.interrupt_at_ns) |at| {
                            const age = @import("../platform/realtime.zig").monotonicNs() - at;
                            ctx.interrupt_requested = age >= 0 and age <= 1500 * std.time.ns_per_ms;
                        }
                        break;
                    };
                    // Do not infer command intent from echoed text or screen contents.
                    const delivery = classify(code, self.command, self.smart, ctx);
                    if (delivery == .quiet) continue;
                    next = .{ .id = command_id, .end = event.sequence, .code = code, .delivery = delivery, .command = self.command };
                    self.command = &.{};
                },
                else => {},
            }
        }
        const candidate = next orelse return false;
        const output: []const u8 = if (candidate.delivery == .background) "" else try projectionText(self.allocator, projection, 16 * 1024);
        self.pending = .{ .owner = owner, .command_id = candidate.id, .end_sequence = candidate.end, .command = candidate.command, .output = output, .exit_code = candidate.code, .delivery = candidate.delivery };
        return true;
    }
    pub fn current(self: *const Model, owner: identity.SessionHandle, command_id: u64) ?Hint {
        if (!self.enabled or self.owner == null or !self.owner.?.eql(owner)) return null;
        const hint = self.pending orelse return null;
        return if (hint.owner.eql(owner) and hint.command_id == command_id) hint else null;
    }
    pub fn dismiss(self: *Model) void {
        if (self.pending) |hint| {
            self.allocator.free(hint.command);
            self.allocator.free(hint.output);
        }
        self.pending = null;
    }
    fn clearRunning(self: *Model) void {
        self.allocator.free(self.command);
        self.command = &.{};
        self.running_id = null;
        self.metadata_id = null;
        self.interrupt_at_ns = null;
    }
};

/// Draft only. The caller opens this original owner's composer and never
/// dispatches the question or executes the captured command automatically.
pub fn question(allocator: std.mem.Allocator, existing: []const u8, hint: Hint) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}请分析这条命令失败的原因，并给出修复建议。\n命令：{s}\n退出码：{d}\n终端输出上下文：\n{s}", .{ existing, if (existing.len == 0) "" else "\n\n", if (hint.command.len == 0) "（未提供）" else hint.command, hint.exit_code, hint.output });
}

fn copyBounded(allocator: std.mem.Allocator, text: []const u8, limit: usize) ![]u8 {
    var length = @min(text.len, limit);
    while (length > 0 and !std.unicode.utf8ValidateSlice(text[0..length])) length -= 1;
    return allocator.dupe(u8, text[0..length]);
}

/// Preserve the original parsed VT context. Escape/control bytes never enter
/// this text: these are projected graphemes, not raw PTY chunks.
pub fn projectionText(allocator: std.mem.Allocator, projection: *const vt.Projection, limit: usize) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (projection.visible_rows) |row| {
        const start = result.items.len;
        const cells = projection.cells[row.cell_start..][0..row.cell_count];
        for (cells) |cell| {
            if (cell.width == .wide_tail) continue;
            const grapheme = projection.grapheme(cell);
            const bytes = if (grapheme.len == 0) " " else grapheme;
            if (result.items.len + bytes.len > limit) return result.toOwnedSlice(allocator);
            try result.appendSlice(allocator, bytes);
        }
        while (result.items.len > start and result.items[result.items.len - 1] == ' ') result.items.len -= 1;
        if (result.items.len == limit) break;
        try result.append(allocator, '\n');
    }
    return result.toOwnedSlice(allocator);
}

/// Preview only the latest command's visible output, bounded by semantic input
/// and the following prompt. Never present older terminal context as its error.
pub fn outputPreview(allocator: std.mem.Allocator, projection: *const vt.Projection) ![]u8 {
    var start: ?usize = null;
    for (projection.visible_rows, 0..) |row, index| {
        for (projection.cells[row.cell_start..][0..row.cell_count]) |cell| {
            if (cell.semantic == 1 and std.mem.trim(u8, projection.grapheme(cell), " ").len != 0) {
                start = index;
                break;
            }
        }
    }
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    if (start) |first| {
        for (projection.visible_rows[first..], first..) |row, index| {
            if (index > first and row.semantic_prompt != 0) break;
            const line_start = result.items.len;
            for (projection.cells[row.cell_start..][0..row.cell_count]) |cell| {
                if (cell.semantic != 0 or cell.width == .wide_tail) continue;
                const bytes = projection.grapheme(cell);
                if (result.items.len + bytes.len > 512) {
                    try result.appendSlice(allocator, "…");
                    return result.toOwnedSlice(allocator);
                }
                try result.appendSlice(allocator, bytes);
            }
            while (result.items.len > line_start and result.items[result.items.len - 1] == ' ') result.items.len -= 1;
            if (result.items.len > line_start and !row.wraps) try result.append(allocator, '\n');
        }
    }
    while (result.items.len > 0 and result.items[result.items.len - 1] == '\n') result.items.len -= 1;
    return result.toOwnedSlice(allocator);
}
