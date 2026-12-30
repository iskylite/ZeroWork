//! AppKit NSPanel wrapper for the Global Quick Scratchpad; main-thread only.
const ui = @import("ui");

pub const Action = enum(c_int) {
    slot = 1,
    mode = 2,
    archive = 3,
    clear = 4,
    close = 5,
    resign_hide = 6,
    frame_changed = 7,
};

pub const Callback = *const fn (ctx: ?*anyopaque, action: c_int, value: c_int) callconv(.c) void;

extern fn zw_scratchpad_panel_create() ?*anyopaque;
extern fn zw_scratchpad_panel_destroy() void;
extern fn zw_scratchpad_panel_set_callback(ctx: ?*anyopaque, cb: ?Callback) void;
extern fn zw_scratchpad_panel_editor_view() ?*anyopaque;
extern fn zw_scratchpad_panel_show(activate: bool) void;
extern fn zw_scratchpad_panel_hide() void;
extern fn zw_scratchpad_panel_is_visible() bool;
extern fn zw_scratchpad_panel_is_key() bool;
extern fn zw_scratchpad_copy_clipboard(bytes: [*]const u8, len: usize) bool;
extern fn zw_scratchpad_panel_set_mode(mode: c_int) void;
extern fn zw_scratchpad_panel_set_slots(active_slot: u8, occupied_mask: u8) void;
extern fn zw_scratchpad_panel_set_theme(
    dark: bool,
    surface_rgba: u32,
    fg_rgba: u32,
    fg_muted_rgba: u32,
    border_rgba: u32,
    accent_rgba: u32,
    hover_rgba: u32,
    pressed_rgba: u32,
) void;
extern fn zw_scratchpad_panel_get_frame(x: *f64, y: *f64, w: *f64, h: *f64) bool;
extern fn zw_scratchpad_panel_set_frame(x: f64, y: f64, w: f64, h: f64) void;

pub const Theme = struct {
    dark: bool,
    surface: ui.Color,
    fg: ui.Color,
    fg_muted: ui.Color,
    border: ui.Color,
    accent: ui.Color,
    hover: ui.Color,
    pressed: ui.Color,
};

fn packRgba(c: ui.Color) u32 {
    return (@as(u32, c.r) << 24) | (@as(u32, c.g) << 16) | (@as(u32, c.b) << 8) | @as(u32, c.a);
}

pub fn create() bool {
    return zw_scratchpad_panel_create() != null;
}

pub const destroy = zw_scratchpad_panel_destroy;
pub const setCallback = zw_scratchpad_panel_set_callback;
pub const editorView = zw_scratchpad_panel_editor_view;
pub const show = zw_scratchpad_panel_show;
pub const hide = zw_scratchpad_panel_hide;
pub const isVisible = zw_scratchpad_panel_is_visible;
pub const isKey = zw_scratchpad_panel_is_key;
pub fn copyClipboard(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    return zw_scratchpad_copy_clipboard(bytes.ptr, bytes.len);
}
pub const setSlots = zw_scratchpad_panel_set_slots;
pub const getFrame = zw_scratchpad_panel_get_frame;
pub const setFrame = zw_scratchpad_panel_set_frame;

pub fn setMode(mode: u8) void {
    zw_scratchpad_panel_set_mode(@intCast(mode));
}

pub fn setTheme(theme: Theme) void {
    zw_scratchpad_panel_set_theme(
        theme.dark,
        packRgba(theme.surface),
        packRgba(theme.fg),
        packRgba(theme.fg_muted),
        packRgba(theme.border),
        packRgba(theme.accent),
        packRgba(theme.hover),
        packRgba(theme.pressed),
    );
}
