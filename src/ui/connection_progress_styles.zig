//! Native connection attempt, modal and stage row styles.
const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const width: f32 = 640;
pub const normal_height: f32 = 358;
pub const failed_height: f32 = 374;
pub const log_extra_height: f32 = 130;
pub const authentication_height: f32 = 346;
pub const max_hops = 9;

pub fn panel(h: f32, viewport_width: f32) ui.BoxStyle {
    return .{ .width = .{ .px = @min(width, @max(160, viewport_width - 16)) }, .height = .{ .px = h }, .padding = .{}, .gap = 0, .direction = .column, .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .shadow = theme.floatingPaneShadow(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .overflow_hidden = true };
}
pub fn header() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 40 }, .direction = .row, .align_items = .center, .gap = 6, .padding = .{ .left = 12, .right = 12 }, .flex_shrink = 0 };
}
pub fn attemptHeader(compact: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = if (compact) 52 else 56 }, .direction = .row, .align_items = .center, .gap = 12, .padding = .{ .left = if (compact) 18 else 20, .right = if (compact) 18 else 20 }, .flex_shrink = 0 };
}
pub fn body(compact: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .column, .padding = .{ .left = if (compact) 18 else 20, .right = if (compact) 18 else 20, .top = 0, .bottom = if (compact) 12 else 16 }, .gap = 12 };
}
pub fn stack() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 12, .flex_shrink = 0 };
}
pub fn row(h: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = h }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn scroll() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0 };
}
pub fn chainScroll() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .flex_shrink = 0 };
}
pub fn chain(count: usize, available: f32) ui.BoxStyle {
    _ = count;
    _ = available;
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 0, .padding = ui.Padding.all(4), .background = theme.popupInset(), .border = .{ .radius = theme.radius.inset_card, .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0 };
}
pub fn card(selected: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 36 }, .direction = .row, .align_items = .center, .padding = .{ .left = 10, .right = 10 }, .gap = 10, .background = if (selected) theme.popupSelection() else ui.Color.TRANSPARENT, .corner_radius = theme.radius.badge, .border = .{ .radius = theme.radius.badge, .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0 };
}
pub fn footer(compact: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 54 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = if (compact) 18 else 20, .right = if (compact) 18 else 20, .top = 10, .bottom = 10 }, .background = ui.Color.TRANSPARENT, .outline = null, .flex_shrink = 0 };
}
pub fn connector() ui.BoxStyle {
    return .{ .width = .{ .px = 24 }, .height = .{ .px = 52 }, .direction = .column, .align_items = .center, .justify = .center, .gap = 4, .flex_shrink = 0 };
}
pub fn connectorText() ui.TextStyle {
    var result = text(8.5, 400, false);
    result.line_height = 12.0 / 8.5;
    result.text_align = .center;
    return result;
}
pub fn text(size: f32, weight: u16, mono: bool) ui.TextStyle {
    const line: f32 = if (size >= 15) 22 else if (size >= 13) 20 else if (size >= 12) 18 else if (size <= 10) 14 else 16;
    return .{ .font_size = size, .font_weight = weight, .line_height = line / size, .color = if (weight >= 500) theme.current().fg_1 else theme.current().fg_2, .selectable = false, .text_overflow = .ellipsis, .use_monospace_font = mono };
}
pub fn paragraph(size: f32, weight: u16) ui.TextStyle {
    var result = text(size, weight, false);
    result.line_height = (if (size >= 14) @as(f32, 20) else if (size >= 12) @as(f32, 18) else 16) / size;
    result.wrap = .word;
    result.text_overflow = .clip;
    return result;
}
pub fn icon(size: f32) ui.Style {
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 };
}
pub fn chip() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .min_width = 68, .height = .{ .px = 20 }, .direction = .row, .padding = .{ .left = 0, .right = 0 }, .background = ui.Color.TRANSPARENT, .border = .{ .radius = theme.radius.badge, .width = 0, .color = ui.Color.TRANSPARENT }, .align_items = .center, .justify = .end, .flex_shrink = 0 };
}
pub fn attemptLabel() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .min_width = 64, .height = .{ .px = 16 }, .flex_shrink = 0 };
}
pub fn attemptText() ui.TextStyle {
    var result = text(10.5, 400, false);
    result.color = theme.current().fg_3;
    result.text_align = .end;
    result.text_overflow = .clip;
    return result;
}
pub fn notice(failed: bool) ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_height = 66, .padding = .{ .left = 14, .right = 14, .top = 12, .bottom = 12 }, .gap = 4, .direction = .column, .background = if (failed) c.danger.withAlpha(24) else theme.popupInset(), .border = .{ .radius = theme.radius.inset_card, .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0 };
}
pub fn logs() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 124 }, .background = theme.popupInset(), .border = .{ .radius = theme.radius.inset_card, .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0, .overflow_hidden = true };
}
pub fn logContent() ui.BoxStyle {
    var result = stack();
    result.padding = ui.Padding.all(12);
    result.gap = 0;
    return result;
}
pub fn button(w: f32, h: f32, primary: bool) ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .{ .px = w }, .height = .{ .px = h }, .padding = .{}, .background = if (primary) c.action_accent else theme.popupAction(), .corner_radius = theme.radius.control, .border = .{ .radius = theme.radius.control, .width = 0, .color = ui.Color.TRANSPARENT }, .align_items = .center, .justify = .center, .flex_shrink = 0 };
}
pub fn focusRing() ui.FocusRingConfig {
    return .{ .color = ui.Color.TRANSPARENT, .width = 0, .offset = 0 };
}
pub fn ghostHover(pressed: bool) ui.BoxStyle {
    return .{ .background = theme.current().fg_2.withAlpha(if (pressed) 32 else 20) };
}
pub fn actionHover(primary: bool, pressed: bool) ui.BoxStyle {
    const base = if (primary) theme.current().action_accent else theme.popupAction();
    return .{ .background = ui.Color.lerp(base, if (primary or pressed) ui.Color.BLACK else theme.current().fg_2, if (pressed) 0.18 else 0.1) };
}
pub fn iconButton(size: f32) ui.BoxStyle {
    var result = button(size, size, false);
    result.background = ui.Color.TRANSPARENT;
    result.border = .{ .radius = 8, .width = 0, .color = ui.Color.TRANSPARENT };
    result.corner_radius = 8;
    return result;
}
pub fn headerIndicator(failed: bool) ui.BoxStyle {
    const tone = if (failed) theme.current().danger else theme.current().accent;
    return .{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .align_items = .center, .justify = .center, .background = tone.withAlpha(24), .border = .{ .radius = 14, .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0 };
}
pub fn actionText(primary: bool) ui.TextStyle {
    var result = text(12, 500, false);
    result.color = if (primary) theme.widgetTheme(theme.currentName()).tokens.color.button_primary_fg else theme.current().fg_1;
    return result;
}
pub fn authentication() ui.BoxStyle {
    var result = stack();
    result.display = .none;
    return result;
}

// Target identity and state stay separate from the current phase.
pub fn identity() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .flex = 1, .direction = .row, .align_items = .center, .gap = 8 };
}
pub fn targetTitle() ui.TextStyle {
    var result = text(17, 600, false);
    result.line_height = 24.0 / 17.0;
    return result;
}
pub fn stateBadge(failed: bool) ui.BoxStyle {
    const tone = if (failed) theme.current().danger else theme.current().accent;
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = 22 }, .direction = .row, .gap = 5, .padding = .{ .left = 9, .right = 9 }, .align_items = .center, .justify = .center, .background = tone.withAlpha(26), .border = .{ .radius = 11, .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0 };
}
pub fn stateDot(failed: bool) ui.BoxStyle {
    const tone = if (failed) theme.current().danger else theme.current().accent;
    return .{ .width = .{ .px = 6 }, .height = .{ .px = 6 }, .background = tone, .border = .{ .radius = 3 }, .flex_shrink = 0 };
}
pub fn disclosure() ui.BoxStyle {
    return .{ .width = .{ .px = 112 }, .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .justify = .start, .padding = .{ .left = 6, .right = 6 }, .gap = 6, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn copyButton() ui.BoxStyle {
    return .{ .width = .{ .px = 96 }, .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .justify = .center, .gap = 6, .padding = .ZERO, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}

pub fn logRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .flex_shrink = 0, .hit_behavior = .@"opaque" };
}
pub fn diagnosticPanel() ui.BoxStyle {
    return .{ .height = .{ .fit = .{} }, .direction = .column, .padding = ui.Padding.all(12), .gap = 8, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 9, .width = 0 } };
}
