//! Published appearance values. RGBA32 is always 0xRRGGBBAA. The VT owns
//! effective RGB defaults/OSC overrides; selection remains UI decoration.
pub const Theme = struct {
    revision: u64,
    cursor_shape: enum { block, bar, underline } = .block,
    cursor_blinking: bool = true,
    foreground: u32,
    background: u32,
    cursor: u32,
    selection: u32,
    ansi: [16]u32,
    // Presentation-only ink; the VT still owns its runtime color overrides.
    selection_fg: ?u32 = null,
    cursor_text: ?u32 = null,
};
