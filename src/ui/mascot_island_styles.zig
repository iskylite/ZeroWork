//! The anchored task strip uses the same glass and corner treatment as workspace tools.
const ui = @import("ui");
const theme = @import("app_theme.zig");

pub const body_size: f32 = 44;
pub const slot_size: f32 = 28;
pub const slot_gap: f32 = 4;
pub const rail_padding: f32 = 4;
pub const rail_gap: f32 = 7;
// The workspace shell already has its outer gutter. This is only the
// body/keyboard-focus clearance inside the pane, never a tool reserve.
pub const body_margin: f32 = 6;

/// Sits in the window overlay portal above all workspace overlays (`.overlay`
/// 100..999, including the floating notes card and AI panel) and below modal
/// dialogs/settings (`.dialog` 1000+), toasts (2000+), and tooltips (3000+).
pub const portal_z_index: i16 = 900;

pub fn root() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 }, .right = .{ .px = 0 }, .bottom = .{ .px = 0 } }, .width = .fill(), .height = .fill(), .padding = .{}, .hit_roles = .{ .pointer = false, .scroll = false }, .z_index = portal_z_index };
}

pub fn body() ui.BoxStyle {
    // The PNG carries its own alpha. Do not paint a base plate or material.
    return .{ .position = .absolute, .width = .{ .px = body_size }, .height = .{ .px = body_size }, .padding = .{}, .align_items = .center, .justify = .center, .background = ui.Color.TRANSPARENT, .hit_shape = .{ .rounded_rect = body_size / 2 }, .cursor = .grab, .hit_behavior = .@"opaque" };
}

pub fn logo() ui.BoxStyle {
    return .{ .width = .{ .px = 34 }, .height = .{ .px = 34 }, .padding = .{}, .hit_behavior = .pass_through };
}

pub fn grab() ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = body_size }, .height = .{ .px = body_size }, .padding = .{}, .background = ui.Color.TRANSPARENT, .hit_shape = .{ .rounded_rect = body_size / 2 }, .cursor = .grab, .hit_behavior = .@"opaque" };
}

pub fn rail() ui.BoxStyle {
    const c = theme.current();
    return .{ .position = .absolute, .padding = .{}, .background = c.overlay, .glass = theme.popoverGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover }, .shadow = .{ .offset_y = 4, .blur = 12, .color = c.shadow }, .hit_behavior = .pass_through };
}

pub fn slot() ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = slot_size }, .height = .{ .px = slot_size }, .padding = .{}, .align_items = .center, .justify = .center };
}

pub fn activeDot() ui.BoxStyle {
    const c = theme.current();
    return .{ .position = .absolute, .inset = .{ .right = .{ .px = 0 }, .top = .{ .px = 0 } }, .width = .{ .px = 6 }, .height = .{ .px = 6 }, .padding = .{}, .background = c.ok, .border = .{ .width = 0, .color = c.ok, .radius = 3 }, .z_index = 4, .hit_behavior = .pass_through };
}
