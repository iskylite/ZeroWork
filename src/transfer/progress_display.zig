//! Value-only transfer progress shared by terminal records and transfer lists.
const std = @import("std");
const transfer = @import("manager.zig");

pub fn remainingSeconds(done: u64, total: ?u64, speed: u64) ?u64 {
    const size = total orelse return null;
    if (size == 0 or speed == 0) return null;
    const remaining = size -| done;
    return remaining / speed + @intFromBool(remaining % speed != 0);
}

pub fn remainingLabel(buffer: []u8, seconds: ?u64) []const u8 {
    const value = seconds orelse return "剩余时间待估算";
    if (value < 60) return std.fmt.bufPrint(buffer, "剩余 {d}秒", .{value}) catch "";
    if (value < 3600) return std.fmt.bufPrint(buffer, "剩余 {d}分{d}秒", .{ value / 60, value % 60 }) catch "";
    if (value < 86400) return std.fmt.bufPrint(buffer, "剩余 {d}小时{d}分", .{ value / 3600, value % 3600 / 60 }) catch "";
    return std.fmt.bufPrint(buffer, "剩余 {d}天{d}小时", .{ value / 86400, value % 86400 / 3600 }) catch "";
}

pub fn byteLabel(buffer: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buffer, "{d} B", .{bytes}) catch "";
    if (bytes < 1048576) return std.fmt.bufPrint(buffer, "{d:.1} KiB", .{@as(f64, @floatFromInt(bytes)) / 1024}) catch "";
    if (bytes < 1073741824) return std.fmt.bufPrint(buffer, "{d:.1} MiB", .{@as(f64, @floatFromInt(bytes)) / 1048576}) catch "";
    return std.fmt.bufPrint(buffer, "{d:.1} GiB", .{@as(f64, @floatFromInt(bytes)) / 1073741824}) catch "";
}

pub const CommandStatus = struct {
    state: enum { pending, success, failure },
    text: []const u8,
};

/// Only an actual settled job gets a final command receipt. A queued task,
/// source scan, checksum, pause, or pending cleanup remains a live record.
pub fn commandStatus(buffer: []u8, progress: transfer.Progress, direction: transfer.Direction, destination: []const u8, detail: []const u8) !CommandStatus {
    const settled = progress.job_cleanup == .released;
    const state: @TypeOf(@as(CommandStatus, undefined).state) = if (settled and progress.state == .succeeded) .success else if (settled and (progress.state == .failed or progress.state == .cancelled)) .failure else .pending;
    const phase = if (progress.job_cleanup == .unknown) "清理结果待核实" else if (progress.conflict_waiting) "等待处理同名文件" else if (progress.source_read != null) (if (direction == .upload) "校验源文件" else "读取源文件") else if (progress.verification) |check| switch (check.state) {
        .pending, .reading => "正在校验",
        .repairing => "正在修复校验差异",
        else => phaseLabel(progress, settled),
    } else phaseLabel(progress, settled);
    const done = if (progress.source_read) |read| read.done_bytes else progress.done_bytes;
    const total: ?u64 = if (progress.source_read) |read| read.total_bytes else if (progress.total_bytes == 0 and progress.state != .succeeded) null else progress.total_bytes;
    const speed = if (progress.state == .running) (if (progress.source_read) |read| read.speed_bps else progress.speed_bps) else 0;
    var done_buf: [40]u8 = undefined;
    var total_buf: [40]u8 = undefined;
    var speed_buf: [40]u8 = undefined;
    var eta_buf: [80]u8 = undefined;
    var percent_buf: [20]u8 = undefined;
    const percent = if (total) |size| try std.fmt.bufPrint(&percent_buf, "{d:.0}%", .{if (size > 0) @min(@as(f64, 100), @as(f64, @floatFromInt(done)) * 100 / @as(f64, @floatFromInt(size))) else if (state == .success) @as(f64, 100) else @as(f64, 0)}) else "进度待估算";
    const speed_label = if (speed > 0) try std.fmt.bufPrint(&speed_buf, "{s}/s", .{byteLabel(&total_buf, speed)}) else "速度待估算";
    // speed formatting above borrows total_buf; make the total only after its
    // complete speed label has been copied into speed_buf.
    const total_label = if (total) |size| byteLabel(&total_buf, size) else "大小未知";
    var writer: std.Io.Writer = .fixed(buffer);
    // Phase, size, percentage, rate and remaining time share one receipt line:
    // a dedicated phase line wastes a record row and splits one transfer state
    // into two blocks. The percentage stays next to the byte count it measures.
    try writer.print("{s} · {s} · {s} / {s} · {s}", .{ phase, if (direction == .upload) "上传" else "下载", byteLabel(&done_buf, done), total_label, percent });
    if (state == .pending and progress.state == .running) try writer.print(" · {s} · {s}", .{ speed_label, remainingLabel(&eta_buf, remainingSeconds(done, total, speed)) });
    if (detail.len > 0) try writer.print("\n{s}", .{detail});
    try writer.print("\n{s}：{s}", .{ if (direction == .upload) "远程目录" else "保存目录", destination });
    return .{ .state = state, .text = writer.buffered() };
}

fn phaseLabel(progress: transfer.Progress, settled: bool) []const u8 {
    return switch (progress.state) {
        .queued => if (progress.binding_wait) "正在建立传输连接" else "排队中",
        .running => "传输中",
        .retry_wait => "等待重试",
        .pausing => "正在暂停",
        .paused => "已暂停",
        .succeeded => if (settled) "已完成" else "正在完成传输",
        .failed => if (settled) "传输失败" else "传输失败，正在清理",
        .cancelling => "正在取消",
        .cancelled => if (settled) "已取消" else "正在清理",
    };
}

test "transfer remaining time rounds up and handles unknown zero and overflow" {
    try std.testing.expectEqual(@as(?u64, 3), remainingSeconds(5, 10, 2));
    try std.testing.expectEqual(@as(?u64, 0), remainingSeconds(12, 10, 2));
    try std.testing.expectEqual(@as(?u64, null), remainingSeconds(0, null, 2));
    try std.testing.expectEqual(@as(?u64, null), remainingSeconds(0, 10, 0));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), remainingSeconds(0, std.math.maxInt(u64), 1));
    var buffer: [80]u8 = undefined;
    try std.testing.expectEqualStrings("剩余 1分1秒", remainingLabel(&buffer, 61));
    try std.testing.expectEqualStrings("剩余 1小时1分", remainingLabel(&buffer, 3661));
}

test "transfer command status stays pending through queue progress and cleanup" {
    var p: transfer.Progress = .{ .job = 1, .done_bytes = 0, .total_bytes = 1000, .speed_bps = 0, .state = .queued, .attempt = 0, .retry_at_ms = null, .failure = null };
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqual(.pending, (try commandStatus(&buffer, p, .upload, "/srv", "")).state);
    p.state = .running;
    p.done_bytes = 250;
    p.speed_bps = 100;
    const running = try commandStatus(&buffer, p, .upload, "/srv", "");
    try std.testing.expectEqual(.pending, running.state);
    // One line carries phase, size, percentage, rate and remaining time; the
    // percentage stays attached to the byte count instead of trailing the rate.
    try std.testing.expectEqualStrings("传输中 · 上传 · 250 B / 1000 B · 25% · 100 B/s · 剩余 8秒\n远程目录：/srv", running.text);
    p.source_read = .{ .done_bytes = 500, .total_bytes = 1000, .speed_bps = 200 };
    const reading = try commandStatus(&buffer, p, .download, "/tmp", "");
    try std.testing.expectEqual(.pending, reading.state);
    try std.testing.expectEqualStrings("读取源文件 · 下载 · 500 B / 1000 B · 50% · 200 B/s · 剩余 3秒\n保存目录：/tmp", reading.text);
    p.source_read = null;
    p.state = .paused;
    const paused = try commandStatus(&buffer, p, .upload, "/srv", "");
    try std.testing.expectEqual(.pending, paused.state);
    try std.testing.expect(std.mem.indexOf(u8, paused.text, "已暂停") != null);
    try std.testing.expect(std.mem.indexOf(u8, paused.text, "剩余") == null);
    p.state = .retry_wait;
    try std.testing.expectEqual(.pending, (try commandStatus(&buffer, p, .upload, "/srv", "")).state);
    p.state = .succeeded;
    p.done_bytes = 1000;
    try std.testing.expectEqual(.pending, (try commandStatus(&buffer, p, .upload, "/srv", "")).state);
    p.job_cleanup = .released;
    try std.testing.expectEqual(.success, (try commandStatus(&buffer, p, .upload, "/srv", "")).state);
    p.state = .failed;
    try std.testing.expectEqual(.failure, (try commandStatus(&buffer, p, .upload, "/srv", "连接不可用")).state);
    p.job_cleanup = .awaiting;
    const cleaning = try commandStatus(&buffer, p, .upload, "/srv", "连接不可用");
    try std.testing.expectEqual(.pending, cleaning.state);
    try std.testing.expect(std.mem.indexOf(u8, cleaning.text, "传输失败，正在清理") != null);
    p.job_cleanup = .unknown;
    try std.testing.expectEqual(.pending, (try commandStatus(&buffer, p, .upload, "/srv", "")).state);
    p.job_cleanup = .released;
    p.state = .cancelled;
    try std.testing.expectEqual(.failure, (try commandStatus(&buffer, p, .upload, "/srv", "")).state);
}
