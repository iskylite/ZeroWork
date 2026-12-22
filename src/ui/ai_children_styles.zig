//! Child list and dialog share the application's current theme tokens.
const ui = @import("ui");
const theme = @import("app_theme.zig");
pub fn popup(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .background = theme.current().overlay, .glass = theme.popoverGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover }, .padding = ui.Padding.all(8), .shadows = ui.ShadowList.of(&.{theme.floatingShadow()}) };
}
pub const empty_panel_width: f32 = 180;

pub fn panelWidth(viewport: ui.Size) f32 {
    return if (viewport.width < 1000) 360 else 560;
}

pub fn panel(tokens: *const ui.ThemeTokens, viewport: ui.Size) ui.BoxStyle {
    return panelSized(tokens, viewport, false);
}

pub fn panelSized(tokens: *const ui.ThemeTokens, viewport: ui.Size, empty: bool) ui.BoxStyle {
    var result = popup(tokens);
    const width = if (empty) @min(empty_panel_width, panelWidth(viewport)) else panelWidth(viewport);
    result.width = .{ .px = width };
    result.min_width = width;
    result.max_width = width;
    return result;
}

pub fn panelBody(viewport: ui.Size, has_stall: bool, has_footer: bool) ui.BoxStyle {
    const banner_space: f32 = if (has_stall) 38 else 0;
    const footer_space: f32 = if (has_footer) 34 else 0;
    const limit = @min(352, @max(96, viewport.height - 210 - banner_space - footer_space));
    return .{ .width = .fill(), .height = .{ .fit = .{ .max = limit } }, .max_height = limit, .min_height = 0 };
}

/// Child row: the approval face is part of the style, not an imperative
/// setBackground, so the ghost recipe cannot erase it on hover.
pub fn childRow(approval: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 52 }, .direction = .row, .justify = .start, .align_items = .center, .padding = ui.Padding.all(10), .gap = 10, .flex_shrink = 0, .border = .{ .radius = 8 }, .background = if (approval) theme.popupSelection() else theme.popupAction() };
}

pub fn verificationFooter() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 32 }, .flex_shrink = 0, .direction = .row, .align_items = .center, .padding = .{ .left = 8, .right = 8 }, .background = theme.popupSelection(), .border = .{ .radius = 8 } };
}

pub fn page(gap: f32) ui.BoxStyle {
    return .{ .width = .fill(), .direction = .column, .gap = gap, .flex_shrink = 0 };
}

pub fn timelineCard(summary: bool) ui.BoxStyle {
    var result = page(2);
    result.padding = ui.Padding.all(8);
    result.border = .{ .radius = 8 };
    result.background = if (summary) theme.popupSelection() else theme.popupAction();
    return result;
}

pub fn graphNode(x: f32, y: f32, width: f32, tint: ui.Color) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = x - width / 2 }, .top = .{ .px = y - 14 } }, .width = .{ .px = width }, .height = .{ .px = 28 }, .padding = .{}, .direction = .row, .justify = .center, .align_items = .center, .background = theme.current().overlay, .border = .{ .width = 1, .radius = 14, .color = tint } };
}

pub fn name(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 600, .color = theme.current().fg_1, .text_overflow = .ellipsis };
}
pub fn secondary(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .color = theme.current().fg_2, .text_overflow = .ellipsis };
}
pub fn detail(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .color = theme.current().fg_2, .wrap = .word };
}
pub fn status(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .color = theme.current().accent };
}

pub fn settings(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .direction = .column, .padding = .{}, .overflow_hidden = true, .shadow = theme.floatingPaneShadow() };
}

pub fn settingsBody(viewport_height: f32) ui.BoxStyle {
    const limit = @max(80, @min(300, viewport_height - 136));
    return .{ .width = .fill(), .height = .{ .fit = .{ .max = limit } }, .max_height = limit, .min_height = 0, .flex_shrink = 0 };
}
pub fn settingsContent(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .padding = .{ .left = 12, .right = 12, .top = 2, .bottom = 12 }, .gap = 8, .flex_shrink = 0 };
}
pub fn settingsRow(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .min_height = 28, .direction = .row, .align_items = .center, .gap = 12, .flex_shrink = 0 };
}
pub fn settingLabel(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 500, .color = theme.current().fg_1, .text_overflow = .ellipsis };
}
pub fn divider(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 1 }, .background = theme.current().border, .flex_shrink = 0 };
}
pub fn settingsFooter(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 40 }, .direction = .row, .align_items = .center, .justify = .end, .padding = .{ .left = 12, .right = 12 }, .border_top_width = 1, .border_top_color = theme.current().border, .flex_shrink = 0 };
}
