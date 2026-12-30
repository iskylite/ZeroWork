const ui = @import("ui");
const theme = @import("app_theme.zig");

pub const height: f32 = 24;
pub const gap: f32 = 3;
pub const title_font: f32 = 12;
pub const title_weight: u16 = 500;
pub const title_height: f32 = 16;
/// Compact insets keep the title's left edge at 28pt: the 14pt icon slot sits
/// at 10pt, so every compressed tab still leads with its type icon.
pub const icon_left: f32 = 10;
pub const group_icon_left: f32 = 8;
pub const title_left: f32 = 28;
pub const group_title_left: f32 = 38;
/// The close control keeps a fixed 26pt reserve, so the title slot never
/// reflows when that control appears on hover or stays softly visible on the
/// active tab.
pub const title_reserve: f32 = 26;
pub const active_close_idle_opacity: f32 = 0.6;
pub const title_top: f32 = (height - title_height) / 2;
pub const separator_height: f32 = 12;
pub const attention_border_width: f32 = 0;
/// One bounce burst is 480ms; an unread background tab repeats the burst every
/// 1600ms until its content is actually read. Repeating the *presentation* of
/// one real unread fact must never publish a second activity event, system
/// notification, or menu-bar count.
pub const attention_duration_ms: f64 = 480;
pub const attention_period_ms: f64 = 1600;
pub fn attentionOffset(elapsed_ms: f64) f32 {
    const phase = @mod(@max(0, elapsed_ms), attention_period_ms);
    if (phase >= attention_duration_ms) return 0;
    const amplitude: f64 = if (phase < 240) 3 else 1.5;
    return @floatCast(-amplitude * @sin(@mod(phase, 240) / 240 * @import("std").math.pi));
}
pub const picker_width: f32 = 420;
pub const picker_height: f32 = 256;
pub const picker_padding: f32 = 16;
pub const picker_row_height: f32 = 44;
pub const rename_width: f32 = 320;
pub const rename_height: f32 = 152;
pub const field_height: f32 = 32;

pub fn strip() ui.BoxStyle {
    return .{ .height = .{ .px = height }, .direction = .row, .align_items = .center, .gap = gap, .flex_shrink = 0 };
}
/// The recessed track is translucent. Only the selected tab has a rim
/// and an optical highlight, without a second backdrop sample.
pub fn tab(width: f32, active: bool, _: bool) ui.BoxStyle {
    const background = tabBackground(active, false);
    const lens = active and darkLens();
    const dark = theme.currentName() == .dark;
    return .{
        .cursor = .default,
        .width = .{ .px = width },
        .height = .{ .px = height },
        .direction = .row,
        .align_items = .center,
        .background = background,
        .gradient = if (lens) .{ .from = if (theme.windowActive()) lens_top else ui.Color.lerp(background, lens_top, 0.5), .to = background, .direction = .vertical } else null,
        .glass = null,
        .border = if (active)
            .{ .width = 0.5, .radius = height / 2, .color = if (dark) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(22) }
        else
            .{ .width = 0, .radius = height / 2, .color = ui.Color.TRANSPARENT },
        .outline = .{ .width = 0, .color = ui.Color.TRANSPARENT },
        .inset_shadows = null,
        .inset_shadow = if (active) .{ .blur = 0.75, .offset_y = 0.5, .color = ui.Color.WHITE.withAlpha(if (dark) 20 else 80) } else null,
        .shadow = if (active and theme.windowActive()) .{ .blur = 4.0, .offset_y = 1.0, .color = ui.Color.BLACK.withAlpha(if (dark) 72 else 18) } else null,
        .flex_shrink = 0,
    };
}

const lens_top = ui.Color.hex(0x555960);
fn darkLens() bool {
    return theme.isDefaultDark() and theme.surfaceStyle() != .use_theme and !ui.a11y.preferences.increaseContrast();
}

fn capsuleSurface() ui.Color {
    return theme.patchPaint(@import("shell_styles.zig").tabCapsuleCoat(), theme.current().app.withAlpha(255));
}

pub fn tabBackground(active: bool, hot: bool) ui.Color {
    const c = theme.current();
    if (active) {
        if (theme.currentName() == .dark) {
            return theme.patchPaint(c.tab_on.withAlpha(if (theme.windowActive()) 248 else 211), capsuleSurface());
        }
        return if (theme.windowActive())
            ui.Color.lerp(theme.baseColors().terminal.withAlpha(255), ui.Color.WHITE, 0.78).withAlpha(250)
        else
            ui.Color.lerp(theme.baseColors().terminal.withAlpha(255), ui.Color.WHITE, 0.45).withAlpha(224);
    }
    return if (hot) theme.states().hover else ui.Color.TRANSPARENT;
}

test "workspace shell selected tab follows light material and retains dark fill" {
    const testing = @import("std").testing;
    const previous = theme.currentName();
    defer theme.select(previous);
    const style = theme.surfaceStyle();
    const density = theme.density();
    const active = theme.windowActive();
    defer theme.setSurfacePreferences(style, density, active);

    for ([_]theme.Name{ .sauber, .light, .dark }) |name| {
        theme.select(name);
        for ([_]bool{ true, false }) |focused| {
            theme.setSurfacePreferences(.blend_theme, density, focused);
            const c = theme.current();
            const expected = if (name == .dark)
                theme.patchPaint(c.tab_on.withAlpha(if (focused) 248 else 211), capsuleSurface())
            else if (focused)
                ui.Color.lerp(theme.baseColors().terminal.withAlpha(255), ui.Color.WHITE, 0.78).withAlpha(250)
            else
                ui.Color.lerp(theme.baseColors().terminal.withAlpha(255), ui.Color.WHITE, 0.45).withAlpha(224);
            const selected = tab(120, true, false);
            try testing.expectEqual(expected, selected.background.?);
            try testing.expectEqual(@as(f32, 0.5), selected.border.?.width);
            try testing.expectEqual(@as(f32, 0), selected.outline.?.width);
            try testing.expect(selected.inset_shadows == null);
            try testing.expectEqual(@as(u8, if (name == .dark) 20 else 80), selected.inset_shadow.?.color.a);
        }
    }
}

pub fn titleLeft(is_group: bool) f32 {
    return if (is_group) group_title_left else title_left;
}
pub fn titleWidth(width: f32) f32 {
    return @max(0, width - title_left - title_reserve);
}
pub fn groupTitleWidth(width: f32) f32 {
    return @max(0, width - group_title_left - title_reserve);
}

/// Quiet 1pt divider between two adjacent inactive segments. It is drawn in
/// the strip gap, never against the selected segment.
pub fn separator() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = -gap / 2 - 0.5 }, .top = .{ .px = (height - separator_height) / 2 } }, .width = .{ .px = 1 }, .height = .{ .px = separator_height }, .background = theme.current().fg_1.withAlpha(26), .hit_behavior = .pass_through, .flex_shrink = 0 };
}

/// Keep user-assigned color in the title; selection belongs to the fill.
pub fn titleInk(custom: ?u32, active: bool) ui.Color {
    const c = theme.current();
    const color = custom orelse return if (active) c.fg_1 else if (darkLens()) ui.Color.hex(0xced4dc) else c.fg_2;
    const surface = capsuleSurface();
    const selected = if (darkLens()) lens_top else tabBackground(true, false);
    const hovered = theme.patchPaint(tabBackground(false, true), surface);
    return theme.patchInk(ui.Color.hex(@intCast(color)), &.{ surface, selected, hovered });
}

pub fn closeInk(active: bool) ui.Color {
    if (!darkLens()) return theme.current().fg_3;
    if (active) return theme.patchInk(ui.Color.hex(0xc0c6cf), &.{lens_top});
    const track = capsuleSurface();
    return theme.patchInk(ui.Color.hex(0xa6adb7), &.{ track, theme.patchPaint(tabBackground(false, true), track) });
}

pub fn closeOpacity(active: bool, hot: bool) f32 {
    if (hot) return 1;
    return if (active) active_close_idle_opacity else 0;
}

pub fn title() ui.TextStyle {
    return .{ .font_size = title_font, .font_weight = title_weight, .color = theme.current().fg_1, .line_height = title_height / title_font, .text_overflow = .ellipsis, .selectable = false };
}
pub fn iconSlot() ui.BoxStyle {
    return .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .position = .absolute, .inset = .{ .left = .{ .px = icon_left }, .top = .{ .px = (height - 14) / 2 } }, .align_items = .center, .justify = .center, .flex_shrink = 0 };
}
pub fn groupIconSlot() ui.BoxStyle {
    return .{ .width = .{ .px = 26 }, .height = .{ .px = 16 }, .position = .absolute, .inset = .{ .left = .{ .px = group_icon_left }, .top = .{ .px = (height - 16) / 2 } }, .align_items = .center, .justify = .center, .flex_shrink = 0 };
}
pub fn close(width: f32) ui.BoxStyle {
    return .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .position = .absolute, .inset = .{ .left = .{ .px = width - 22 }, .top = .{ .px = (height - 18) / 2 } }, .corner_radius = 9, .padding = ui.Padding.ZERO, .align_items = .center, .justify = .center, .gap = 0, .border = .{ .radius = 9 }, .flex_shrink = 0 };
}
pub fn control(width: f32) ui.BoxStyle {
    return .{ .width = .{ .px = width }, .height = .{ .px = 24 }, .padding = .{}, .border = .{ .radius = 6 }, .flex_shrink = 0 };
}
pub fn panel() ui.BoxStyle {
    const c = theme.current();
    return .{ .direction = .column, .padding = .{ .left = picker_padding, .right = picker_padding, .top = picker_padding, .bottom = picker_padding }, .gap = 8, .background = c.overlay, .glass = theme.popoverGlass(), .border = .{ .width = 0, .color = c.border, .radius = theme.radius.popover }, .shadow = .{ .blur = 32, .offset_y = 12, .color = c.shadow }, .overflow_hidden = true };
}
pub fn pickerRow(selected: bool) ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .fill(), .height = .{ .px = picker_row_height }, .direction = .row, .align_items = .center, .padding = .{ .left = 12, .right = 12, .top = 5, .bottom = 5 }, .gap = 10, .background = if (selected) theme.popupSelection() else ui.Color.TRANSPARENT, .border = .{ .width = 0, .color = if (selected) c.accent else c.border, .radius = 7 }, .flex_shrink = 0 };
}
pub fn field() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = field_height }, .background = theme.popupInset(), .border = .{ .width = 0, .color = ui.Color.TRANSPARENT, .radius = 7 } };
}
pub fn smallText() ui.TextStyle {
    return .{ .font_size = 10, .color = theme.current().fg_2, .line_height = 1.4, .selectable = false };
}

pub fn tuneInput(input: *ui.widgets.input.InputResult) void {
    input.state.font_size = 12;
    input.state.line_height = 18;
    input.state.char_width = 7.2;
    input.state.dirty = true;
    if (input.state.text_display_node) |node| if (node.getText()) |text| {
        var next = text;
        next.font_size = 12;
        next.line_height = 1.5;
        node.setText(next);
    };
}

pub fn renameDialog(has_error: bool) ui.BoxStyle {
    return .{ .width = .{ .px = rename_width }, .height = .{ .px = rename_height + @as(f32, if (has_error) 32 else 0) }, .padding = ui.Padding.all(0), .background = theme.current().overlay, .glass = theme.popoverGlass(), .border = .{ .radius = theme.radius.popover }, .shadow = .{ .offset_y = 12, .blur = 24, .color = theme.current().shadow }, .overflow_hidden = true };
}
pub fn renameBody() ui.BoxStyle {
    return .{ .padding = ui.Padding.all(0), .width = .fill(), .height = .fill(), .direction = .column, .gap = 0 };
}
pub fn renameContent() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .gap = 16, .padding = .{ .left = 16, .right = 16, .top = 6, .bottom = 16 } };
}
pub fn renameActions() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .margin = .{ .top = 8 }, .direction = .row, .justify = .end, .gap = 8, .flex_shrink = 0 };
}
pub fn renameHeader() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 46 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 16, .right = 16 }, .flex_shrink = 0 };
}
pub fn renameTitle() ui.TextStyle {
    return .{ .font_size = 13, .font_weight = 600, .line_height = 20.0 / 13.0, .color = theme.current().fg_1 };
}
pub fn renameIcon() ui.Style {
    return .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 };
}
pub fn renameClose() ui.BoxStyle {
    return .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .padding = ui.Padding.all(0), .border = .{ .radius = 8 }, .flex_shrink = 0 };
}
pub fn renameField() ui.BoxStyle {
    var value = field();
    value.border = .{ .width = 0, .color = ui.Color.TRANSPARENT, .radius = 8 };
    return value;
}
pub fn renameLabel() ui.TextStyle {
    return .{ .font_size = 11, .font_weight = 500, .color = theme.current().fg_2, .line_height = 16.0 / 11.0 };
}
pub fn renameHint() ui.TextStyle {
    return .{ .font_size = 11, .color = theme.current().fg_2, .line_height = 16.0 / 11.0, .selectable = false };
}
pub fn renameButton(width: f32) ui.BoxStyle {
    return .{ .width = .{ .px = width }, .height = .{ .px = 28 }, .padding = .{}, .font_size = 12, .border = .{ .radius = 7 } };
}
pub fn repaintRename(root: *ui.Node, previous: theme.Colors) void {
    root.setBackground(remapRename(root.getBackground(), previous));
    if (root.getText()) |value| root.setTextColor(theme.remapUiInk(value.color, previous));
    if (root.getIcon()) |value| _ = root.setTint(theme.remapUiInk(value.tint, previous));
    if (root.getImage()) |value| _ = root.setTint(theme.remapUiInk(value.tint, previous));
    for (root.children.items) |child| repaintRename(child, previous);
}
fn remapRename(value: ui.Color, previous: theme.Colors) ui.Color {
    const next = theme.current();
    inline for (@typeInfo(theme.Colors).@"struct".field_names) |role| if (ui.Color.eql(value, @field(previous, role))) return @field(next, role);
    return value;
}

pub fn dragGap() ui.BoxStyle {
    const tint = ui.Color.hex(0x1883f9);
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } }, .height = .{ .px = height }, .background = tint.withAlpha(48), .border = .{ .color = tint, .radius = height / 2, .width = 1.8 }, .hit_behavior = .pass_through };
}

// Figma 259:240992 / 259:240997: group identity tint and marker.
pub fn groupTint(color: ui.Color) ui.Color {
    return color.withAlpha(20);
}
pub fn groupMarker(color: ui.Color) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 6 }, .top = .{ .px = (height - 5) / 2 } }, .width = .{ .px = 5 }, .height = .{ .px = 5 }, .background = color, .border = .{ .radius = 2.5 }, .flex_shrink = 0, .hit_behavior = .pass_through };
}

// V3 #tooltip: independent floating content, max-width300, inset7/10, radius7.
pub fn tooltip() ui.BoxStyle {
    return .{ .width = .{ .fit = .{ .max = 300 } }, .max_width = 300, .padding = .{ .left = 10, .right = 10, .top = 7, .bottom = 7 }, .border = .{ .radius = theme.radius.control }, .background = theme.current().overlay, .glass = theme.popoverGlass(), .shadow = .{ .offset_y = 8, .blur = 24, .color = theme.current().shadow } };
}
