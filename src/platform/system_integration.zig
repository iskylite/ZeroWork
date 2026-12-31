//! AppKit / Carbon system integration boundary; main-thread only.
const std = @import("std");

pub const EventKind = enum(c_int) {
    open_dir = 1,
    open_file = 2,
    open_url = 3,
    toggle_scratchpad = 4,
    clip_scratchpad = 5,
};

pub const Event = struct {
    kind: EventKind,
    payload: []u8,

    pub fn deinit(self: Event, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
    }
};

extern fn zw_sys_start() bool;
extern fn zw_sys_stop() void;
extern fn zw_sys_poll_event(kind_out: *c_int, buf: ?[*]u8, cap: usize, len_out: *usize) bool;
extern fn zw_sys_activate_app() void;
extern fn zw_sys_reveal_in_finder(path_bytes: [*]const u8, path_len: usize) bool;
extern fn zw_sys_open_file(path_bytes: [*]const u8, path_len: usize) bool;
extern fn zw_sys_install_cli(out_path: ?[*]u8, cap: usize, out_len: *usize) bool;
extern fn zw_sys_uninstall_cli() bool;
extern fn zw_sys_cli_status(path_out: ?[*]u8, cap: usize, len_out: *usize) c_int;
extern fn zw_sys_is_bundled_app() bool;
extern fn zw_sys_markdown_default_status(name_out: ?[*]u8, cap: usize, len_out: *usize) c_int;
extern fn zw_sys_set_default_markdown_app() bool;
extern fn zw_sys_refresh_services() bool;
extern fn zw_sys_open_services_settings() bool;
extern fn zw_sys_bootstrap_integration() void;

pub const MarkdownDefaultStatus = struct {
    is_default: bool,
    handler_name: []const u8,
};

pub fn start() bool {
    return zw_sys_start();
}

pub fn stop() void {
    zw_sys_stop();
}

pub fn bootstrapIntegration() void {
    zw_sys_bootstrap_integration();
}

pub fn isBundledApp() bool {
    return zw_sys_is_bundled_app();
}

pub fn markdownDefaultStatus(buffer: []u8) MarkdownDefaultStatus {
    var len: usize = 0;
    const rc = zw_sys_markdown_default_status(buffer.ptr, buffer.len, &len);
    const name = if (len <= buffer.len) buffer[0..len] else "";
    return .{ .is_default = rc == 1, .handler_name = name };
}

pub fn setDefaultMarkdownApp() bool {
    return zw_sys_set_default_markdown_app();
}

pub fn refreshServices() bool {
    return zw_sys_refresh_services();
}

pub fn openServicesSettings() bool {
    return zw_sys_open_services_settings();
}

pub fn cliStatus(buffer: []u8) ?[]const u8 {
    var len: usize = 0;
    if (zw_sys_cli_status(buffer.ptr, buffer.len, &len) != 1) return null;
    return if (len <= buffer.len) buffer[0..len] else null;
}

pub fn uninstallCli() bool {
    return zw_sys_uninstall_cli();
}

pub fn activateApp() void {
    zw_sys_activate_app();
}

pub fn revealInFinder(path: []const u8) bool {
    if (path.len == 0 or @import("builtin").is_test) return false;
    return zw_sys_reveal_in_finder(path.ptr, path.len);
}

pub fn openFile(path: []const u8) bool {
    if (path.len == 0 or @import("builtin").is_test) return false;
    return zw_sys_open_file(path.ptr, path.len);
}

pub fn pollEvent(allocator: std.mem.Allocator) !?Event {
    var stack_buf: [4096]u8 = undefined;
    var kind_raw: c_int = 0;
    var len: usize = 0;
    if (zw_sys_poll_event(&kind_raw, &stack_buf, stack_buf.len, &len)) {
        const kind = std.enums.fromInt(EventKind, kind_raw) orelse return null;
        return .{ .kind = kind, .payload = try allocator.dupe(u8, stack_buf[0..len]) };
    }
    if (len == 0) return null;
    if (len > 512 * 1024) return error.PayloadTooLarge;
    const heap_buf = try allocator.alloc(u8, len);
    errdefer allocator.free(heap_buf);
    if (!zw_sys_poll_event(&kind_raw, heap_buf.ptr, heap_buf.len, &len)) {
        allocator.free(heap_buf);
        return null;
    }
    const kind = std.enums.fromInt(EventKind, kind_raw) orelse {
        allocator.free(heap_buf);
        return null;
    };
    if (len < heap_buf.len) {
        const shrunk = try allocator.dupe(u8, heap_buf[0..len]);
        allocator.free(heap_buf);
        return .{ .kind = kind, .payload = shrunk };
    }
    return .{ .kind = kind, .payload = heap_buf };
}

pub fn installCli(buffer: []u8) ?[]const u8 {
    var len: usize = 0;
    if (!zw_sys_install_cli(buffer.ptr, buffer.len, &len)) return null;
    return if (len <= buffer.len) buffer[0..len] else null;
}
