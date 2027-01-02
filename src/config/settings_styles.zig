const std = @import("std");
const ui = @import("ui");
pub const theme = @import("../ui/app_theme.zig");
const search_glass = @import("../ui/search_glass.zig");
pub const ButtonStyle = @FieldType(ui.widgets.ControlShellConfig, "style");

/// The settings header stays mounted across page rebuilds. Repaint the public
/// Input shell after a late material/registry publication without replacing
/// its text, selection, focus or native composition client.
pub fn paintSearch(cx: *ui.Cx, input: *const ui.widgets.input.InputResult) void {
    input.state.tokens = cx.tokens;
    input.state.dirty = true;
    search_glass.paint(input.input_container, cx.allocator, input.state.focused);
    input.input_container.markRenderDirty();
}

pub const bindSearch = search_glass.bindInput;

pub const geometry = struct {
    pub const panel_width = @import("../ui/v3_geometry.zig").settings_width;
    pub const panel_height = @import("../ui/v3_geometry.zig").settings_height;
    pub const compact_height: f32 = 432;
    pub const card_padding: f32 = 10;
    pub const header_height: f32 = 52;
    pub const footer_height: f32 = 48;
    pub const content_inset: f32 = 24;
    pub const header_gap: f32 = 10;
    pub const nav_row_height: f32 = 30;
    pub const section_gap: f32 = 6;
    pub const section_spacing: f32 = 16;
    pub const section_padding_x: f32 = 0;
    pub const section_padding_y: f32 = 0;
    pub const section_summary_header: f32 = 56;
    pub const section_title_line: f32 = 18;
    pub const section_icon: f32 = 15;
    pub const section_chevron: f32 = 14;
    pub const card_radius: f32 = theme.radius.inset_card;
    pub const section_radius: f32 = theme.radius.inset_card;
    pub const section_header: f32 = 28;
    pub const row_height: f32 = 44;
    pub const builtin_row_height: f32 = 44;
    pub const icon_button: f32 = 28;
    pub const footer_button: f32 = 30;
    pub const plugin_title_width: f32 = 236;
    pub const plugin_spacer_width: f32 = 24;
    pub const plugin_well_width: f32 = 164;
    pub const plugin_well_height: f32 = 28;
    pub const plugin_notice_icon: f32 = 16;
    pub const control_width: f32 = 180;
    pub const numeric_control_width: f32 = 120;
    pub const control_height: f32 = 28;
    pub const field_gap: f32 = 16;
    pub const help_button: f32 = 22;
    pub const switch_width: f32 = 30;
    pub const switch_height: f32 = 18;
    pub const help_width: f32 = 292;
};

pub fn content(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .padding = .{}, .background = ui.Color.TRANSPARENT, .border = .{ .radius = geometry.card_radius }, .min_width = 0 };
}
pub fn header(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = geometry.header_height }, .direction = .row, .gap = geometry.header_gap, .align_items = .start, .padding = .{ .left = geometry.content_inset, .right = geometry.content_inset, .top = 16, .bottom = 10 }, .flex_shrink = 0 };
}
pub fn footer(_: *const ui.ThemeTokens) ui.BoxStyle {
    var style = header(undefined);
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    style.height = .{ .px = geometry.footer_height };
    style.gap = 8;
    style.align_items = .center;
    style.padding = .{ .left = geometry.content_inset, .right = geometry.content_inset };
    style.border = .{ .side_widths = .{ 1, 0, 0, 0 }, .color = c.border.withAlpha(if (dark) 90 else 120), .radius = 0 };
    return style;
}
pub fn navigationItem(selected: bool) ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    const selected_bg = if (dark)
        ui.Color.WHITE.withAlpha(24)
    else
        ui.Color.lerp(c.overlay, c.fg_2, 0.085).withAlpha(c.overlay.a);
    return .{
        .width = .fill(),
        .height = .{ .px = geometry.nav_row_height },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .justify = .start,
        .gap = 9,
        .padding = .{ .left = 8, .right = 8 },
        .background = if (selected) selected_bg else ui.Color.TRANSPARENT,
        .border = .{ .radius = 8, .width = 0, .color = ui.Color.TRANSPARENT },
        .corner_radius = 8,
    };
}

pub fn navBadgeColor(index: usize) ui.Color {
    return switch (index) {
        0 => ui.Color.hex(0x6B7A66), // 通用
        1 => ui.Color.hex(0x3B82F6), // 界面
        2 => ui.Color.hex(0xA855F7), // 主题
        3 => ui.Color.hex(0x1E2420), // 终端
        4 => ui.Color.hex(0x2E7D5B), // 笔记
        5 => ui.Color.hex(0x64748B), // 快捷键
        6 => ui.Color.hex(0x0EA5E9), // SSH 与网络
        7 => ui.Color.hex(0x10B981), // 文件传输
        8 => ui.Color.hex(0x7C3AED), // AI 模型
        9 => ui.Color.hex(0x4F46E5), // AI 助手
        10 => ui.Color.hex(0x16A34A), // AI 编排
        11 => ui.Color.hex(0xF59E0B), // 技能与 MCP
        12 => ui.Color.hex(0x0D9488), // MCP 服务
        13 => ui.Color.hex(0x06B6D4), // 协议插件
        14 => ui.Color.hex(0xF97316), // 通知
        else => ui.Color.hex(0x6B7280), // 数据与日志
    };
}

pub fn rowDivider(_: *const ui.ThemeTokens) ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    return .{
        .width = .fill(),
        .height = .{ .px = 1 },
        .flex_shrink = 0,
        .background = c.border.withAlpha(if (dark) 90 else 120),
        .hit_behavior = .pass_through,
    };
}

pub fn cardBorder() ui.Border {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    return .{
        .width = 0.75,
        .color = if (dark) ui.Color.WHITE.withAlpha(24) else c.border.withAlpha(115),
        .radius = geometry.section_radius,
    };
}

pub fn navigationHover(selected: bool) ui.BoxStyle {
    return .{
        .background = if (selected) theme.states().selected_hover else interactionHover(),
    };
}

pub fn navigationInk(selected: bool) ui.Color {
    return if (selected) theme.current().fg_1 else secondaryInk();
}
pub fn title(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 14, .font_weight = 700, .line_height = 20.0 / 14.0, .color = theme.current().fg_1 };
}

// Frozen V3 shared fields use 52px minimum rows and 220 × 32px controls;
// the compact panel narrows controls to 210px in the owning layout hook.
pub fn column(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = geometry.section_gap, .flex_shrink = 0, .min_width = 0 };
}
pub fn sectionColumn(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = column(t);
    style.gap = geometry.section_spacing;
    return style;
}
pub fn fieldRow(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = row(t);
    style.gap = geometry.field_gap;
    style.min_width = 0;
    return style;
}
pub fn fieldLabel(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .flex = 1, .min_width = 0, .direction = .column, .align_items = .start, .gap = 3 };
}
pub fn inputFill() ui.Color {
    const base = theme.baseColors();
    return if (theme.currentName() == .dark)
        ui.Color.lerp(base.surface_1.withAlpha(255), ui.Color.WHITE, 0.07).withAlpha(238)
    else
        ui.Color.lerp(base.overlay.withAlpha(255), ui.Color.WHITE, 0.72).withAlpha(248);
}

pub fn inputBorder(focused: bool, invalid: bool) ui.Border {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    return .{
        .width = if (focused or invalid) 1.25 else 0.9,
        .color = if (invalid)
            c.danger
        else if (focused)
            c.accent
        else if (dark)
            ui.Color.WHITE.withAlpha(46)
        else
            theme.baseColors().border.withAlpha(220),
        .radius = 7,
    };
}

pub fn fieldControl(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = geometry.control_width }, .height = .{ .px = geometry.control_height }, .min_width = 0, .padding = .{ .left = 10, .right = 8 }, .background = inputFill(), .border = inputBorder(false, false), .flex_shrink = 0 };
}
pub fn fieldButton() ButtonStyle {
    const border = inputBorder(false, false);
    return .{ .width = .{ .px = geometry.control_width }, .height = .{ .px = geometry.control_height }, .padding = .{ .left = 10, .right = 8 }, .background = inputFill(), .text_color = theme.current().fg_1, .corner_radius = 7, .border_width = border.width, .border_color = border.color, .font_size = 12, .font_weight = 400, .flex_shrink = 0 };
}
pub fn actionControl(danger: bool) ButtonStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    return .{
        .height = .{ .px = 28 },
        .padding = .{ .left = 12, .right = 12 },
        .background = if (dark) ui.Color.WHITE.withAlpha(26) else ui.Color.lerp(c.well.withAlpha(255), c.fg_2.withAlpha(255), 0.10).withAlpha(230),
        .text_color = if (danger) c.danger_ink else c.fg_1,
        .font_size = 12,
        .font_weight = 500,
        .corner_radius = 14,
        .border_width = 0,
        .flex_shrink = 0,
    };
}
pub fn fieldHelpButton() ButtonStyle {
    var style = button(24, false);
    style.background = ui.Color.TRANSPARENT;
    return style;
}
pub fn fieldHelp(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = geometry.help_width }, .max_width = geometry.help_width, .height = .{ .fit = .{} }, .direction = .column, .padding = .{ .left = 10, .right = 10, .top = 8, .bottom = 8 }, .gap = 6, .background = theme.current().overlay, .border = .{ .radius = 8 } };
}
pub fn tuneSelect(result: ui.widgets.SelectResult) void {
    tuneSelectText(result.content_slot);
}
fn tuneSelectText(node: *ui.Node) void {
    if (node.getText()) |old| {
        var text = old;
        text.font_size = 12;
        text.font_weight = 400;
        text.line_height = 18.0 / 12.0;
        text.color = theme.current().fg_1;
        node.setText(text);
    }
    for (node.children.items) |child| tuneSelectText(child);
}
pub fn tuneInput(input: *const ui.widgets.input.InputResult) void {
    input.state.font_size = 12;
    input.state.line_height = 18;
    input.state.dirty = true;
    if (input.state.text_display_node) |node| if (node.getText()) |old| {
        var text = old;
        text.font_size = 12;
        text.line_height = 18.0 / 12.0;
        text.color = theme.current().fg_1;
        node.setText(text);
    };
    // Input's append slot is mounted before settings applies its compact font.
    // Keep units subordinate to the value rather than inheriting the default
    // widget's larger typography. The editable text keeps its own metrics.
    for (input.input_container.children.items) |slot| {
        if (input.state.text_display_node) |display| {
            var ancestor: ?*ui.Node = display;
            var editable = false;
            while (ancestor) |node| : (ancestor = node.parent) {
                if (node == slot) {
                    editable = true;
                    break;
                }
                if (node == input.input_container) break;
            }
            if (editable) continue;
        }
        tuneInputUnit(slot);
    }
}
fn tuneInputUnit(node: *ui.Node) void {
    if (node.getText()) |old| {
        var text = old;
        text.font_size = 11;
        text.font_weight = 400;
        text.line_height = 18.0 / 11.0;
        text.color = theme.current().fg_2;
        node.setText(text);
    }
    for (node.children.items) |child| tuneInputUnit(child);
}
pub fn providerInput(width: f32, height: f32) ui.BoxStyle {
    var style = fieldControl(undefined);
    style.width = if (width > 0) .{ .px = width } else .fill();
    style.height = .{ .px = if (height > 0) height else 28 };
    style.flex = if (width > 0) 0 else 1;
    return style;
}
pub fn providerSelect() ButtonStyle {
    var style = fieldButton();
    style.width = .fill();
    style.height = .{ .px = 28 };
    style.flex = 1;
    return style;
}
pub fn paintSwitch(cx: *ui.Cx, node: *ui.Node, enabled: bool) void {
    const disabled = switchDisabled(node);
    paintSwitchSize(cx, node, enabled, geometry.switch_width, geometry.switch_height, theme.choiceBackground(enabled, disabled), theme.choiceThumb(enabled, disabled));
}
pub fn glassToggle(
    cx: *ui.Cx,
    scope: *ui.Scope,
    checked: *ui.Signal(bool),
    disabled: anytype,
    label_text: []const u8,
    on_change: ui.Handler(bool),
) !*ui.Node {
    const toggle = try ui.widgets.GlassToggle(.{
        .on = checked,
        .disabled = disabled,
        .a11y_label = label_text,
        .on_change = on_change,
    }).mount(scope, cx);
    toggle.wrapper.style.flex_shrink = 0;
    try scope.createEffect(.{ .runtime = toggle.runtime, .theme_changed = try cx.themeSignal(scope) }, struct {
        fn paint(args: anytype) void {
            _ = args.theme_changed.get();
            args.runtime.setPaint(togglePaint(args.runtime.disabled.get()));
        }
    }.paint);
    return toggle.wrapper;
}

pub fn styleGlassSlider(cx: *ui.Cx, scope: *ui.Scope, slider: anytype) !void {
    try scope.createEffect(.{ .runtime = slider.runtime, .theme_changed = try cx.themeSignal(scope) }, struct {
        fn paint(args: anytype) void {
            _ = args.theme_changed.get();
            args.runtime.setPaint(sliderPaint(args.runtime.disabled.get()));
        }
    }.paint);
}
const ControlPaint = ui.widgets.glass_controls.ControlPaint;

fn togglePaint(disabled: bool) ControlPaint {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    const track = if (dark)
        ui.Color.WHITE.withAlpha(if (disabled) 28 else 52)
    else
        ui.Color.lerp(c.border.withAlpha(255), c.fg_2.withAlpha(255), 0.25).withAlpha(if (disabled) 140 else 255);
    const fill = theme.choiceBackground(true, disabled);
    return .{
        .track = track,
        .fill = fill,
        .pressed_fill = fill,
        .thumb = ui.Color.WHITE,
        .active_thumb = ui.Color.WHITE,
        .rim = if (dark) ui.Color.WHITE.withAlpha(42) else ui.Color.BLACK.withAlpha(24),
    };
}

fn sliderPaint(disabled: bool) ControlPaint {
    const palette = theme.states();
    const fill = if (disabled) palette.range_disabled else palette.range_fill;
    const pressed = if (disabled) palette.range_disabled else palette.range_drag;
    const card = theme.settingsCard();
    const ink = theme.actionForeground(card);
    const quiet_rim = ui.Color.lerp(palette.range_track, ink, 0.55);
    const contrast = @import("../ui/theme_states.zig").contrast;
    return .{
        .track = palette.range_track,
        .fill = fill,
        .pressed_fill = pressed,
        .thumb = ui.Color.WHITE,
        .active_thumb = ui.Color.WHITE,
        .rim = if (!ui.a11y.preferences.increaseContrast() and contrast(quiet_rim, card) >= 3) quiet_rim else ink,
        .slider_track_rim_width = 0.75,
    };
}

test "settings glass control contrast across every builtin theme" {
    const contrast = @import("../ui/theme_states.zig").contrast;
    const previous = theme.currentName();
    defer theme.select(previous);
    for (@import("theme_presets.zig").ids) |id| {
        errdefer std.debug.print("settings glass control contrast: {s}\n", .{id});
        theme.selectTokens(@import("theme_registry.zig").builtinTokens(id));
        inline for (.{ false, true }) |disabled| {
            const toggle = togglePaint(disabled);
            const slider = sliderPaint(disabled);
            try std.testing.expectEqual(ui.Color.WHITE, toggle.thumb);
            try std.testing.expectEqual(ui.Color.WHITE, toggle.active_thumb);
            try std.testing.expectEqual(ui.Color.WHITE, slider.thumb);
            try std.testing.expectEqual(ui.Color.WHITE, slider.active_thumb);
            try std.testing.expect(toggle.track.a > 0 and toggle.fill.a > 0);
            try std.testing.expect(contrast(slider.rim, theme.settingsCard()) >= 3);
        }
    }
}
fn switchDisabled(node: *ui.Node) bool {
    return if (node.behavior.interaction.a11y) |a| a.disabled else false;
}
fn paintSwitchSize(cx: *ui.Cx, node: *ui.Node, enabled: bool, width: f32, height: f32, fill: ui.Color, thumb: ui.Color) void {
    node.setStyleInline(cx.allocator, .{ .width = .{ .px = width }, .height = .{ .px = height }, .gap = 0, .padding = ui.Padding.ZERO, .flex_shrink = 0 });
    const track = node.children.items[0];
    const thumb_size = height - 4;
    track.setStyleInline(cx.allocator, .{ .width = .{ .px = width }, .height = .{ .px = height }, .background = fill, .border = .{ .width = 0, .radius = height / 2 } });
    // Pin the thumb to the track's layout coordinates. A translated absolute
    // child can retain its old composite position inside a material overlay.
    track.children.items[0].setStyleInline(cx.allocator, .{ .width = .{ .px = thumb_size }, .height = .{ .px = thumb_size }, .inset = .{ .left = .{ .px = if (enabled) width - thumb_size - 2 else 2 }, .top = .{ .px = 2 } }, .translate_x = 0, .translate_y = 0, .background = thumb, .border = .{ .radius = thumb_size / 2 } });
}
pub fn shortcutGroup(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .height = .{ .px = 32 }, .direction = .row, .align_items = .center, .gap = 4, .flex_shrink = 0 };
}
pub fn shortcutButton(width: f32, compact: bool) ButtonStyle {
    var style = fieldButton();
    style.width = .{ .px = width };
    style.padding = .{ .left = if (compact) 3 else 10, .right = if (compact) 3 else 8 };
    return style;
}
pub fn label(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 500, .line_height = 1.5, .color = theme.current().fg_1 };
}
/// Strengthen supporting copy when the shared settings surface reveals more
/// of the background; leave the opaque theme palette unchanged.
pub fn secondaryInk() ui.Color {
    const c = theme.current();
    return ui.Color.lerp(c.fg_2, c.fg_1, @min(1, theme.materialParameters().transparency / 50));
}
pub fn value(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11.5, .font_weight = 400, .line_height = 17.0 / 11.5, .color = secondaryInk() };
}
pub fn note(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .font_weight = 400, .line_height = 16.0 / 11.0, .color = secondaryInk() };
}
pub fn errorNote(t: *const ui.ThemeTokens) ui.TextStyle {
    var style = note(t);
    style.color = theme.current().danger_ink;
    style.wrap = .word;
    return style;
}
pub fn section(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .padding = .{ .left = geometry.card_padding, .right = geometry.card_padding, .top = geometry.card_padding, .bottom = geometry.card_padding }, .gap = geometry.section_gap, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 0 }, .flex_shrink = 0, .min_width = 0 };
}
pub fn sectionState(expanded: bool) ui.BoxStyle {
    var style = section(undefined);
    style.padding = ui.Padding.all(0);
    style.border = cardBorder();
    style.shadow = if (theme.currentName() == .dark)
        .{ .blur = 0, .color = ui.Color.TRANSPARENT }
    else
        .{ .blur = 6, .offset_y = 1, .color = ui.Color.BLACK.withAlpha(10) };
    _ = expanded;
    style.background = theme.settingsCard();
    style.overflow_hidden = true;
    style.gap = 0;
    return style;
}
pub fn sectionHeading(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .flex = 1, .min_width = 0, .height = .{ .fit = .{} }, .direction = .column, .gap = 2 };
}
pub fn sectionTitle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .min_width = 0, .height = .{ .px = geometry.section_title_line }, .flex_shrink = 0, .font_size = 13, .font_weight = 600 };
}
pub fn summaryHeader(has_summary: bool) ui.BoxStyle {
    var style = sectionHeader(undefined);
    style.border = .{ .width = 0, .color = ui.Color.TRANSPARENT, .radius = 0 };
    style.overflow_hidden = true;
    style.height = .{ .fit = .{} };
    style.min_height = if (has_summary) geometry.section_summary_header else 45;
    style.padding = .{ .left = 16, .right = 16, .top = 16, .bottom = 10 };
    style.gap = 10;
    return style;
}
pub fn sectionIcon(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = geometry.section_icon }, .height = .{ .px = geometry.section_icon }, .flex_shrink = 0, .align_self = .center };
}
pub fn sectionChevron(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = geometry.section_chevron }, .height = .{ .px = geometry.section_chevron }, .flex_shrink = 0 };
}
pub fn sectionHeader(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = geometry.section_header }, .direction = .row, .align_items = .center, .gap = geometry.section_gap, .flex_shrink = 0 };
}
pub fn row(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_height = geometry.row_height, .padding = .{ .top = 8, .bottom = 8 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn notice(_: *const ui.ThemeTokens) ui.BoxStyle {
    var style = row(undefined);
    style.height = .{ .px = geometry.section_header };
    return style;
}
pub fn button(size: f32, primary: bool) ButtonStyle {
    const colors = theme.current();
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .padding = .ZERO, .background = if (primary) colors.action_accent else colors.surface_2, .text_color = if (primary) theme.actionForeground(theme.current().action_accent) else colors.fg_2, .corner_radius = if (primary) 8 else 7, .border_width = 0 };
}
pub fn textButton() ButtonStyle {
    return .{ .height = .{ .px = geometry.section_header }, .padding = .{ .left = 8, .right = 8 }, .background = theme.current().surface_2, .text_color = theme.current().fg_2, .corner_radius = 7, .border_width = 0, .font_size = 11.5, .font_weight = 400 };
}
pub fn footerButton() ButtonStyle {
    var style = textButton();
    style.height = .{ .px = 28 };
    style.min_width = 72;
    style.padding = .{ .left = 14, .right = 14 };
    style.corner_radius = 14;
    style.font_size = 12;
    style.font_weight = 500;
    style.gap = 6;
    style.background = quietControl();
    style.text_color = theme.current().fg_3;
    return style;
}

fn quietControl() ui.Color {
    const c = theme.current();
    return if (theme.currentName() == .dark) theme.states().control else ui.Color.lerp(c.overlay, c.fg_2, 0.066).withAlpha(c.overlay.a);
}

pub fn buttonHover() ButtonStyle {
    return .{ .background = theme.states().hover };
}

/// Use a light or dark translucent wash for hover so the feedback stays
/// legible even when a wallpaper changes the window's apparent background.
pub fn interactionHover() ui.Color {
    const c = theme.current();
    const dark = @as(u32, c.app.r) * 299 + @as(u32, c.app.g) * 587 + @as(u32, c.app.b) * 114 < 128000;
    return (if (dark) ui.Color.WHITE else ui.Color.BLACK).withAlpha(16);
}
/// Card hover sits under row text, so a bright accent at a fixed low alpha can
/// wash the ink out. Walk the wash toward the card until fg_2 stays readable.
pub fn cardHover() ui.Color {
    const states = @import("../ui/theme_states.zig");
    const c = theme.current();
    const card = theme.patchPaint(theme.settingsCard().withAlpha(theme.layerAlpha(2)), c.overlay.withAlpha(255));
    // Hover must lift the card and keep both inks readable on the result.
    var alpha: u16 = 32;
    while (alpha > 0) : (alpha -= 2) {
        const wash = c.accent.withAlpha(@intCast(alpha));
        const paint = theme.patchPaint(wash, card);
        if (states.contrast(paint, card) >= 1.05 and
            states.contrast(paint, c.fg_1) >= states.text_min and
            states.contrast(paint, c.fg_2) >= states.text_min) return wash;
    }
    return c.accent.withAlpha(0);
}
/// Selection must stay visible at the alpha it actually renders with, not only
/// at full opacity: the materialized coat is composited over the page parent
/// and raised until it clears the selected-state contrast floor.
pub fn selectionBackground(hovered: bool) ui.Color {
    const states = @import("../ui/theme_states.zig");
    const c = theme.current();
    const parent = c.overlay.withAlpha(255);
    const dark = theme.currentName() == .dark;
    const accent = (if (dark) c.accent else c.action_accent).withAlpha(255);
    const alpha: u8 = if (dark) c.tab_on.a else c.overlay.a;
    // The role alpha caps how much of the accent can survive compositing, so a
    // low tab_on/overlay alpha cannot reach the selected floor no matter how
    // strong the fill is. The ladder therefore solves both the fill and, when
    // needed, the alpha: what the user sees is the composite, and that is what
    // must clear the floor.
    const selected = fillStep(parent, accent, alpha, parent, parent, states.selected_min * 1.02);
    if (!hovered) return selected;
    // Both coats render over the page, so hover must clear the selected coat
    // *as painted on the page*, not as a stack the user never sees.
    const selected_paint = theme.patchPaint(selected, parent);
    return fillStep(selected, accent, @max(alpha, selected.a), parent, selected_paint, states.selected_hover_min * 1.02);
}

/// Walk the fill from `start` toward `toward` until its composite over `over`
/// clears `floor` against `reference`. Judging the composite is what keeps the
/// rendered coat distinguishable at its real material alpha.
fn fillStep(start: ui.Color, toward: ui.Color, alpha: u8, over: ui.Color, reference: ui.Color, floor: f64) ui.Color {
    const contrast = @import("../ui/theme_states.zig").contrast;
    // Both inks land on this coat (row label and secondary detail), so the
    // search has to keep the stricter of the two readable.
    const primary = theme.current().fg_1;
    const secondary = theme.current().fg_2;
    const text_floor = @import("../ui/theme_states.zig").text_min;
    var level = alpha;
    while (true) {
        // Try both directions: toward the accent for a tinted selection, and
        // toward the page for one that keeps its ink readable. A bright accent
        // can satisfy visibility while destroying the text, so neither
        // direction alone is always valid.
        var t: f32 = 0.06;
        while (t <= 1) : (t += 0.02) {
            for ([_]f32{ t, -t }) |signed| {
                var candidate = ui.Color.lerp(start, toward, @max(signed, 0));
                if (signed < 0) candidate = ui.Color.lerp(start, over, -signed);
                candidate.a = level;
                const paint = theme.patchPaint(candidate, over);
                if (contrast(paint, reference) >= floor and
                    contrast(paint, primary) >= text_floor and contrast(paint, secondary) >= text_floor) return candidate;
            }
        }
        // Saturating the fill did not clear the floor: raise the coat instead.
        if (level >= 255) break;
        level = @intCast(@min(255, @as(u16, level) + 16));
    }
    var fallback = ui.Color.lerp(start, toward, 1);
    fallback.a = level;
    return fallback;
}
pub fn selectionHover(selected: bool) ui.BoxStyle {
    return .{ .background = if (selected) selectionBackground(true) else interactionHover() };
}

// Protocol-planning facts share the Figma row geometry without turning a
// not-yet-released version/ABI or example value into an editable Config field.
pub fn pluginTag(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .height = .{ .px = 22 }, .min_width = 42, .padding = .{ .left = 8, .right = 8 }, .background = theme.current().surface_2, .border = .{ .width = 0, .radius = 6 }, .flex_shrink = 0 };
}
pub fn pluginTagLabel(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10.5, .font_weight = 500, .line_height = 15.0 / 10.5, .color = theme.current().fg_2 };
}
pub fn pluginHeaderTitle(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = geometry.plugin_title_width }, .flex = 0, .flex_shrink = 1, .min_width = 0, .font_size = 12, .font_weight = 500 };
}
pub fn pluginCardDepth(_: *const ui.ThemeTokens) ui.BoxStyle {
    // DESIGN_STANDARDS §3.3 shadow-2. Keep the native shadow primitive;
    // Figma's five editable falloff shapes are a visual approximation of it.
    const dark = theme.currentName() == .dark;
    return .{ .shadow = .{ .blur = if (dark) 4 else 3, .offset_y = 1, .color = theme.current().shadow.withAlpha(if (dark) 89 else 13) } };
}
pub fn pluginPermissionLabel(t: *const ui.ThemeTokens) ui.TextStyle {
    var style = label(t);
    style.font_size = 11.5;
    style.line_height = 18.0 / 11.5;
    return style;
}
pub fn pluginHeaderSpacer(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = geometry.plugin_spacer_width }, .height = .{ .px = 1 }, .flex_shrink = 0 };
}
pub fn pluginHeaderSummary(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .flex = 1, .min_width = 0, .font_size = 10.5, .font_weight = 400 };
}
pub fn pluginField(_: *const ui.ThemeTokens) ui.BoxStyle {
    var style = row(undefined);
    style.gap = geometry.section_gap;
    return style;
}
pub fn pluginReadOnlyWell(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{
        .width = .{ .px = geometry.plugin_well_width },
        .height = .{ .px = geometry.plugin_well_height },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .gap = geometry.section_gap,
        .padding = .{ .left = 10, .right = 8 },
        .background = theme.current().well,
        .border = .{ .radius = 8 },
    };
}
pub fn pluginReadOnlyValue(t: *const ui.ThemeTokens) ui.TextStyle {
    var style = value(t);
    style.color = theme.current().fg_1;
    return style;
}

pub const PluginNoticeTone = enum { neutral, danger, warning, accent };
pub fn pluginNoticeIconColor(tone: PluginNoticeTone) ui.Color {
    const c = theme.current();
    return switch (tone) {
        .neutral => c.fg_2,
        .danger => c.danger,
        .warning => c.warn,
        .accent => c.accent,
    };
}
pub fn pluginNoticeText(tone: PluginNoticeTone) ui.TextStyle {
    var style = note(undefined);
    const c = theme.current();
    style.color = switch (tone) {
        .neutral => c.fg_2,
        .danger => c.danger_ink,
        .warning => c.warn_ink,
        .accent => c.accent_ink,
    };
    return style;
}

pub fn sectionSummary(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11.5, .font_weight = 400, .line_height = 17.0 / 11.5, .color = secondaryInk(), .wrap = .word };
}

// Frozen V3 model row and native dialog layout.
pub fn modelListRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 60 }, .direction = .row, .align_items = .center, .gap = 10, .padding = .{ .left = 10, .right = 10, .top = 10, .bottom = 10 }, .background = theme.current().well, .border = .{ .radius = 8 }, .flex_shrink = 0, .min_width = 0 };
}
pub fn modelDialogHeader() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 67 }, .direction = .row, .align_items = .center, .padding = .{ .left = 20, .right = 20, .top = 16, .bottom = 10 }, .flex_shrink = 0 };
}
pub fn modelDialogContent() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 16, .padding = .{ .left = 20, .right = 20, .top = 5, .bottom = 18 }, .flex_shrink = 0 };
}
pub fn modelDialogFooter() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 55 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 20, .right = 20, .top = 11, .bottom = 16 }, .flex_shrink = 0 };
}
pub fn modelDialogButton(primary: bool) ButtonStyle {
    var style = textButton();
    style.width = .{ .px = 88 };
    style.height = .{ .px = 28 };
    style.font_size = 12;
    style.font_weight = 500;
    style.background = if (primary) theme.current().action_accent else theme.current().well;
    style.text_color = if (primary) theme.actionForeground(theme.current().action_accent) else theme.current().fg_1;
    return style;
}
pub fn modelCapabilities() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 0, .padding = ui.Padding.all(12), .background = theme.current().surface_2, .border = .{ .radius = 9 }, .flex_shrink = 0 };
}
pub fn modelCapabilityRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 42 }, .direction = .row, .align_items = .center, .flex_shrink = 0 };
}

/// Keep stock control labels on the application's theme after its style bindings settle.
/// Interaction, focus and checked state remain owned by the native widget.
pub fn paintControlText(node: *ui.Node) void {
    if (node.getText()) |text| if (!@import("std").meta.eql(text.color, theme.current().fg_1)) node.setTextColor(theme.current().fg_1);
    for (node.children.items) |child| paintControlText(child);
}

pub fn blockTitle(t: *const ui.ThemeTokens) ui.TextStyle {
    return title(t);
}
pub fn modelCapabilityHeading() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 26 }, .margin = .{ .bottom = 0 }, .padding = .{ .bottom = 5 }, .border = .{ .width = 0, .color = ui.Color.TRANSPARENT }, .flex_shrink = 0 };
}
pub fn modelEffortBody() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 8, .padding = ui.Padding.all(10), .background = theme.current().well, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn modelEffortOption() ui.BoxStyle {
    return .{ .width = .fill(), .min_width = 0, .height = .{ .px = 30 }, .padding = .{ .left = 8, .right = 8 }, .gap = 8, .align_items = .center, .background = theme.current().surface_2, .border = .{ .radius = 6 }, .flex_shrink = 0 };
}
