//! Zero-allocation formatting and day-grouping helpers for AI session timestamps.
const std = @import("std");

pub const Group = enum {
    today,
    yesterday,
    earlier,
    unknown,

    pub fn label(self: Group) []const u8 {
        return switch (self) {
            .today => "今天",
            .yesterday => "昨天",
            .earlier => "更早",
            .unknown => "",
        };
    }

    pub fn testId(self: Group) []const u8 {
        return switch (self) {
            .today => "ai.sessions.group.today",
            .yesterday => "ai.sessions.group.yesterday",
            .earlier => "ai.sessions.group.earlier",
            .unknown => "",
        };
    }
};

const Time = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    day: c_int,
    month: c_int,
    year: c_int,
    week_day: c_int,
    year_day: c_int,
    daylight: c_int,
    offset: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(*const c_long, *Time) ?*Time;
extern "c" fn time(?*c_long) c_long;

const ms_per_day: u64 = 86_400 * 1000;

pub fn nowMs() u64 {
    const secs = time(null);
    if (secs <= 0) return 0;
    return @as(u64, @intCast(secs)) *| 1000;
}

fn toLocal(wall_ms: u64) ?Time {
    if (wall_ms == 0) return null;
    const secs: c_long = @intCast(@min(wall_ms / 1000, @as(u64, std.math.maxInt(c_long))));
    var value: Time = undefined;
    if (localtime_r(&secs, &value) == null) return null;
    if (value.year < -1900 or value.month < 0 or value.day < 1 or value.hour < 0 or value.min < 0) return null;
    return value;
}

fn sameDay(a: Time, b: Time) bool {
    return a.year == b.year and a.month == b.month and a.day == b.day;
}

pub fn groupFor(wall_ms: u64, now_ms: u64) Group {
    const target = toLocal(wall_ms) orelse return .unknown;
    if (now_ms == 0) return .earlier;
    if (wall_ms > now_ms) return .today;
    const today = toLocal(now_ms) orelse return .earlier;
    if (sameDay(target, today)) return .today;
    if (toLocal(now_ms -| ms_per_day)) |yesterday| {
        if (sameDay(target, yesterday)) return .yesterday;
    }
    return .earlier;
}

pub fn compactLabel(buffer: []u8, wall_ms: u64, now_ms: u64) []const u8 {
    if (wall_ms == 0) return "";
    if (now_ms >= wall_ms and now_ms - wall_ms < 60_000) return "刚刚";
    const target = toLocal(wall_ms) orelse return "";
    const group = groupFor(wall_ms, now_ms);
    const hour: u32 = @intCast(target.hour);
    const min: u32 = @intCast(target.min);
    const day: u32 = @intCast(target.day);
    const month: u32 = @intCast(target.month + 1);
    const year: u32 = @intCast(target.year + 1900);
    return switch (group) {
        .today => std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}", .{ hour, min }) catch "",
        .yesterday => std.fmt.bufPrint(buffer, "昨天 {d:0>2}:{d:0>2}", .{ hour, min }) catch "",
        .earlier => blk: {
            if (toLocal(now_ms)) |today| {
                if (today.year == target.year) {
                    break :blk std.fmt.bufPrint(buffer, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ month, day, hour, min }) catch "";
                }
            }
            break :blk std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day }) catch "";
        },
        .unknown => "",
    };
}

pub fn fullTooltipLabel(buffer: []u8, wall_ms: u64) []const u8 {
    const target = toLocal(wall_ms) orelse return "";
    return std.fmt.bufPrint(buffer, "最后活跃 {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(target.year + 1900)),
        @as(u32, @intCast(target.month + 1)),
        @as(u32, @intCast(target.day)),
        @as(u32, @intCast(target.hour)),
        @as(u32, @intCast(target.min)),
    }) catch "";
}

test "ai_session_time formats relative groups and full tooltips accurately" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", compactLabel(&buf, 0, 1_798_700_000_000));
    try std.testing.expectEqualStrings("", fullTooltipLabel(&buf, 0));
    try std.testing.expectEqual(Group.unknown, groupFor(0, 1_798_700_000_000));

    // Anchor at 2026-12-31 15:00:00 UTC (safe away from midnight in common timezones? use noon local delta!)
    const now_ms: u64 = 1_798_729_200_000;
    try std.testing.expectEqualStrings("刚刚", compactLabel(&buf, now_ms - 15_000, now_ms));
    try std.testing.expectEqual(Group.today, groupFor(now_ms - 15_000, now_ms));

    const same_day = now_ms - 3600_000;
    if (groupFor(same_day, now_ms) == .today) {
        const text = compactLabel(&buf, same_day, now_ms);
        try std.testing.expectEqual(@as(usize, 5), text.len);
        try std.testing.expectEqual(@as(u8, ':'), text[2]);
    }

    const yesterday = now_ms - ms_per_day;
    try std.testing.expectEqual(Group.yesterday, groupFor(yesterday, now_ms));
    const ytext = compactLabel(&buf, yesterday, now_ms);
    try std.testing.expect(std.mem.startsWith(u8, ytext, "昨天 "));

    const three_days_ago = now_ms - 3 * ms_per_day;
    try std.testing.expectEqual(Group.earlier, groupFor(three_days_ago, now_ms));
    const etext = compactLabel(&buf, three_days_ago, now_ms);
    try std.testing.expectEqual(@as(usize, 11), etext.len);
    try std.testing.expectEqual(@as(u8, '-'), etext[2]);

    const prev_year = now_ms - 400 * ms_per_day;
    try std.testing.expectEqual(Group.earlier, groupFor(prev_year, now_ms));
    const pytext = compactLabel(&buf, prev_year, now_ms);
    try std.testing.expectEqual(@as(usize, 10), pytext.len);
    try std.testing.expectEqual(@as(u8, '-'), pytext[4]);

    const tip = fullTooltipLabel(&buf, now_ms);
    try std.testing.expect(std.mem.startsWith(u8, tip, "最后活跃 "));
}
