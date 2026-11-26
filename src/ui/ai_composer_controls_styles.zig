//! Local Bridge R25: 603:313837 / 608:314528/537/547/555; popovers 358:1420081 / 1416361 /
//! 1425377 / 1446740; attachment menu 414:1872239.
const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const Kind = enum { attachment, permission, model, effort, usage, execution, mode };
pub fn width(kind: Kind) f32 {
    return switch (kind) {
        .attachment => 300,
        .permission => 344,
        .model => 336,
        .effort => 276,
        .usage => 288,
        .execution => 296,
        // V0.7 §10.1: mode chip menu (Auto/Swarm/Boost).
        .mode => 296,
    };
}
pub const workspace_menu_extra_height: f32 = 45;
const row_gap: f32 = 8;
const chip_gap: f32 = 4;
const chip_padding: f32 = 8;
pub const compact_chip_width: f32 = 24;
pub const trailing_width: f32 = 28;
pub const permission_width: f32 = 98;
const mode_width: f32 = 84;
const brand_size: f32 = 16;
const dropdown_size: f32 = 12;

pub fn height(kind: Kind) f32 {
    return switch (kind) {
        .attachment => 128,
        .permission => 128,
        .model => 321.5,
        .effort => 86,
        .usage => 156,
        .execution => 218,
        .mode => 158,
    };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = row_gap, .flex_shrink = 0, .min_width = 0 };
}
pub fn trailing() ui.BoxStyle {
    return .{ .position = .relative, .width = .{ .px = trailing_width }, .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 };
}
pub fn chip(w: f32, radius: f32) ui.BoxStyle {
    return .{ .width = .{ .px = w }, .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .justify = .start, .padding = .{ .left = chip_padding, .right = chip_padding }, .gap = chip_gap, .background = theme.popupAction(), .border = .{ .width = 0, .radius = radius }, .flex_shrink = 0 };
}
pub fn modeChip(compact: bool) ui.BoxStyle {
    return if (compact) iconButton(8) else chip(mode_width, 8);
}
pub fn iconButton(radius: f32) ui.BoxStyle {
    var result = chip(compact_chip_width, radius);
    result.padding = .{};
    result.justify = .center;
    return result;
}
// R25 fixed chip slots keep native Button focus and click behavior while
// matching the declared dot, icon, label and chevron positions.
pub fn chipIcon(kind: Kind) ui.BoxStyle {
    const size: f32 = if (kind == .usage) 8 else if (kind == .permission) 12 else if (kind == .effort) 14 else 10;
    return slot(8, (24 - size) / 2, size, size);
}
pub fn chipLabel(kind: Kind) ui.BoxStyle {
    return switch (kind) {
        .permission => slot(24, 5, 50, 14),
        .model => slot(22, 4, 108, 16),
        .usage => slot(20, 5, 30, 14),
        .effort => slot(26, 4, 32, 16),
        else => unreachable,
    };
}
pub fn chipChevron(kind: Kind) ui.BoxStyle {
    return if (kind == .permission) slot(78, 6, 12, 12) else slot(if (kind == .effort) 62 else 170, 7, 10, 10);
}
pub fn modelBrand() ui.BoxStyle {
    return .{ .width = .{ .px = brand_size }, .height = .{ .px = brand_size }, .flex_shrink = 0 };
}

fn slot(x: f32, y: f32, slot_width: f32, slot_height: f32) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = x }, .top = .{ .px = y } }, .width = .{ .px = slot_width }, .height = .{ .px = slot_height }, .flex_shrink = 0, .min_width = 0 };
}
pub fn hover() ui.BoxStyle {
    return .{ .background = theme.states().hover };
}
pub fn hoverOptional() ?ui.BoxStyle {
    return hover();
}
pub fn workspaceRowHover() ?ui.BoxStyle {
    return .{ .background = theme.popupSelection(), .border = .{ .radius = 7 } };
}
pub fn attachmentGroupSpacing() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 6 }, .flex_shrink = 0 };
}
pub fn icon(size: f32) ui.Style {
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 };
}
pub fn text(size: f32, weight: u16, line: f32, secondary: bool) ui.TextStyle {
    return .{ .font_size = size, .font_weight = weight, .line_height = line / size, .color = if (secondary) theme.current().fg_2 else theme.current().fg_1, .selectable = false, .text_overflow = .ellipsis };
}
pub fn label(w: f32, h: f32) ui.BoxStyle {
    return .{ .width = .{ .px = w }, .height = .{ .px = h }, .min_width = 0, .flex_shrink = 0 };
}
/// Closed selectors share the same hierarchy; the menu owns the selection mark.
pub fn selectorText() ui.TextStyle {
    return text(10, 400, 14, true);
}
pub fn selectorTextWidth(cx: *ui.Cx, content: []const u8) f32 {
    const font = selectorText();
    return @ceil(cx.text.measureTextWidth(content, font.font_size, font.font_weight, false));
}
pub fn flexibleLabel(h: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = h }, .flex = 1, .min_width = 0 };
}
pub fn modelName() ui.BoxStyle {
    var result = flexibleLabel(16);
    result.overflow = .hidden;
    return result;
}
pub fn reasoningHeader() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16.5 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn sliderTrackInk() ui.Color {
    return theme.current().fg_3.withAlpha(110);
}
pub fn wrapper() ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = 0 }, .height = .{ .px = 0 }, .padding = .{}, .gap = 0 };
}
pub fn panel(kind: Kind, viewport: ui.Size) ui.BoxStyle {
    const requested_height = height(kind);
    const panel_height = @min(requested_height, @max(0, viewport.height - 16));
    return .{ .width = .{ .px = @min(width(kind), @max(0, viewport.width - 16)) }, .height = .{ .px = panel_height }, .min_height = panel_height, .direction = .column, .padding = if (kind == .model) ui.Padding.all(15) else if (kind == .attachment) ui.Padding.all(10) else if (kind == .usage) ui.Padding.all(14) else .{ .top = 10, .left = 12, .right = 12, .bottom = 12 }, .gap = if (kind == .attachment or kind == .model) 6 else 8, .background = theme.current().overlay, .glass = theme.overlayGlass(), .border = .{ .width = 0, .radius = if (kind == .attachment or kind == .usage or kind == .model) 11 else 14 }, .shadow = .{ .offset_y = 12, .blur = 24, .color = theme.current().shadow } };
}
pub fn header() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 };
}
pub fn close() ui.BoxStyle {
    var result = iconButton(6);
    result.background = ui.Color.TRANSPARENT;
    return result;
}
pub fn body(kind: Kind) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .column, .gap = if (kind == .effort) 2 else 6, .padding = .{ .right = if (kind == .effort) 12 else 0 }, .flex = 1 };
}
pub fn option(h: f32, selected: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = h }, .direction = .row, .align_items = .center, .justify = .start, .padding = ui.Padding.all(6), .gap = 6, .background = if (selected) theme.popupSelection() else theme.popupAction(), .border = .{ .width = 0, .radius = 7 }, .flex_shrink = 0, .min_width = 0 };
}
pub fn models() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .flex = 1 };
}
pub fn attachmentRow() ui.BoxStyle {
    var result = option(32, false);
    result.padding = ui.Padding.all(4);
    result.background = ui.Color.TRANSPARENT;
    result.border = .{ .width = 0, .radius = 0 };
    return result;
}

// / commands, skills and @ targets share the same borderless list recipe.
// Placement tracks the actual composer node, not the text area or a chip.
pub const completion_offset: f32 = 6;
pub const completion_padding: f32 = 6;
pub const completion_row_height: f32 = 30;
pub const completion_row_gap: f32 = 3;

pub fn completionPopover(composer: *ui.Node) ui.widgets.popover.PopoverProps {
    return .{
        .trigger = .manual,
        .anchor = .{ .node = composer },
        .position = .top_start,
        .offset = .{ .static = completion_offset },
        .match_trigger_width = true,
        .constrain_width_to_viewport = true,
        .viewport_padding = 0, // The composer already owns both horizontal insets.
        .flip = false,
        .close_on_escape = false, // Keep Escape in the owning composer's key handling.
        .exit_transition = .none,
    };
}

pub fn completionPanel(viewport: ui.Size) ui.BoxStyle {
    var style = panel(.attachment, viewport);
    style.height = .{ .px = completion_padding * 2 + completion_row_height };
    style.min_height = 0;
    style.padding = ui.Padding.all(completion_padding);
    style.gap = completion_row_gap;
    return style;
}

pub fn paintCompletionPanel(cx: *ui.Cx, chrome: *ui.Node) void {
    const style = completionPanel(cx.viewport);
    chrome.setStyleInline(cx.allocator, .{ .background = style.background, .glass = style.glass, .border = style.border, .shadow = style.shadow });
}

/// Even while dragging or resizing a window, preserve the gap above the
/// composer and scroll the list rather than letting the panel overlap input.
pub fn layoutCompletion(cx: *ui.Cx, chrome: *ui.Node, composer: *ui.Node, desired_height: f32) bool {
    const room = @max(1, composer.globalRect().y - completion_offset - 8);
    const next = @min(desired_height, room);
    if (chrome.style.height == .px and @abs(chrome.style.height.px - next) < 0.1) return false;
    chrome.setStyleInline(cx.allocator, .{ .height = .{ .px = next } });
    return true;
}

pub fn completionRow(active: bool) ui.BoxStyle {
    var style = option(completion_row_height, active);
    style.padding = .{ .left = 8, .right = 8 };
    style.gap = 8;
    if (!active) style.background = ui.Color.TRANSPARENT;
    return style;
}

pub fn completionLabel() ui.TextStyle {
    return text(11.5, 500, 17, false);
}

pub fn completionHint() ui.TextStyle {
    return text(10.5, 400, 16, true);
}
pub fn sliderArea() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .direction = .column, .flex_shrink = 0 };
}
pub fn slider() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .padding = .{ .left = 12, .right = 12, .top = 5, .bottom = 0 }, .flex_shrink = 0 };
}
pub fn sliderTick(index: usize, count: usize) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .percent = @as(f32, @floatFromInt(index)) * 100 / @as(f32, @floatFromInt(@max(2, count) - 1)) }, .top = .{ .px = 4 } }, .margin = .{ .left = -2 }, .width = .{ .px = 4 }, .height = .{ .px = 4 }, .background = theme.current().accent, .border = .{ .radius = 2 } };
}
pub fn sliderThumb() ui.BoxStyle {
    return .{ .background = theme.current().accent, .border = .{ .width = 0, .radius = 6 }, .shadow = .{ .color = ui.Color.TRANSPARENT } };
}
pub fn sliderLabel(index: usize, count: usize) ui.BoxStyle {
    var result = sliderTick(index, count);
    result.inset.?.top = .{ .px = 12 };
    result.margin.?.left = -16;
    result.width = .{ .px = 32 };
    result.height = .{ .px = 12 };
    result.background = ui.Color.TRANSPARENT;
    result.border = .{};
    return result;
}
pub fn usageRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 20 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn ring() ui.BoxStyle {
    return .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 };
}

pub fn usageColor(index: usize) ui.Color {
    const colors = theme.current();
    return switch (index) {
        0 => colors.fg_3,
        1 => colors.accent,
        2 => colors.ok_ink,
        3 => colors.warn_ink,
        4 => colors.fg_3.withAlpha(140),
        else => colors.fg_1,
    };
}
pub fn usageHeight(rows: usize, viewport_height: f32) f32 {
    return @min(@as(f32, 116) + @as(f32, @floatFromInt(rows)) * 26, @max(0, viewport_height - 16));
}
pub fn compactionButton() ui.BoxStyle {
    var style = iconButton(8);
    style.background = theme.popupSelection();
    style.border = .{ .width = 0, .radius = 8 };
    return style;
}
pub fn usageTrackRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn usageTrack() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 4 }, .direction = .row, .background = theme.popupInset(), .border = .{ .radius = 2 }, .overflow = .hidden, .flex = 1, .min_width = 0 };
}
pub fn usageSegment(ratio: f32, index: usize) ui.BoxStyle {
    return .{ .width = .{ .percent = ratio * 100 }, .height = .fill(), .background = usageColor(index), .flex_shrink = 0 };
}
pub fn usageSwatch(index: usize) ui.BoxStyle {
    return .{ .width = .{ .px = 8 }, .height = .{ .px = 8 }, .background = usageColor(index), .border = .{ .radius = 2 }, .flex_shrink = 0 };
}

pub fn modelCard(h: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = h }, .direction = .column, .padding = ui.Padding.all(6), .gap = 2, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 8 }, .flex_shrink = 0, .min_height = 0 };
}
pub fn modelHeader() ui.BoxStyle {
    var s = header();
    s.height = .{ .px = 26 };
    s.padding = .{ .top = 2 };
    s.margin = .{ .bottom = 6 };
    s.gap = 8;
    return s;
}
pub fn modelListCard(h: f32) ui.BoxStyle {
    var s = modelCard(h);
    s.padding = .{ .top = 4, .bottom = 4, .left = 6, .right = 6 };
    s.gap = 0;
    s.flex_shrink = 0;
    return s;
}
pub fn groupLabel() ui.BoxStyle {
    var s = option(28, false);
    s.padding = .{ .left = 6, .right = 6 };
    s.background = ui.Color.TRANSPARENT;
    return s;
}
pub fn modelOption(selected: bool) ui.BoxStyle {
    var s = option(30, selected);
    s.padding = .{ .left = 18, .right = 6 };
    s.gap = 8;
    s.background = if (selected) theme.popupSelection() else ui.Color.TRANSPARENT;
    s.border = .{ .radius = 6 };
    return s;
}
pub fn modelRowWrapper() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 30 }, .min_width = 0 };
}

pub fn tuneInput(input: *ui.widgets.input.InputResult) void {
    input.state.font_size = 11.5;
    input.state.line_height = 17;
    input.state.char_width = 6.9;
    input.state.dirty = true;
    if (input.state.text_display_node) |node| if (node.getText()) |text_value| {
        var next = text_value;
        next.font_size = 11.5;
        next.line_height = 17.0 / 11.5;
        next.color = theme.current().fg_1;
        node.setText(next);
    };
}

pub const ToolbarText = struct { model: f32, effort: f32, execution: f32, usage: f32, branded: bool, mode_visible: bool };
pub const ToolbarLayout = struct {
    gap: f32 = row_gap,
    permission_compact: bool = false,
    execution_compact: bool = false,
    usage_compact: bool = false,
    mode_compact: bool = false,
    show_brand: bool,
    effort: f32,
    model_name: f32 = 0,
    usage: f32,
    execution: f32,

    pub fn modelWidth(self: ToolbarLayout) f32 {
        return 2 * chip_padding + dropdown_size + chip_gap + self.model_name +
            (if (self.show_brand) brand_size + chip_gap else 0) +
            (if (self.effort > 0) self.effort + chip_gap else 0);
    }

    fn chrome(self: ToolbarLayout, mode_visible: bool) f32 {
        const mode: f32 = if (!mode_visible) 0 else if (self.mode_compact) compact_chip_width else mode_width;
        const gaps: f32 = if (mode_visible) 7 else 6; // includes the flexible group spacer
        return compact_chip_width + trailing_width + (if (self.permission_compact) compact_chip_width else permission_width) +
            self.execution + self.usage + mode + gaps * self.gap + self.modelWidth();
    }
};

/// Measure the same boxes that will be painted. The trailing action never has
/// to compete with text, and a model name is not just whatever scraps are left
/// after the secondary controls have taken their preferred widths.
pub fn toolbarLayout(row_width: f32, labels: ToolbarText) ToolbarLayout {
    const budget = @floor(row_width) - 1; // leave space for fractional edge snapping
    const comfortable_name = @min(labels.model, 118);
    const legible_name = @min(labels.model, 88);
    var result: ToolbarLayout = .{
        .show_brand = labels.branded,
        .effort = labels.effort,
        .usage = 2 * chip_padding + 8 + chip_gap + labels.usage,
        .execution = 2 * chip_padding + 2 * dropdown_size + 2 * chip_gap + labels.execution,
    };
    if (budget - result.chrome(labels.mode_visible) < comfortable_name) {
        result.usage_compact = true;
        result.usage = compact_chip_width;
    }
    if (labels.mode_visible and budget - result.chrome(labels.mode_visible) < comfortable_name) result.mode_compact = true;
    if (budget - result.chrome(labels.mode_visible) < comfortable_name) {
        result.execution_compact = true;
        result.execution = compact_chip_width;
    }
    if (budget - result.chrome(labels.mode_visible) < comfortable_name) result.gap = 6;
    // Execution permission is more important than other secondary text.
    if (budget - result.chrome(labels.mode_visible) < comfortable_name) result.permission_compact = true;
    if (budget - result.chrome(labels.mode_visible) < comfortable_name) result.gap = 4;
    if (budget - result.chrome(labels.mode_visible) < legible_name) result.show_brand = false;
    // Only the least useful inline copy leaves at the tightest widths. The
    // effort still appears in the model menu and is exposed to accessibility.
    if (budget - result.chrome(labels.mode_visible) < legible_name) result.effort = 0;
    result.model_name = @min(labels.model, @max(0, budget - result.chrome(labels.mode_visible)));
    return result;
}

pub fn toolbarLabel(width_value: f32) ui.BoxStyle {
    return .{ .position = .relative, .inset = .{}, .width = .{ .px = width_value }, .height = .{ .px = 14 }, .min_width = 0, .flex_shrink = 0, .overflow = .hidden };
}
pub fn modelChipChevron() ui.BoxStyle {
    return .{ .position = .relative, .inset = .{}, .width = .{ .px = dropdown_size }, .height = .{ .px = dropdown_size }, .flex_shrink = 0 };
}
pub fn selectorHint() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = 24 }, .flex_shrink = 0 };
}

pub fn visionTarget() ui.BoxStyle {
    return .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 };
}

pub fn modelMarker() ui.BoxStyle {
    return .{ .width = .{ .px = 12 }, .height = .{ .px = 16 }, .direction = .row, .align_items = .center, .justify = .center, .flex_shrink = 0 };
}
pub fn modelMarkerDot() ui.BoxStyle {
    return .{ .width = .{ .px = 4 }, .height = .{ .px = 4 }, .background = theme.current().fg_3, .border = .{ .radius = 2 }, .flex_shrink = 0 };
}
pub fn modelMarkerText() ui.TextStyle {
    var value = text(12, 600, 16, false);
    value.color = theme.current().accent_ink;
    value.text_align = .center;
    return value;
}

pub fn executionLabel() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = 14 }, .min_width = 0, .flex_shrink = 0 };
}
pub fn policySection() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 8 }, .flex_shrink = 0 };
}
pub fn policyControl() ui.BoxStyle {
    var value = option(28, false);
    value.background = theme.popupInset();
    return value;
}

pub fn executionOption(selected: bool) ui.BoxStyle {
    var value = option(31, selected);
    value.background = if (selected) theme.popupSelection() else ui.Color.TRANSPARENT;
    value.padding = .{ .left = 8, .right = 8, .top = 6, .bottom = 6 };
    value.gap = 8;
    value.border = .{ .width = 0, .radius = 6 };
    return value;
}
