//! Workspace geometry for 1440×900 and 860×480.
//! Shared dimensions for the already shipped native modules only.
pub const title_height: f32 = 36;
pub const tab_height: f32 = 30;
pub const status_height: f32 = 26;
pub const icon_action: f32 = 24;
pub const input_height: f32 = 32;
pub const card_radius: f32 = @import("app_theme.zig").radius.card_comfortable;
pub const overlay_radius: f32 = @import("app_theme.zig").radius.dialog;
pub const settings_width: f32 = 900;
pub const settings_height: f32 = 640;
pub const settings_inset: f32 = 16;
pub const settings_header: f32 = 60;
pub const settings_sidebar: f32 = 192;
pub const settings_sidebar_compact: f32 = 168;
