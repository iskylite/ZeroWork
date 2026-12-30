const builtin = @import("builtin");

pub const MoveCallback = *const fn (
    ctx: ?*anyopaque,
    target_window_number: u32,
    local_x: f32,
    local_y: f32,
    screen_x: f32,
    screen_y: f32,
) callconv(.c) void;

pub const EndCallback = *const fn (
    ctx: ?*anyopaque,
    target_window_number: u32,
    local_x: f32,
    local_y: f32,
    screen_x: f32,
    screen_y: f32,
    cancelled: bool,
) callconv(.c) void;

const supported = builtin.os.tag == .macos and !builtin.is_test;

extern fn zw_tab_drag_begin(
    title_utf8: [*]const u8,
    title_len: usize,
    on_move: MoveCallback,
    on_end: EndCallback,
    ctx: ?*anyopaque,
) bool;

extern fn zw_tab_drag_cancel() void;

extern fn zw_window_set_top_left(window_number: u32, screen_x: f32, screen_y: f32) bool;

pub fn begin(title: []const u8, on_move: MoveCallback, on_end: EndCallback, ctx: ?*anyopaque) bool {
    if (!supported) return false;
    return zw_tab_drag_begin(title.ptr, title.len, on_move, on_end, ctx);
}

pub fn cancel() void {
    if (!supported) return;
    zw_tab_drag_cancel();
}

pub fn setWindowTopLeft(window_number: u32, screen_x: f32, screen_y: f32) bool {
    if (!supported) return false;
    return zw_window_set_top_left(window_number, screen_x, screen_y);
}
