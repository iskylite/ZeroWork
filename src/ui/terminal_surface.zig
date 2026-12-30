//! Presentation/controller facade for an already-created TerminalService.
//! This module never owns a VT engine, process, file descriptor, or raw-output
//! reader. All mutable UI state is confined to the UI thread.
const std = @import("std");
const ui = @import("ui");
const terminal = @import("../host/terminal_service.zig");
const identity = @import("../host/identity.zig");
const vt = @import("../vt/snapshot.zig");
const TextSlot = @import("../vt/text_slot.zig").TextSlot;
const S = @import("terminal_styles.zig");
const cell_graphics = @import("terminal_cell_graphics.zig");
const colors_math = @import("terminal_colors.zig");
const records_style = @import("builtin_records_styles.zig");
const record_geometry = @import("terminal_record_geometry.zig");
const input = @import("terminal_surface_input.zig");
const annotations = @import("command_annotations.zig");
const app_theme = @import("app_theme.zig");
const group_styles = @import("group_workspace_styles.zig");

/// With a translucent window material the canvas owns the terminal's default
/// background. Painting that default solid would hide the wallpaper, so only
/// explicitly colored cells and their edge extensions keep a fill.
fn canvasTranslucent() bool {
    return app_theme.materialParameters().transparency > 0;
}
const blink_half_period_ms = 550;
var next_staging_instance = std.atomic.Value(u64).init(1);
// Viewport cell arrays are large and short-lived. Keep them out of malloc's
// small-region high-water caches so retiring a pane actually releases pages.
const snapshot_allocator = std.heap.page_allocator;

pub const Options = struct {
    grouped: bool = false,
    font_size: f32 = S.body_size,
    row_height: f32 = S.body_height,
    cell_width: f32,
    ascent: f32 = 0,
    descent: f32 = 0,
    family_id: u16,
    family_name: []const u8,
    weight: u16 = 400,
    text_rendering: TextRendering = .{},
    foreground: ui.Color,
    background: ui.Color,
    cursor: ui.Color,
    timestamps: bool,
    highlight: bool,
    cursor_style: enum { block, bar, underline },
};
pub const TextRendering = struct {
    font_smoothing: bool = false,
    linear_correction: bool = true,
    font_ligatures: bool = true,
    minimum_contrast: f32 = 1,
    force_theme_palette: bool = false,
    use_display_p3: bool = true,
    padding_fill: bool = true,
    copy_pulse: bool = true,
    smooth_scroll: bool = true,

    /// The live grid and the settings sample must resolve the same effective
    /// options even when the terminal is independent of global UI text.
    pub fn fromSettings(setting: @import("../config/config.zig").Ui) TextRendering {
        const defaults: TextRendering = .{};
        return .{
            .font_smoothing = if (setting.font_sync_terminal) setting.font_smoothing else defaults.font_smoothing,
            .linear_correction = if (setting.font_sync_terminal) setting.text_linear_correction else defaults.linear_correction,
            .font_ligatures = setting.font_ligatures,
            .minimum_contrast = setting.minimum_contrast,
            .force_theme_palette = setting.force_theme_palette,
            .use_display_p3 = setting.use_display_p3,
            .padding_fill = setting.padding_fill,
            .copy_pulse = setting.copy_pulse,
            .smooth_scroll = setting.smooth_scroll,
        };
    }

    pub fn apply(self: TextRendering, props: *ui.types.TextProps, background: ui.Color) void {
        props.font_smoothing = self.font_smoothing;
        props.linear_correction = self.linear_correction;
        props.font_ligatures = self.font_ligatures;
        props.bg_hint_rgba = background;
    }
};

pub fn snapToPhysicalPixel(logical: f32, scale: f32) f32 {
    const s = if (scale > 0 and std.math.isFinite(scale)) scale else 1.0;
    return @max(1.0 / s, @round(logical * s) / s);
}

/// Computes the physical-pixel-snapped baseline ratio inside a terminal row from
/// real font vertical metrics (`ascent` and `descent`). Centers the glyph ink
/// band vertically in `row_height`, falling back to a snapped 0.75 ratio when
/// native metrics are unavailable (e.g. headless unit tests).
pub fn computeBaselineRatio(row_height: f32, ascent: f32, descent: f32, scale: f32) f32 {
    if (!std.math.isFinite(row_height) or row_height <= 0) return 0.75;
    const raw_baseline = if (std.math.isFinite(ascent) and ascent > 0 and std.math.isFinite(descent) and descent >= 0)
        std.math.clamp((row_height + ascent - descent) * 0.5, row_height * 0.5, @max(row_height * 0.5, row_height - 1.0))
    else
        row_height * 0.75;
    return snapToPhysicalPixel(raw_baseline, scale) / row_height;
}

pub const DecorationLayout = struct {
    baseline_ratio: f32,
    underline_offset: f32,
    wavy_underline_offset: f32,
    double_underline_y: f32,
    overline_y: f32,
};

pub fn decorationLayout(row_height: f32, ascent: f32, descent: f32, scale: f32) DecorationLayout {
    const bl_ratio = computeBaselineRatio(row_height, ascent, descent, scale);
    const baseline_y = row_height * bl_ratio;
    const eff_descent = if (std.math.isFinite(descent) and descent > 0) descent else @max(1.0, row_height - baseline_y);
    const s = if (scale > 0 and std.math.isFinite(scale)) scale else 1.0;
    const snap_clamped = struct {
        fn run(v: f32, max_v: f32, sc: f32) f32 {
            const snapped = @max(0.0, @round(v * sc) / sc);
            if (snapped <= max_v) return snapped;
            return @max(0.0, @floor(max_v * sc) / sc);
        }
    }.run;
    const ul_max = @max(0.0, row_height - 2.0);
    const ul_min = @min(baseline_y + 1.0, ul_max);
    const ul_y = snap_clamped(std.math.clamp(baseline_y + @max(1.5, eff_descent * 0.45), ul_min, ul_max), ul_max, s);

    const wavy_max = @max(0.0, row_height - 3.0);
    const wavy_min = @min(baseline_y + 0.5, wavy_max);
    const wavy_y = snap_clamped(std.math.clamp(baseline_y + @max(1.0, eff_descent * 0.25), wavy_min, wavy_max), wavy_max, s);

    const dbl_max = @max(0.0, row_height - 4.0);
    const dbl_min = @min(baseline_y + 1.0, dbl_max);
    const dbl_y = snap_clamped(std.math.clamp(baseline_y + @max(1.0, eff_descent * 0.25), dbl_min, dbl_max), dbl_max, s);

    const over_max = @max(0.0, row_height - 1.0);
    const over_y = if (std.math.isFinite(ascent) and ascent > 0)
        snap_clamped(std.math.clamp(baseline_y - ascent - 1.0, 0.0, over_max), over_max, s)
    else
        @min(1.0, over_max);
    return .{
        .baseline_ratio = bl_ratio,
        .underline_offset = ul_y - (row_height - 2.0),
        .wavy_underline_offset = wavy_y - (row_height - 2.0),
        .double_underline_y = dbl_y,
        .overline_y = over_y,
    };
}

pub const DisplayP3Palette = @import("../config/imported_theme.zig").DisplayP3Palette;

pub fn p3Color(components: [3]f32, alpha: u8) ui.Color {
    var channel: [3]u8 = undefined;
    for (&channel, components) |*out, value| out.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
    return ui.Color.rgba(channel[0], channel[1], channel[2], alpha);
}

const PaintColors = struct {
    vt_colors: *const vt.Colors,
    theme: ?terminal.Theme,
    p3: ?DisplayP3Palette,
    nearest: ?colors_math.Palette = null,
    idle_dark: bool = false,
    ansi_cache: [256]?ui.Color = @splat(null),
    indexed_cache: [256]?ui.Color = @splat(null),
    default_fg_cache: ?ui.Color = null,
    default_bg_cache: ?ui.Color = null,

    fn init(vt_colors: *const vt.Colors, theme: ?terminal.Theme, p3: ?DisplayP3Palette, force: bool) PaintColors {
        var result: PaintColors = .{ .vt_colors = vt_colors, .theme = theme, .p3 = p3 };
        if (force) {
            var entries: [16]ui.Color = undefined;
            for (&entries, 0..) |*entry, index| {
                entry.* = if (p3) |wide| p3Color(wide.ansi[index], 255) else if (theme) |base| rgba(base.ansi[index]) else ui.Color.hex(vt_colors.palette[index]);
            }
            result.nearest = if (p3 != null) colors_math.Palette.initDisplayP3(entries) else colors_math.Palette.init(entries);
        }
        return result;
    }

    fn fromSrgb(self: *const PaintColors, color: ui.Color) ui.Color {
        return if (self.p3 != null) colors_math.toDisplayP3(color) else color;
    }

    fn defaultInk(self: *PaintColors, foreground: bool) ui.Color {
        const slot = if (foreground) &self.default_fg_cache else &self.default_bg_cache;
        if (slot.*) |cached| return cached;
        const resolved = blk: {
            const value = if (foreground) self.vt_colors.foreground else self.vt_colors.background;
            if (self.idle_dark) break :blk if (foreground) group_styles.dark_idle_text else group_styles.dark_idle_canvas;
            if (self.p3) |wide| if (self.theme) |base| {
                const original = if (foreground) base.foreground else base.background;
                if (value == original >> 8) break :blk p3Color(if (foreground) wide.fg else wide.bg, 255);
            };
            break :blk self.fromSrgb(ui.Color.hex(value));
        };
        slot.* = resolved;
        return resolved;
    }

    fn ansi(self: *PaintColors, index: u8) ui.Color {
        if (self.ansi_cache[index]) |cached| return cached;
        const resolved = blk: {
            const value = self.vt_colors.palette[index];
            if (index < 16) if (self.p3) |wide| if (self.theme) |base| {
                if (value == base.ansi[index] >> 8) break :blk p3Color(wide.ansi[index], 255);
            };
            break :blk self.fromSrgb(ui.Color.hex(value));
        };
        self.ansi_cache[index] = resolved;
        return resolved;
    }

    fn resolve(self: *PaintColors, value: vt.Color, fallback: ui.Color) ui.Color {
        const color = switch (value) {
            .default => return fallback,
            .ansi => |index| return self.ansi(index),
            .indexed => |index| {
                if (self.indexed_cache[index]) |cached| return cached;
                const base = self.ansi(index);
                const resolved = if (self.nearest) |*palette| palette.closest(base) else base;
                self.indexed_cache[index] = resolved;
                return resolved;
            },
            .rgb => |rgb| self.fromSrgb(ui.Color.hex(rgb)),
        };
        return if (self.nearest) |*palette| palette.closest(color) else color;
    }

    fn selectionBackground(self: *const PaintColors, fallback: ui.Color) ui.Color {
        const base = self.theme orelse return self.fromSrgb(fallback);
        const color = rgba(base.selection);
        return if (self.p3) |wide| p3Color(wide.selection, color.a) else color;
    }

    fn selectionInk(self: *const PaintColors, fallback: ui.Color) ui.Color {
        const base = self.theme orelse return fallback;
        const ink = rgba(base.selection_fg orelse return fallback);
        return if (self.p3) |wide| p3Color(wide.selection_fg, ink.a) else ink;
    }

    fn cursorBackground(self: *const PaintColors, fallback: ui.Color) ui.Color {
        const value = self.vt_colors.cursor orelse return self.fromSrgb(fallback);
        if (self.p3) |wide| if (self.theme) |base| {
            if (value == base.cursor >> 8) return p3Color(wide.cursor, 255);
        };
        return self.fromSrgb(ui.Color.hex(value));
    }

    fn cursorInk(self: *const PaintColors) ?ui.Color {
        const base = self.theme orelse return null;
        const ink = rgba(base.cursor_text orelse return null);
        return if (self.p3) |wide| p3Color(wide.cursor_text, ink.a) else ink;
    }

    fn prepareText(self: *const PaintColors, settings: TextRendering, props: *ui.types.TextProps, background: ui.Color) void {
        props.color = colors_math.ensureContrast(props.color, background, settings.minimum_contrast, self.p3 != null);
        settings.apply(props, background);
        props.display_p3 = self.p3 != null;
    }
};

const Glyph = struct {
    node: *ui.Node,
    background: ?*ui.Node = null,
    overline: ?*ui.Node = null,
    double_underline: ?*ui.Node = null,
    drawing: ?*cell_graphics.Drawing = null,
};
const Row = struct {
    root: *ui.Node,
    donation_qr: @import("donation_qr_view.zig").View = .{},
    test_id: []u8,
    time: ?*ui.Node = null,
    record_time: ?*ui.Node = null,
    selected: *ui.Node,
    selected_columns: ?[2]u16 = null,
    sheen: ?*ui.Node = null,
    marker: ?*ui.Node = null,
    status_icon: ?*ui.Node = null,
    command_info: ?*ui.Node = null,
    command_ai: ?*ui.Node = null,
    command_code: ?*ui.Node = null,
    command_elapsed: ?*ui.Node = null,
    command_id: ?u64 = null,
    command_style_row_height: f32 = 0,
    command_style_family_id: u16 = 0,
    article: ?*ui.Node = null,
    layout: @import("terminal_record_geometry.zig").Layout = .{},
    glyphs: std.ArrayList(Glyph) = .empty,
    hash: u64 = 0,
    pending_hash: ?u64 = null,
    pending_col: usize = 0,
    pending_glyphs: usize = 0,
    content_id: ?vt.RowId = null,

    fn isSelected(self: Row, column: usize, width: usize) bool {
        const range = self.selected_columns orelse return false;
        return column < range[1] and column + width > range[0];
    }
};
const Pending = union(enum) { bytes: []u8, protocol: []u8, key: terminal.KeyEvent, mouse: terminal.MouseRequest };

pub const Surface = struct {
    pub const MenuHandler = struct {
        context: ?*anyopaque = null,
        request: *const fn (?*anyopaque, identity.SessionHandle, f32, f32) void,
    };

    pub const TakeoverHandler = struct {
        context: *anyopaque,
        request: *const fn (*anyopaque, identity.TaskId, identity.SessionHandle, identity.ExecutionId) anyerror!void,
    };
    pub const Feedback = struct {
        context: ?*anyopaque = null,
        publish: *const fn (?*anyopaque, *ui.Cx, identity.SessionHandle, []const u8) anyerror!void = publishFeedback,
    };
    feedback: Feedback = .{},
    timing: ?*@import("../vt/input_timing.zig").Trace = null,
    cx: *ui.Cx,
    host: *ui.Node,
    root: *ui.Node,
    viewport: *ui.Node,
    edge_strips: [4]*ui.Node,
    service: terminal.Service,
    composite: @import("terminal_document.zig").Document,
    owner: identity.SessionHandle,
    menu_owner: ?identity.SessionHandle = null,
    menu_handler: ?MenuHandler = null,
    takeover_handler: ?TakeoverHandler = null,
    control_scope: ?*ui.Scope = null,
    control_tag: ?*ui.Node = null,
    control_button: ?*ui.Node = null,
    control_grant: ?terminal.execution.Grant = null,
    control_style: ?*ui.Signal(@FieldType(ui.widgets.ControlShellConfig, "style")) = null,
    control_icon: ?*ui.Node = null,
    shell_observer: ?struct {
        context: *anyopaque,
        accepted: *const fn (*anyopaque, identity.SessionHandle, u64, @import("broadcast_event.zig").Payload) void,
        paste_stamp: *const fn (*anyopaque, identity.SessionHandle) u64,
    } = null,
    broadcast_paste_stamp: u64 = 0,
    enhancement: ?struct {
        context: *anyopaque,
        key: *const fn (*anyopaque, ui.events.KeyCode, ui.events.Modifiers) bool,
        text: *const fn (*anyopaque, []const u8) bool,
        event: ?*const fn (*anyopaque, ui.events.Event) ?ui.events.EventResult = null,
    } = null,
    trusted_outcome: ?terminal.trusted_edit.Outcome = null,
    trusted_pending: ?u64 = null,
    recovered_input: std.ArrayList(u8) = .empty,

    options: Options,
    timestamp_width: f32,
    command_info_visible: bool = true,
    command_snapshot_ns: i128 = 0,
    command_timer_ms: f64 = 0,
    requested_theme: ?terminal.Theme = null,
    displayed_theme: ?terminal.Theme = null,
    requested_p3: ?DisplayP3Palette = null,
    displayed_p3: ?DisplayP3Palette = null,
    painting_p3: bool = false,
    sent_theme_revision: u64 = 0,
    theme_error_seen: ?[]const u8 = null,
    snapshot: ?terminal.TerminalSnapshot = null,
    rows: std.ArrayList(Row) = .empty,
    document_version: ?u64 = null,
    slot_generation: u64 = 0,
    next_input: u64 = 1,
    /// Ordinary UI admission only. VT replies and private execution input
    /// bypass Surface and never advance this ownership signal.
    user_input_revision: u64 = 0,
    next_geometry: u64 = 1,
    requested_cols: u16 = 0,
    requested_rows: u16 = 0,
    pending: std.ArrayList(Pending) = .empty,
    pending_bytes: usize = 0,
    staging_instance: u64 = 0,
    staging_revision: u64 = 0,
    force_snapshot: bool = true,
    paint_pending: bool = true,
    active: bool = false,
    focused: bool = false,
    reported_focus: bool = false,
    blink: bool = true,
    blink_running: bool = false,
    glyphs_pending: bool = false,
    input_during_hydration: u64 = 0,
    glyph_budget_frame: u64 = std.math.maxInt(u64),
    glyph_budget_remaining: usize = 24,
    reduced_motion: bool = false,
    last_blink: f64 = 0,
    error_message: ?[]const u8 = null,
    error_until_ms: f64 = 0,
    message: *ui.Node,
    message_root: *ui.Node,
    caret: *ui.Node,
    caret_glyph: ?*ui.Node = null,
    caret_drawing: cell_graphics.Drawing = .{},
    preedit_node: *ui.Node,
    preedit: []u8 = &.{},
    preedit_cursor: u32 = 0,
    command_caret_advance: f32 = 0,
    document: std.ArrayList(u8) = .empty,
    caret_byte: u32 = 0,
    selection: ?terminal.Selection = null,
    copy_sheen: ?struct { selection: terminal.Selection, start: f64 } = null,
    sheen_visible: bool = false,
    released_anchors: std.ArrayList(terminal.Anchor) = .empty,
    dragging: bool = false,
    drag_origin: ui.Point = .{ .x = 0, .y = 0 },
    drag_position: ui.Point = .{ .x = 0, .y = 0 },
    drag_scroll_ms: ?f64 = null,
    rectangle: bool = false,
    mouse_reporting: bool = false,
    reported_button: @FieldType(terminal.MouseEvent, "button") = .none,
    wheel_remainder: f32 = 0,
    pending_scroll: f32 = 0,
    pending_scroll_rows: i32 = 0,
    viewport_wheel_remainder: f32 = 0,
    scroll_settle: ?struct { start: f64, elapsed: f64 = 0 } = null,
    scrollbar: ?*ui.Node = null,
    scrollbar_until: f64 = 0,
    pending_paste: ?terminal.Paste = null,
    paste_requested: ?[]u8 = null,
    paste_confirmed: bool = false,
    modal_scope: ?*ui.Scope = null,
    modal_open: ?*ui.Signal(bool) = null,
    modal: ?ui.widgets.ModalResult = null,
    modal_text: ?*ui.Node = null,
    modal_preview: ?ui.widgets.ScrollAreaResult = null,

    pub fn create(cx: *ui.Cx, host: *ui.Node, service: terminal.Service, options: Options) !*Surface {
        if (service.binding.kind != .terminal) return error.InvalidTerminalBinding;
        const owner = switch (service.binding.resource_owner) {
            .session => |value| value,
            else => return error.InvalidTerminalBinding,
        };
        if (service.binding.origin_session) |origin| if (!origin.eql(owner)) return error.InvalidTerminalBinding;
        const self = try cx.allocator.create(Surface);
        errdefer cx.allocator.destroy(self);
        var owned_options = options;
        owned_options.cell_width = snapToPhysicalPixel(options.cell_width, cx.window_scale);
        owned_options.row_height = snapToPhysicalPixel(options.row_height, cx.window_scale);
        owned_options.family_name = try cx.allocator.dupe(u8, options.family_name);
        errdefer cx.allocator.free(owned_options.family_name);
        const root = try ui.boxStyled(cx, S.surface, .{});
        errdefer cx.destroyDetached(root);
        root.meta.ownership.meta.test_id = "terminal.surface";
        @import("layer_materials.zig").variableBackdrop(root);
        const viewport = try ui.box(cx, .{ .position = .absolute, .overflow = .hidden, .overflow_hidden = true, .hit_behavior = .pass_through }, .{});
        viewport.meta.ownership.meta.test_id = "terminal.surface.viewport";
        try root.appendChild(cx.allocator, viewport);
        const edge_strips = try mountPaddingNodes(cx, viewport, .{
            "terminal.surface.edge_top",  "terminal.surface.edge_bottom",
            "terminal.surface.edge_left", "terminal.surface.edge_right",
        });
        const caret = try leaf(cx, options.cursor);
        caret.meta.ownership.meta.test_id = "terminal.surface.caret";
        (try caret.style.ensureExtFallible(cx.allocator)).z_index = 5;
        try viewport.appendChild(cx.allocator, caret);
        const preedit = try ui.text(cx, "", .{ .font_size = options.font_size, .font_family = options.family_id, .use_monospace_font = options.family_id == 0, .selectable = false });
        var preedit_props = preedit.getText().?;
        options.text_rendering.apply(&preedit_props, options.background);
        preedit.setText(preedit_props);
        try absolute(cx, preedit, 0, 0, 0, owned_options.row_height);
        (try preedit.style.ensureExtFallible(cx.allocator)).z_index = 6;
        preedit.setDisplay(.none);
        try viewport.appendChild(cx.allocator, preedit);
        const message_root = try ui.box(cx, S.errorMessage(0, 0, 0, options.row_height, options.background), .{});
        message_root.meta.ownership.meta.test_id = "terminal.message";
        message_root.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
        try root.appendChild(cx.allocator, message_root);
        const message = try ui.textStyled(cx, S.copiedText, "");
        message.meta.ownership.meta.test_id = "terminal.message.text";
        message.setStyleInline(cx.allocator, S.messageTextBox(cx.tokens));
        try message_root.appendChild(cx.allocator, message);
        message_root.setDisplay(.none);
        message.setDisplay(.none);
        self.* = .{ .cx = cx, .host = host, .root = root, .viewport = viewport, .edge_strips = edge_strips, .service = service, .owner = owner, .options = owned_options, .timestamp_width = S.timestampWidth(cx, options.family_id, options.text_rendering.font_ligatures), .composite = @import("terminal_document.zig").Document.init(cx.allocator, service, owner), .caret = caret, .preedit_node = preedit, .staging_instance = next_staging_instance.fetchAdd(1, .monotonic), .message = message, .message_root = message_root };
        _ = self.composite.setRowHeight(options.row_height);
        _ = self.composite.setCellWidth(options.cell_width);
        self.service = self.composite.service();
        if (service.textSlot()) |slot| {
            slot.bindPresentationTarget(@import("../platform/presentation_wakeup.zig").targetForWindow(@intFromPtr(cx)));
            slot.enableStructured();
        } else |_| {}
        self.scrollbar = try @import("terminal_scrollbar.zig").mount(cx, root);
        try host.appendChild(cx.allocator, root);
        if (@import("../vt/input_timing.zig").enabled) {
            if (service.textSlot()) |slot| {
                self.timing = &slot.timing;
                @import("../vt/input_timing.zig").attach(&slot.timing, @backingInt(owner.session_id), owner.generation);
            } else |_| {}
        }
        return self;
    }
    pub fn install(self: *Surface) void {
        self.host.behavior.events.event_context = self;
        self.host.behavior.events.key_context = self;
        self.host.behavior.events.on_event = onEvent;
        self.host.behavior.events.on_key_down = onKey;
        // The host also contains search and other editable overlays. Pointer
        // events belong to the canvas; a child's handled event still bubbles.
        self.root.behavior.events.event_context = self;
        self.root.behavior.events.on_event = onCanvasEvent;
        self.root.behavior.events.on_scroll = onScroll;
        self.host.behavior.interaction.focusable = true;
        self.host.behavior.interaction.a11y = .{ .role = .textarea, .label = "终端", .multiline = true };
        self.host.on_capture_lost = captureLost;
        self.host.behavior.interaction.text_input_client = .{ .context = self, .text_len = textLen, .copy_text = copyText, .selection = imeSelection, .frame_for_range = frameForRange, .range_at_point = rangeAtPoint };
    }
    pub fn destroy(self: *Surface) void {
        if (self.timing) |trace| @import("../vt/input_timing.zig").detach(trace);
        self.host.behavior.interaction.text_input_client = null;
        self.host.behavior.events.on_event = null;
        self.host.behavior.events.on_key_down = null;
        self.host.behavior.events.on_scroll = null;
        self.host.on_capture_lost = null;
        self.clearSelection();
        self.composite.deinit();
        if (self.dragging) self.cx.releasePointerCapture();
        self.cancelPaste();
        if (self.paste_requested) |bytes| self.cx.allocator.free(bytes);
        if (self.modal_scope) |scope| scope.dispose();
        if (self.control_scope) |scope| scope.dispose();
        for (self.pending.items) |item| if (bytePayload(item)) |bytes| self.cx.allocator.free(bytes);
        self.pending.deinit(self.cx.allocator);
        self.released_anchors.deinit(self.cx.allocator);
        self.cx.allocator.free(self.preedit);
        self.recovered_input.deinit(self.cx.allocator);
        self.document.deinit(self.cx.allocator);
        for (self.rows.items) |*row| self.releaseGlyphs(row);
        if (self.snapshot) |*value| value.deinit(snapshot_allocator);
        self.cx.allocator.free(self.options.family_name);
        if (self.root.parent) |parent| self.cx.detachChild(parent, self.root);
        self.cx.destroyDetached(self.root);
        for (self.rows.items) |row| self.cx.allocator.free(row.test_id);
        self.rows.deinit(self.cx.allocator);
        self.cx.allocator.destroy(self);
    }
    fn liveControlGrant(self: *Surface) !?terminal.execution.Grant {
        if (self.takeover_handler == null) return null;
        const status = try self.service.status();
        if (!status.owner.eql(self.owner) or status.eof_seen or !status.writable) return null;
        const snapshot = try self.service.executionSnapshot();
        if (!snapshot.owner.eql(self.owner) or snapshot.input_handed_off) return null;
        const execution_id = snapshot.execution_id orelse return null;
        const grant = snapshot.grant orelse return null;
        if (!grant.execution_id.eql(execution_id)) return null;
        return grant;
    }
    fn cancelControlPress(self: *Surface) void {
        var pressed = self.cx.dispatcher.mouseDownNode();
        while (pressed) |node| : (pressed = node.parent) {
            if (node == self.control_tag) {
                self.cx.cancelPointerInteractions(.explicit);
                return;
            }
        }
    }
    fn refreshControl(self: *Surface) !void {
        const grant = self.liveControlGrant() catch |err| value: {
            // A busy mailbox cannot prove that the last observed lease ended.
            if (err == error.WorkerBusy) {
                self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                return;
            }
            break :value null;
        };
        if (!std.meta.eql(grant, self.control_grant)) self.cancelControlPress();
        self.control_grant = grant;
        if (grant != null) {
            // Only UI events not admitted by the transport are recovered.
            // Existing PTY content and accepted partial paste stay owned there.
            try self.recoverQueuedInput();
            if (self.preedit.len != 0) self.setPreedit("");
        }
        if (grant != null and self.control_tag == null) {
            const scope = try ui.Scope.init(self.cx.allocator, null, self.cx.owner);
            errdefer scope.dispose();
            const tag = try ui.boxStyled(self.cx, S.aiControlTag, .{});
            errdefer self.cx.destroyDetached(tag);
            tag.meta.ownership.meta.test_id = "terminal.ai_control";
            const badge = try ui.boxStyled(self.cx, S.aiControlBadge, .{});
            try tag.appendChild(self.cx.allocator, badge);
            const icon = try ui.iconTint(self.cx, ui.icons.sparkles, @import("app_theme.zig").current().accent, .{ .width = .{ .px = 13 }, .height = .{ .px = 13 }, .flex_shrink = 0 });
            try badge.appendChild(self.cx.allocator, icon);
            const title = try ui.textStyled(self.cx, S.aiControlText, "AI 控制 • 只读");
            title.meta.ownership.meta.test_id = "terminal.ai_control.title";
            try badge.appendChild(self.cx.allocator, title);
            const style = try scope.createSignal(@FieldType(ui.widgets.ControlShellConfig, "style"), S.aiControlButton());
            const button = try ui.widgets.Button(.{ .label = "接管", .variant = .secondary, .base_style = style, .on_click = self.cx.on(Surface, self, requestTakeover) }).mount(scope, self.cx);
            controlLabelLineHeight(button);
            button.meta.ownership.meta.test_id = "terminal.ai_control.takeover";
            try tag.appendChild(self.cx.allocator, button);
            try self.root.appendChild(self.cx.allocator, tag);
            self.control_scope = scope;
            self.control_tag = tag;
            self.control_button = button;
            self.control_style = style;
            self.control_icon = icon;
        }
        if (self.control_style) |style| style.set(S.aiControlButton());
        if (self.control_icon) |icon| if (ui.icons.sparkles.icon_id) |id| if (ui.icons.sparkles.pickRep(13)) |rep| icon.setIcon(.{ .icon_id = id, .rep = rep, .tint = @import("app_theme.zig").current().accent });
        if (self.control_tag) |tag| tag.setDisplay(if (grant != null) .flex else .none);
    }
    fn controlLabelLineHeight(node: *ui.Node) void {
        if (node.getText()) |text| {
            var next = text;
            next.line_height = 20.0 / 11.0;
            node.setText(next);
        }
        for (node.children.items) |child| controlLabelLineHeight(child);
    }
    fn requestTakeover(self: *Surface) void {
        const expected = self.control_grant orelse return;
        const live = (self.liveControlGrant() catch return) orelse return;
        if (!std.meta.eql(expected, live)) return;
        const handler = self.takeover_handler orelse return;
        handler.request(handler.context, live.task_id, self.owner, live.execution_id) catch |err| self.showError(err);
    }
    pub fn setInputHighlight(self: *Surface, enabled: bool) void {
        if (self.options.highlight == enabled) return;
        self.options.highlight = enabled;
        // The current row background is painted independently of glyph data.
        self.paint_pending = true;
    }

    pub fn configure(self: *Surface, options: Options) void {
        if (self.composite.setColors(records_style.colors())) self.force_snapshot = true;
        var next = options;
        next.cell_width = snapToPhysicalPixel(options.cell_width, self.cx.window_scale);
        next.row_height = snapToPhysicalPixel(options.row_height, self.cx.window_scale);
        if (self.composite.setCellWidth(next.cell_width)) self.force_snapshot = true;
        if (self.composite.setRowHeight(next.row_height)) self.force_snapshot = true;
        next.family_name = self.options.family_name;
        if (std.meta.eql(self.options, next) and std.mem.eql(u8, options.family_name, next.family_name)) return;
        const family = self.cx.allocator.dupe(u8, options.family_name) catch return;
        self.cx.allocator.free(self.options.family_name);
        next.family_name = family;
        self.options = next;
        self.timestamp_width = S.timestampWidth(self.cx, next.family_id, next.text_rendering.font_ligatures);
        for (self.rows.items) |*row| row.hash = 0;
        self.force_snapshot = true;
    }
    pub fn setTheme(self: *Surface, theme: terminal.Theme) !void {
        return self.setThemeWithPalette(theme, null);
    }

    pub fn setThemeWithPalette(self: *Surface, theme: terminal.Theme, p3: ?DisplayP3Palette) !void {
        if (theme.revision == 0) return error.InvalidTheme;
        if (self.requested_theme) |previous| {
            if (theme.revision < previous.revision) return error.StaleTheme;
            if (theme.revision == previous.revision) {
                if (!std.meta.eql(theme, previous) or !std.meta.eql(p3, self.requested_p3)) return error.ConflictingTheme;
                return;
            }
        }
        self.requested_theme = theme;
        self.requested_p3 = p3;
        self.theme_error_seen = null;
        self.force_snapshot = true;
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
    }
    pub fn refresh(self: *Surface, expected: identity.SessionHandle, active: bool) !bool {
        if (!self.composite.flushRecording()) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        if (!self.owner.eql(expected)) return error.StaleOwner;
        const bounds = self.root.rectFromWorldOrFallback();
        if (self.composite.setViewportHeight(bounds.h - self.contentPadding().top - self.contentPadding().bottom)) self.force_snapshot = true;
        try self.refreshControl();
        // A retained, exited pane has no worker/clock tick to wake it. Keep
        // polling only until this request appears in an actual owned frame.
        defer if (self.requested_theme) |theme| {
            if (self.snapshot == null or self.snapshot.?.applied_theme_revision != theme.revision)
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        };
        input.prepareDragScroll(self, active);
        if (self.pending_scroll != 0) {
            var accepted = true;
            self.composite.scrollPixels(self.pending_scroll) catch |err| {
                accepted = false;
                if (err != error.WorkerBusy and err != error.SnapshotUnavailable and err != error.StaleProjection) {
                    self.pending_scroll = 0;
                    self.showError(err);
                }
                self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
            };
            if (accepted) {
                self.pending_scroll = 0;
                self.force_snapshot = true;
            }
        }
        if (self.pending_scroll_rows != 0) {
            if (self.composite.scrollRows(self.pending_scroll_rows)) {
                self.pending_scroll_rows = 0;
                self.force_snapshot = true;
            } else |err| {
                if (err != error.WorkerBusy and err != error.SnapshotUnavailable and err != error.StaleProjection) {
                    self.pending_scroll_rows = 0;
                    self.showError(err);
                }
                self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
            }
        }
        self.advanceScrollSettle();
        if (active != self.active) self.paint_pending = true;
        self.active = active;
        // The public preferences reader is fed by the native NSWorkspace
        // accessibility notification. Host/renderer overrides also apply.
        const reduced = self.motionReduced();
        const reduced_changed = self.reduced_motion != reduced;
        self.reduced_motion = reduced;
        const focused = self.cx.focus_manager.getFocused();
        const was_focused = self.focused;
        const modal_open = self.modal_open != null and self.modal_open.?.get();
        self.focused = active and self.cx.window_active and focused != null and focused.? == self.host;
        const protocol_focused = active and self.cx.window_active and (self.focused or self.focusInsidePasteModal(focused));
        if (was_focused and !self.focused) {
            self.setPreedit("");
            if (self.dragging) self.cx.releasePointerCapture();
            self.dragging = false;
            if (!modal_open) self.cancelPaste();
        }
        if (!active) {
            self.cancelPaste();
            if (self.preedit.len != 0) self.setPreedit("");
        }
        if (self.requested_theme) |theme| if (theme.revision != self.sent_theme_revision) {
            var sent = true;
            self.service.setTheme(theme) catch |err| {
                if (err != error.WorkerBusy) self.showError(err);
                sent = false;
            };
            if (sent) self.sent_theme_revision = theme.revision;
        };
        const slot = self.service.textSlot() catch |err| {
            if (err == error.WorkerBusy) {
                self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                return false;
            }
            return err;
        };
        slot.bindPresentationTarget(@import("../platform/presentation_wakeup.zig").targetForWindow(@intFromPtr(self.cx)));
        defer if (self.composite.search_task != null) self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        var changed = self.force_snapshot or self.snapshot == null or self.composite.searchReady();
        if (slot.acknowledge(self.slot_generation)) |generation| {
            self.slot_generation = generation;
            changed = true;
        }
        const status = self.service.status() catch |err| {
            if (err == error.WorkerBusy) {
                self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                self.force_snapshot = changed;
                return false;
            }
            return err;
        };
        if (status.theme_error != null and self.theme_error_seen == null) {
            self.theme_error_seen = status.theme_error;
            self.showError(error.ThemeApplyFailed);
        }
        var gate_changed = false;
        if (self.snapshot) |*current| {
            gate_changed = current.read_only == status.writable or current.eof_seen != status.eof_seen;
            changed = changed or current.read_only == status.writable or current.eof_seen != status.eof_seen or current.geometry_revision != status.geometry.revision or current.projection.mode_revision != status.mode_revision or current.applied_theme_revision != status.applied_theme_revision;
            // End-of-life input gates cannot wait behind an appearance update.
            current.read_only = !status.writable;
            current.eof_seen = status.eof_seen;
        }
        if (changed) update: {
            const next = self.service.snapshot(snapshot_allocator) catch |err| {
                self.force_snapshot = true;
                if (err == error.WorkerBusy or err == error.SnapshotUnavailable or err == error.StaleProjection) {
                    self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                    return false;
                }
                return err;
            };
            if (!next.owner.eql(self.owner)) {
                var stale = next;
                stale.deinit(snapshot_allocator);
                return error.StaleOwner;
            }
            if (self.requested_theme) |theme| if (next.applied_theme_revision != theme.revision) {
                var deferred = next;
                deferred.deinit(snapshot_allocator);
                self.force_snapshot = true;
                changed = false;
                break :update;
            };
            if (self.snapshot) |*old| {
                for (@constCast(next.projection.commands)) |*command| {
                    if (command.state != .running) continue;
                    for (old.projection.commands) |prior| if (prior.id == command.id and prior.state == .running) {
                        if (self.commandElapsed(prior)) |elapsed| command.elapsed_ms = @max(command.elapsed_ms orelse 0, elapsed);
                        break;
                    };
                }
                old.deinit(snapshot_allocator);
            }
            self.snapshot = next;
            self.command_snapshot_ns = @import("../platform/realtime.zig").monotonicNs();
            self.displayed_theme = self.requested_theme;
            self.displayed_p3 = self.requested_p3;
            self.next_input = @max(self.next_input, next.input_revision +| 1);
            self.next_geometry = @max(self.next_geometry, next.geometry_revision +| 1);
            self.force_snapshot = false;
            self.blink = true;
            self.last_blink = self.cx.frame_time_ms;
            if (next.read_only) {
                self.cancelPaste();
                self.setPreedit("");
                for (self.pending.items) |item| if (bytePayload(item)) |bytes| self.cx.allocator.free(bytes);
                self.pending.clearRetainingCapacity();
                self.pending_bytes = 0;
            }
        }
        changed = changed or gate_changed or reduced_changed;
        if (!status.writable) {
            self.cancelPaste();
            if (self.preedit.len != 0) self.setPreedit("");
            for (self.pending.items) |item| if (bytePayload(item)) |bytes| self.cx.allocator.free(bytes);
            self.pending.clearRetainingCapacity();
            self.pending_bytes = 0;
        }
        if (self.snapshot == null) {
            self.reported_focus = protocol_focused;
            return changed;
        }
        const snapshot = self.snapshot.?;
        const display_p3 = self.effectiveP3() != null;
        if (self.painting_p3 != display_p3) {
            self.painting_p3 = display_p3;
            self.paint_pending = true;
        }
        if (!snapshot.projection.modes.focus_events or snapshot.read_only or self.control_grant != null) {
            self.reported_focus = protocol_focused;
        } else if (self.pending_paste == null and self.paste_requested == null and self.reported_focus != protocol_focused) {
            // Do not emit FocusOut/FocusIn while a paste confirmation modal is
            // active; sending \x1b[O] advances the backend input sequence and
            // turns commitPaste into error.StaleInput for focus-reporting apps
            // such as Vim.
            self.reported_focus = protocol_focused;
            self.queueProtocolText(if (protocol_focused) "\x1b[I" else "\x1b[O") catch |err| self.showError(err);
        }
        try self.pump();
        // Retain fresh input/mode/notification facts for hidden group members,
        // but do not generate glyph/layout work until the pane is visible.
        if (!self.host.isDisplayedInTree()) {
            // The owned snapshot is already current. Only its glyphs need
            // catching up when revealed; forcing another capture here makes
            // every idle hidden tab copy and decode its viewport each frame.
            self.paint_pending = true;
            return changed;
        }
        try self.resize();
        const now = @import("../platform/realtime.zig").milliseconds(undefined);
        if (self.error_message != null and self.cx.frame_time_ms >= self.error_until_ms) {
            self.error_message = null;
            self.message_root.setDisplay(.none);
            self.message.setDisplay(.none);
            changed = true;
        }
        const value = &self.snapshot.?;
        if (self.scrollbar) |bar| {
            const range = value.projection.scrollback;
            @import("terminal_scrollbar.zig").update(self.cx, bar, range.total_rows, range.viewport_offset, range.viewport_rows, !value.projection.modes.alternate_screen and (self.cx.frame_time_ms < self.scrollbar_until or range.viewport_offset + range.viewport_rows < range.total_rows));
            if (self.cx.frame_time_ms < self.scrollbar_until) self.cx.scheduleRedrawAfterNs(900 * std.time.ns_per_ms);
        }
        const current_input = self.focused and !value.read_only and value.projection.cursor.visible and value.projection.cursor.row < value.projection.visible_rows.len;
        const text_blinking = value.projection.has_blinking_cells;
        const blink_running = self.focused and !value.read_only and !reduced and ((current_input and value.projection.modes.cursor_blinking) or text_blinking);
        if (blink_running != self.blink_running) {
            self.blink_running = blink_running;
            self.last_blink = self.cx.frame_time_ms;
            self.blink = true;
            changed = true;
        }
        if (blink_running and self.cx.frame_time_ms - self.last_blink >= blink_half_period_ms) {
            self.last_blink = self.cx.frame_time_ms;
            self.blink = !self.blink;
            changed = true;
        }
        const command_clock = self.command_info_visible and !value.read_only and !value.projection.modes.alternate_screen and for (value.projection.commands) |command| {
            if (command.state == .running) break true;
        } else false;
        if (command_clock) {
            self.cx.scheduleRedrawAfterNs(250 * std.time.ns_per_ms);
            if (self.cx.frame_time_ms - self.command_timer_ms >= 250) {
                self.command_timer_ms = self.cx.frame_time_ms;
                changed = true;
            }
        }
        if (changed or self.paint_pending or was_focused != self.focused or self.glyphs_pending) {
            try self.render(now);
            self.paint_pending = false;
        }
        if (changed and self.dragging) input.refreshDragSelection(self);
        try self.paintCopySheen();
        _ = self.updateCommandHover();
        if (blink_running) {
            const remaining = @max(1, blink_half_period_ms - (self.cx.frame_time_ms - self.last_blink));
            self.cx.scheduleRedrawAfterNs(@intFromFloat(remaining * std.time.ns_per_ms));
        }
        return changed;
    }
    pub fn motionReduced(self: *const Surface) bool {
        return ui.a11y.preferences.reduceMotion() or self.cx.reduced_motion or self.cx.renderer_reduced_motion;
    }

    fn advanceScrollSettle(self: *Surface) void {
        if (self.pending_scroll != 0) return;
        if (!self.options.text_rendering.smooth_scroll or self.motionReduced()) {
            self.scroll_settle = null;
            // Drag autoscroll keeps its own accumulated movement while captured.
            if (!self.dragging and self.composite.settleScroll(1)) self.force_snapshot = true;
            return;
        }
        if (self.scroll_settle) |*settle| {
            const duration = 90;
            const elapsed = std.math.clamp(self.cx.frame_time_ms - settle.start, 0, duration);
            if (elapsed <= settle.elapsed) return;
            const fraction: f32 = if (elapsed >= duration) 1 else @floatCast(1 - @exp(-4 * (elapsed - settle.elapsed) / duration));
            settle.elapsed = elapsed;
            if (self.composite.settleScroll(fraction)) self.force_snapshot = true;
            if (elapsed >= duration or self.composite.pixel_offset == 0 or self.composite.follow) {
                self.scroll_settle = null;
            } else self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        }
    }

    fn resize(self: *Surface) !void {
        if (self.snapshot.?.read_only or (!self.active and !self.visibleGrouped())) return;
        const rect = self.root.rectFromWorldOrFallback();
        if (rect.w <= self.contentPadding().left + self.contentPadding().right or rect.h <= self.contentPadding().top + self.contentPadding().bottom or self.options.cell_width <= 0 or self.options.row_height <= 0) return;
        const cols: u16 = @intFromFloat(std.math.clamp(@floor((rect.w - self.contentPadding().left - self.contentPadding().right - self.bodyX()) / self.options.cell_width), 1, 65535));
        const rows: u16 = @intFromFloat(std.math.clamp(@floor((rect.h - self.contentPadding().top - self.contentPadding().bottom) / self.options.row_height), 1, 65535));
        if (cols == self.requested_cols and rows == self.requested_rows) return;
        self.service.resize(.{ .revision = self.next_geometry, .cols = cols, .rows = rows }) catch |err| {
            if (err == error.WorkerBusy) return;
            return err;
        };
        self.next_geometry = try std.math.add(u64, self.next_geometry, 1);
        self.requested_cols = cols;
        self.requested_rows = rows;
    }
    fn visibleGrouped(self: *const Surface) bool {
        if (!self.options.grouped) return false;
        var current: ?*ui.Node = self.root;
        while (current) |node| : (current = node.parent) {
            if (node.style.display == .none) return false;
            if (node == self.cx.root) return true;
        }
        return false;
    }
    pub fn contentPadding(self: *const Surface) ui.Padding {
        return S.contentPadding(self.options.grouped);
    }
    pub fn bodyX(self: *const Surface) f32 {
        return if (self.options.timestamps) self.timestamp_width + S.timestamp_gap else 0;
    }
    fn effectiveP3(self: *const Surface) ?DisplayP3Palette {
        return if (self.options.text_rendering.use_display_p3 and self.cx.window_display_p3) self.displayed_p3 else null;
    }

    fn paintPadding(self: *Surface, projection: *const vt.Projection, paint: *PaintColors, width: f32, height: f32) !void {
        const enabled = self.options.text_rendering.padding_fill;
        const alternate = projection.modes.alternate_screen;
        const translucent = canvasTranslucent();
        // The alternate screen only needs its own default fill while the canvas
        // is opaque; a translucent canvas already shows the terminal base.
        self.viewport.setBackground(if (enabled and alternate and !translucent) paint.defaultInk(projection.modes.reverse_colors) else ui.Color.TRANSPARENT);
        self.viewport.setPaintDisplayP3(enabled and alternate and !translucent and paint.p3 != null);
        // All fill geometry is viewport-local. The timestamp gutter is not a cell.
        const start_x = @min(self.bodyX(), width);
        if (!enabled or !alternate or width <= start_x or height <= 0) {
            for (self.edge_strips) |node| node.setDisplay(.none);
            return;
        }

        for (self.edge_strips) |strip| try absolute(self.cx, strip, 0, 0, width, height);
        var top_used: usize = 0;
        var bottom_used: usize = 0;
        var bottom_start: f32 = 0;
        var bottom_color = ui.Color.TRANSPARENT;
        var left_used: usize = 0;
        var right_used: usize = 0;
        for (projection.visible_rows) |row| {
            if (row.cell_count == 0) continue;
            const row_top = self.presentationY(row.viewport_y);
            const y = @max(0, row_top);
            const stop = @min(height, row_top + self.options.row_height);
            if (stop <= y) continue;
            const cells = projection.cells[row.cell_start..][0..row.cell_count];
            const ink = paddingRowColor(cells, paint, projection.modes.reverse_colors);
            if (bottom_start == 0)
                try paintPaddingRun(self.cx, self.edge_strips[0], &top_used, ink, paint.p3 != null, start_x, 0, width - start_x, y);
            bottom_start = stop;
            bottom_color = ink;
            const base = start_x + row.presentation.shift_x;
            const left_width = std.math.clamp(base, start_x, width);
            const end = std.math.clamp(base + @as(f32, @floatFromInt(cells.len)) * self.options.cell_width, start_x, width);
            try paintPaddingRun(self.cx, self.edge_strips[2], &left_used, ink, paint.p3 != null, start_x, y, left_width - start_x, stop - y);
            try paintPaddingRun(self.cx, self.edge_strips[3], &right_used, ink, paint.p3 != null, end, y, width - end, stop - y);
        }
        try paintPaddingRun(self.cx, self.edge_strips[1], &bottom_used, bottom_color, paint.p3 != null, start_x, bottom_start, width - start_x, height - bottom_start);
        hideUnusedPadding(self.edge_strips[0], top_used);
        hideUnusedPadding(self.edge_strips[1], bottom_used);
        hideUnusedPadding(self.edge_strips[2], left_used);
        hideUnusedPadding(self.edge_strips[3], right_used);
    }

    // Only extend a uniform TUI row. Mixed rows and default cells already
    // have the viewport backdrop, so local highlights stay inside the grid.
    fn paddingRowColor(cells: []const vt.Cell, paint: *PaintColors, reverse: bool) ui.Color {
        var ink: ?ui.Color = null;
        for (cells) |cell| {
            if (cell.width == .wide_tail) continue;
            const inverse = cell.attributes & (1 << 4) != 0;
            if (!inverse and cell.background == .default) return ui.Color.TRANSPARENT;
            const color = if (inverse)
                paint.resolve(cell.foreground, paint.defaultInk(!reverse))
            else
                paint.resolve(cell.background, paint.defaultInk(reverse));
            if (ink) |previous| {
                if (!ui.Color.eql(previous, color)) return ui.Color.TRANSPARENT;
            } else ink = color;
        }
        return ink orelse ui.Color.TRANSPARENT;
    }

    fn render(self: *Surface, _: i64) !void {
        if (self.glyph_budget_frame != self.cx.frame_count) {
            self.glyph_budget_frame = self.cx.frame_count;
            // The first frame also pays for cold fonts and row layout. Later
            // frames can fill larger batches without repeating that work.
            self.glyph_budget_remaining = if (self.glyphs_pending) 96 else 24;
        }
        self.glyphs_pending = false;
        defer if (self.glyphs_pending) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        const projection = &self.snapshot.?.projection;
        var paint = PaintColors.init(&projection.colors, self.displayed_theme, self.effectiveP3(), self.options.text_rendering.force_theme_palette);
        // Retain explicit ANSI, OSC and wide-gamut colors, dim only the stock ink.
        paint.idle_dark = self.options.grouped and !self.active and paint.p3 == null and app_theme.isDefaultDark() and
            ui.Color.eql(ui.Color.hex(projection.colors.foreground), app_theme.baseColors().fg_1) and
            ui.Color.eql(ui.Color.hex(projection.colors.background), app_theme.baseColors().terminal);
        // The window material supplies the canvas fill. Cell and OSC
        // background colors still belong to the terminal projection.
        if (self.root.getBackground().a != 0) self.root.setBackground(ui.Color.TRANSPARENT);
        const bounds = self.root.rectFromWorldOrFallback();
        const padding = self.contentPadding();
        const row_width = @max(0, bounds.w - padding.left - padding.right);
        const viewport_height = @max(0, bounds.h - padding.top - padding.bottom);
        try absolute(self.cx, self.viewport, padding.left, padding.top, row_width, viewport_height);
        try self.paintPadding(projection, &paint, row_width, viewport_height);
        while (self.rows.items.len < projection.visible_rows.len) {
            try self.rows.ensureUnusedCapacity(self.cx.allocator, 1);
            const test_id = try std.fmt.allocPrint(self.cx.allocator, "terminal.surface.row.{d}", .{self.rows.items.len});
            errdefer self.cx.allocator.free(test_id);
            const root = try ui.boxStyled(self.cx, S.row, .{});
            errdefer self.cx.destroyDetached(root);
            root.meta.ownership.meta.test_id = test_id;
            const selected = try ui.box(self.cx, .{ .position = .absolute, .background = S.selection(self.cx.tokens), .overflow = .hidden, .overflow_hidden = true, .hit_behavior = .pass_through }, .{});
            errdefer self.cx.destroyDetached(selected);
            selected.setDisplay(.none);
            // Paint the selection before glyphs: opaque terminal theme colors
            // must remain a background rather than covering the selected ink.
            try root.appendChild(self.cx.allocator, selected);
            try self.viewport.appendChild(self.cx.allocator, root);
            self.rows.appendAssumeCapacity(.{ .root = root, .test_id = test_id, .selected = selected });
        }
        while (self.rows.items.len > projection.visible_rows.len) {
            var row = self.rows.pop().?;
            self.releaseGlyphs(&row);
            self.cx.detachChild(self.viewport, row.root);
            self.cx.destroyDetached(row.root);
            self.cx.allocator.free(row.test_id);
        }
        // Keep shaped glyphs with their document row as the viewport moves.
        // Match every retained row before painting, so newly exposed rows only
        // reuse nodes belonging to content that has left the viewport.
        for (projection.visible_rows) |value| {
            const target = value.viewport_y;
            if (self.rows.items[target].content_id) |id| if (std.meta.eql(id, value.id)) continue;
            if (target + 1 < self.rows.items.len) {
                if (self.rows.items[target + 1].content_id) |id| if (std.meta.eql(id, value.id)) {
                    std.mem.swap(Row, &self.rows.items[target], &self.rows.items[target + 1]);
                    std.mem.swap([]u8, &self.rows.items[target].test_id, &self.rows.items[target + 1].test_id);
                    continue;
                };
            }
            for (self.rows.items, 0..) |cached, index| {
                if (cached.content_id) |id| if (std.meta.eql(id, value.id)) {
                    std.mem.swap(Row, &self.rows.items[target], &self.rows.items[index]);
                    // Query ids belong to viewport slots, not recycled content.
                    std.mem.swap([]u8, &self.rows.items[target].test_id, &self.rows.items[index].test_id);
                    break;
                };
            }
        }
        const deco = decorationLayout(self.options.row_height, self.options.ascent, self.options.descent, self.cx.window_scale);
        for (projection.visible_rows) |value| self.rows.items[value.viewport_y].layout = value.presentation;
        try input.renderSelection(self);
        var color_digest = std.hash.Wyhash.init(0);
        std.hash.autoHash(&color_digest, .{ projection.colors, projection.modes.reverse_colors, paint.p3 != null, paint.idle_dark });
        if (paint.p3) |wide| color_digest.update(std.mem.asBytes(&wide));
        if (paint.theme) |theme| if (paint.nearest != null) std.hash.autoHash(&color_digest, theme.ansi);
        const color_hash = color_digest.final();
        for (projection.visible_rows) |value| {
            const row = &self.rows.items[value.viewport_y];
            row.content_id = value.id;
            row.root.meta.ownership.meta.test_id = switch (value.application_kind) {
                1 => "terminal.command.record",
                2, 3, 4 => "terminal.command.output",
                else => row.test_id,
            };
            row.selected.setBackground(paint.selectionBackground(S.selection(self.cx.tokens)));
            row.selected.setPaintDisplayP3(paint.p3 != null);
            const row_y = self.presentationY(value.viewport_y);
            try absolute(self.cx, row.root, 0, row_y, row_width, self.options.row_height);
            if (value.presentation.donation_qr) |slice| {
                try row.donation_qr.update(self.cx, row.root, slice, self.bodyX() + record_geometry.result_inset, 0, self.options.row_height);
            } else row.donation_qr.hide();
            const first_article = value.application_record_id != 0 and (value.viewport_y == 0 or projection.visible_rows[value.viewport_y - 1].application_record_id != value.application_record_id);
            if (first_article) {
                if (row.article == null) {
                    const article = try ui.box(self.cx, .{ .position = .absolute, .border = .{ .radius = 8 }, .hit_behavior = .pass_through }, .{});
                    errdefer self.cx.destroyDetached(article);
                    article.meta.ownership.meta.test_id = "terminal.command.article";
                    try row.root.insertChildBefore(self.cx.allocator, article, row.root.children.items[0]);
                    row.article = article;
                }
                row.article.?.setDisplay(.flex);
                const art_kind: u8 = if (value.application_state == 2) 3 else value.application_kind;
                const art = record_geometry.articleSpan(self.bodyX(), row_width);
                try records_style.styleArticle(self.cx, row.article.?, art_kind, art.w, value.presentation.article_height);
                try absolute(self.cx, row.article.?, art.x, value.presentation.article_y - row_y, art.w, value.presentation.article_height);
            } else if (row.article) |article| article.setDisplay(.none);
            const current = !self.snapshot.?.read_only and projection.cursor.visible and value.viewport_y == projection.cursor.row;
            row.root.setBackground(if (value.application_record_id == 0 and current and self.options.highlight) S.inputHighlight(self.cx.tokens) else ui.Color.TRANSPARENT);
            const cells = projection.cells[value.cell_start .. value.cell_start + value.cell_count];
            const has_text = for (cells) |cell| {
                if (std.mem.trim(u8, projection.grapheme(cell), " \t\r\n").len > 0) break true;
            } else false;
            const stamp = value.submitted_wallclock_ms orelse value.received_wallclock_ms;
            const header = value.application_kind == 1 and value.id[1] == 0;
            // The active logical line has no command time until Return. Match
            // its logical start too, so a wrapped input stays unstamped.
            const cursor_line = if (projection.cursor.visible and projection.cursor.row < projection.visible_rows.len) projection.visible_rows[projection.cursor.row] else null;
            const pending_input = !self.snapshot.?.read_only and value.application_record_id == 0 and value.submitted_wallclock_ms == null and if (cursor_line) |line|
                std.meta.eql(value.logical_start_id orelse value.id, line.logical_start_id orelse line.id)
            else
                false;
            try self.renderTime(row, if (has_text and !pending_input and (value.application_record_id == 0 or header)) stamp else null, &paint);
            const show_marker = header and self.composite.showCommandMarker(projection.cols);
            if (header and stamp != null and record_geometry.showRecordTime(self.bodyX(), row_width, show_marker, self.options.cell_width)) {
                const time = try self.rowText(row, "record_time", records_style.recordTime, "", "terminal.command.time");
                time.setDisplay(.flex);
                var clock: [19]u8 = undefined;
                const text = try input.localDateTimestamp(&clock, stamp.?);
                if (time.getText()) |old| if (!std.mem.eql(u8, old.content, text)) try time.setTextContent(self.cx.allocator, text);
                var time_props = time.getText().?;
                time_props.color = paint.fromSrgb(@import("app_theme.zig").current().fg_3);
                time_props.line_height = self.options.row_height / time_props.font_size;
                time_props.baseline_ratio = deco.baseline_ratio;
                paint.prepareText(self.options.text_rendering, &time_props, self.textBackdrop(&paint));
                time.setText(time_props);
                const time_slot = record_geometry.timeSpan(self.bodyX(), row_width);
                try absolute(self.cx, time, time_slot.x, 0, time_slot.w, self.options.row_height);
            } else if (row.record_time) |time| time.setDisplay(.none);
            if (show_marker) {
                const marker = try self.rowText(row, "marker", records_style.markerText, "ZeroWork", "terminal.command.source");
                marker.setStyleInline(self.cx.allocator, records_style.markerBox(self.cx.tokens));
                marker.setDisplay(.flex);
                var marker_props = marker.getText().?;
                marker_props.color = @import("app_theme.zig").current().accent_ink;
                marker.setText(marker_props);
                records_style.place(self.cx, marker, self.bodyX() + record_geometry.padding_inline, records_style.markerTop(self.options.row_height), records_style.marker_width, records_style.marker_height);
            } else if (row.marker) |marker| marker.setDisplay(.none);
            // Settled records show a result glyph; pending records state their
            // phase in text, where a leading "…" reads as part of that line.
            if ((value.application_kind == 2 or value.application_kind == 3) and value.id[1] == (1 << 32)) {
                const icon = try self.rowText(row, "status_icon", records_style.resultText, "", "terminal.command.state");
                icon.setDisplay(.flex);
                const glyph_label: []const u8 = if (value.application_kind == 2) "✓" else "!";
                if (icon.getText()) |old| if (!std.mem.eql(u8, old.content, glyph_label)) try icon.setTextContent(self.cx.allocator, glyph_label);
                var props = icon.getText().?;
                props.color = records_style.resultColor(value.application_kind);
                props.line_height = self.options.row_height / props.font_size;
                props.baseline_ratio = deco.baseline_ratio;
                icon.setText(props);
                records_style.place(self.cx, icon, self.bodyX() + record_geometry.padding_inline, 0, records_style.result_icon_width, self.options.row_height);
            } else if (row.status_icon) |icon| icon.setDisplay(.none);
            var hash = std.hash.Wyhash.init(0);
            hash.update(std.mem.asBytes(&value.id));
            for (cells) |cell| {
                var style_cell = cell;
                // Grapheme arena offsets change when a row moves in a snapshot;
                // only its text and style determine whether glyphs need work.
                style_cell.grapheme_start = 0;
                std.hash.autoHash(&hash, style_cell);
                hash.update(projection.grapheme(cell));
                if (cell.attributes & (1 << 3) != 0) {
                    hash.update(std.mem.asBytes(&self.blink));
                    hash.update(std.mem.asBytes(&self.focused));
                }
            }
            std.hash.autoHash(&hash, .{ @as(u32, @bitCast(row_width)), row.record_time != null and row.record_time.?.style.display != .none, row.layout.article_height > 0 });
            std.hash.autoHash(&hash, @as(u32, @bitCast(value.presentation.shift_x)));
            std.hash.autoHash(&hash, color_hash);
            std.hash.autoHash(&hash, row.selected_columns);
            if (self.displayed_theme) |theme| {
                if (row.selected_columns != null) std.hash.autoHash(&hash, .{ theme.selection, theme.selection_fg });
            }
            std.hash.autoHash(&hash, .{ @as(u32, @bitCast(self.cx.window_scale)), @as(u32, @bitCast(self.options.font_size)), @as(u32, @bitCast(self.options.row_height)), @as(u32, @bitCast(self.options.cell_width)), self.options.family_id, self.options.weight, self.options.foreground, self.options.background, self.options.timestamps });
            if (row.hash != hash.final() or row.pending_hash != null) {
                if (row.pending_hash != hash.final()) {
                    row.pending_hash = hash.final();
                    row.pending_col = 0;
                    row.pending_glyphs = 0;
                }
                if (try self.renderGlyphs(row, cells, projection, &paint, deco)) {
                    row.hash = hash.final();
                    row.pending_hash = null;
                }
            }
        }
        try self.renderCommands();
        try self.renderCaret();
        try self.buildDocument();
        if (self.timing) |trace| trace.applied(self.snapshot.?.output_sequence);
        // Changed text, geometry and caret nodes already mark the scene dirty.
        // During the host's layout hook this frame paints them immediately;
        // requesting a second frame here kept idle caret ticks repainting twice.
    }
    pub fn setCommandInfoVisible(self: *Surface, visible: bool) void {
        if (self.command_info_visible == visible) return;
        self.command_info_visible = visible;
        self.force_snapshot = true;
        self.cx.requestRedraw();
    }
    pub fn commandEvidence(self: *Surface, value: vt.Command) vt.Command {
        var command = value;
        const id = command.ai_execution_id orelse return command;
        const receipt = self.service.executionSnapshot() catch return command;
        if (!receipt.owner.eql(self.owner) or receipt.completion_source != .private_protocol or receipt.execution_id == null or !receipt.execution_id.?.eql(id)) return command;
        if (receipt.process) |process| {
            if (process.foreground_finished) {
                command.exit_code = if (process.exit_code) |code| code else null;
                command.state = if (command.exit_code) |code| (if (code == 0) .succeeded else .failed) else .unknown;
                return command;
            }
        }
        switch (receipt.state) {
            .running, .awaiting_start_boundary, .awaiting_submit, .awaiting_accept, .handed_off => {
                command.state = .running;
                command.exit_code = null;
                command.end_ms = null;
            },
            else => {},
        }
        return command;
    }
    pub fn commandElapsed(self: *const Surface, command: vt.Command) ?u64 {
        const base = command.elapsed_ms orelse return null;
        if (command.state != .running) return base;
        if (self.snapshot) |snap| if (snap.read_only) return base;
        const extra = @max(0, @import("../platform/realtime.zig").monotonicNs() - self.command_snapshot_ns);
        return base +| @as(u64, @intCast(@divTrunc(extra, std.time.ns_per_ms)));
    }
    fn commandAtRow(self: *const Surface, row: u64) ?vt.Command {
        const snapshot = self.snapshot orelse return null;
        if (snapshot.projection.modes.alternate_screen) return null;
        for (snapshot.projection.commands) |command| if (command.screen_row != null and command.screen_row.? == row) return command;
        return null;
    }
    fn commandColor(state: vt.CommandState) ui.Color {
        const colors = @import("app_theme.zig").current();
        return switch (state) {
            .running => colors.accent,
            .succeeded => colors.ok_ink,
            .failed => colors.danger,
            .unknown => colors.fg_3,
        };
    }
    fn annotationText(self: *Surface, text: []const u8, id: []const u8) !*ui.Node {
        const node = try ui.text(self.cx, text, .{ .font_size = 10.5, .line_height = 14.0 / 10.5, .color = @import("app_theme.zig").current().fg_2, .font_family = self.options.family_id, .use_monospace_font = self.options.family_id == 0, .selectable = false });
        node.meta.ownership.meta.test_id = id;
        return node;
    }
    fn renderCommands(self: *Surface) !void {
        const projection = &self.snapshot.?.projection;
        for (projection.visible_rows) |value| {
            const row = &self.rows.items[value.viewport_y];
            row.command_id = null;
            if (row.command_info) |node| node.setDisplay(.none);
            if (projection.modes.alternate_screen or value.application_kind != 0) continue;
            const command = self.commandEvidence(self.commandAtRow(projection.scrollback.viewport_offset + value.viewport_y) orelse continue);
            row.command_id = command.id;
            if (!self.command_info_visible) continue;
            if (row.command_info == null) {
                const group = try ui.box(self.cx, @import("command_annotation_styles.zig").metadataTag(self.options.row_height), .{});
                group.meta.ownership.meta.test_id = "terminal.command.metadata";
                const ai = try @import("command_annotation_styles.zig").mountAiTag(self.cx, self.options.family_id, self.options.row_height);
                const code = try self.annotationText("", "terminal.command.metadata.code");
                const elapsed = try self.annotationText("", "terminal.command.metadata.elapsed");
                try group.appendChild(self.cx.allocator, ai);
                try group.appendChild(self.cx.allocator, code);
                try group.appendChild(self.cx.allocator, elapsed);
                try row.root.appendChild(self.cx.allocator, group);
                row.command_info = group;
                row.command_ai = ai;
                row.command_code = code;
                row.command_elapsed = elapsed;
            }
            row.command_ai.?.setDisplay(if (command.ai_execution_id != null) .flex else .none);
            if (row.command_style_row_height != self.options.row_height or row.command_style_family_id != self.options.family_id) {
                @import("command_annotation_styles.zig").applyAiTag(self.cx, row.command_ai.?, self.options.family_id, self.options.row_height);
                row.command_info.?.setStyleInline(self.cx.allocator, @import("command_annotation_styles.zig").metadataTag(self.options.row_height));
                row.command_style_row_height = self.options.row_height;
                row.command_style_family_id = self.options.family_id;
            }
            var code_buffer: [32]u8 = undefined;
            const code = if (command.exit_code) |exit| try std.fmt.bufPrint(&code_buffer, "EXIT {d}", .{exit}) else "—";
            if (row.command_code.?.getText()) |old| if (!std.mem.eql(u8, old.content, code)) try row.command_code.?.setTextContent(self.cx.allocator, code);
            row.command_code.?.setTextColor(commandColor(command.state));
            var elapsed_buffer: [40]u8 = undefined;
            const elapsed_str = try annotations.duration(&elapsed_buffer, self.commandElapsed(command));
            if (row.command_elapsed.?.getText()) |old| if (!std.mem.eql(u8, old.content, elapsed_str)) try row.command_elapsed.?.setTextContent(self.cx.allocator, elapsed_str);
            row.command_elapsed.?.setTextColor(@import("app_theme.zig").current().fg_2);
            row.command_info.?.setDisplay(.flex);
        }
        _ = self.updateCommandHover();
    }
    fn hoveredCommand(self: *const Surface) ?u64 {
        const snapshot = self.snapshot orelse return null;
        if (snapshot.projection.modes.alternate_screen) return null;
        const viewport = self.viewport.globalRect();
        if (self.cx.mouse_x < viewport.x or self.cx.mouse_x > viewport.x + viewport.w or self.cx.mouse_y < viewport.y or self.cx.mouse_y > viewport.y + viewport.h) return null;
        const y = self.cx.mouse_y - viewport.y;
        for (snapshot.projection.visible_rows) |row| {
            const top = self.presentationY(row.viewport_y);
            if (y < top or y >= top + self.options.row_height or row.application_kind != 0) continue;
            const absolute_row = snapshot.projection.scrollback.viewport_offset + row.viewport_y;
            for (snapshot.projection.commands) |command| if (annotations.coversRow(command, absolute_row)) return command.id;
        }
        return null;
    }
    fn updateCommandHover(self: *Surface) bool {
        const hovered = self.hoveredCommand();
        var changed = false;
        for (self.rows.items) |row| if (row.command_info) |node| {
            const visible = self.command_info_visible and row.command_id != null and self.selection == null and (hovered == null or hovered.? != row.command_id.?);
            const target: @TypeOf(node.style.display) = if (visible) .flex else .none;
            if (node.style.display != target) {
                node.setDisplay(target);
                changed = true;
            }
        };
        return changed;
    }
    fn textBackdrop(self: *const Surface, paint: *PaintColors) ui.Color {
        return if (paint.p3 != null or paint.idle_dark) paint.defaultInk(false) else self.options.background;
    }

    fn renderTime(self: *Surface, row: *Row, timestamp: ?i64, paint: *PaintColors) !void {
        if (!self.options.timestamps or timestamp == null) {
            if (row.time) |time| time.setDisplay(.none);
            return;
        }
        const time = try self.rowText(row, "time", S.timestamp, "", "terminal.timestamp");
        time.setDisplay(.flex);
        var bytes: [8]u8 = undefined;
        const stamp = try input.localTimestamp(&bytes, timestamp.?);
        if (time.getText()) |props| if (!std.mem.eql(u8, props.content, stamp)) try time.setTextContent(self.cx.allocator, stamp);
        var props = time.getText().?;
        props.font_family = self.options.family_id;
        props.use_monospace_font = self.options.family_id == 0;
        props.line_height = self.options.row_height / props.font_size;
        props.color = paint.fromSrgb(self.cx.tokens.tokens.color.fg_secondary);
        paint.prepareText(self.options.text_rendering, &props, self.textBackdrop(paint));
        time.setText(props);
        try absolute(self.cx, time, S.timestamp_x, S.timestamp_y, self.timestamp_width, self.options.row_height);
    }
    fn rowText(self: *Surface, row: *Row, comptime field: []const u8, comptime style: anytype, content: []const u8, test_id: []const u8) !*ui.Node {
        if (@field(row, field)) |node| return node;
        const node = try ui.textStyled(self.cx, style, content);
        errdefer self.cx.destroyDetached(node);
        node.meta.ownership.meta.test_id = test_id;
        try row.root.appendChild(self.cx.allocator, node);
        @field(row, field) = node;
        return node;
    }
    pub fn presentationY(self: *const Surface, index: usize) f32 {
        if (self.snapshot) |snap| if (index < snap.projection.visible_rows.len) return @import("terminal_record_geometry.zig").rowY(snap.projection.visible_rows[index].presentation, index, self.options.row_height);
        return @as(f32, @floatFromInt(index)) * self.options.row_height;
    }
    fn releaseGlyphs(self: *Surface, row: *Row) void {
        for (row.glyphs.items) |glyph| if (glyph.drawing) |drawing| self.cx.allocator.destroy(drawing);
        row.glyphs.deinit(self.cx.allocator);
    }
    fn renderGlyphs(self: *Surface, row: *Row, cells: []const vt.Cell, projection: *const vt.Projection, paint: *PaintColors, deco: DecorationLayout) !bool {
        var used = row.pending_glyphs;
        var col = row.pending_col;
        var complete = true;
        const clip_right: ?f32 = if (row.record_time != null and row.record_time.?.style.display != .none)
            record_geometry.headerClipRight(self.bodyX(), row.root.style.width.px)
        else if (row.layout.article_height > 0)
            record_geometry.contentClipRight(self.bodyX(), row.root.style.width.px)
        else
            null;
        while (col < cells.len) {
            const cell = cells[col];
            const start = col;
            col += 1;
            const span_cols: usize = if (cell.width == .wide_lead) 2 else 1;
            if (clip_right) |limit| if (self.bodyX() + row.layout.shift_x + @as(f32, @floatFromInt(start + span_cols)) * self.options.cell_width > limit) continue;
            if (cell.width == .wide_tail) continue;
            var text = projection.grapheme(cell);
            const selected = row.isSelected(start, span_cols);
            if (text.len == 0 and cell.background == .default and cell.attributes == 0 and !projection.modes.reverse_colors) continue;
            // Keep complex graphemes at their exact VT columns. Adjacent ASCII
            // cells share one native text run instead of two nodes per cell.
            // fixed advance preserves the terminal grid even for ligatures.
            var ascii: [500]u8 = undefined;
            if (asciiCell(cell, projection)) {
                ascii[0] = text[0];
                while (col < cells.len and col - start < ascii.len) : (col += 1) {
                    const next = cells[col];
                    if (!asciiCell(next, projection) or !sameCellStyle(cell, next) or row.isSelected(col, 1) != selected) break;
                    if (clip_right) |limit| if (self.bodyX() + row.layout.shift_x + @as(f32, @floatFromInt(col + 1)) * self.options.cell_width > limit) break;
                    ascii[col - start] = projection.grapheme(next)[0];
                }
                text = ascii[0 .. col - start];
            }
            if (used == row.glyphs.items.len) {
                if (self.glyph_budget_remaining == 0 and row.layout.article_height > 0) {
                    self.glyphs_pending = true;
                    col = start;
                    complete = false;
                    break;
                }
                if (row.layout.article_height > 0) self.glyph_budget_remaining -|= 1;
                try row.glyphs.ensureUnusedCapacity(self.cx.allocator, 1);
                const node = try ui.text(self.cx, "", .{ .selectable = false });
                errdefer {
                    if (node.parent) |parent| self.cx.detachChild(parent, node);
                    self.cx.destroyDetached(node);
                }
                try row.root.appendChild(self.cx.allocator, node);
                row.glyphs.appendAssumeCapacity(.{ .node = node });
            }
            const glyph = &row.glyphs.items[used];
            var fg = paint.resolve(cell.foreground, paint.defaultInk(!projection.modes.reverse_colors));
            var bg = paint.resolve(cell.background, paint.defaultInk(projection.modes.reverse_colors));
            if (cell.attributes & (1 << 4) != 0) std.mem.swap(ui.Color, &fg, &bg);
            if (selected) fg = paint.selectionInk(fg);
            if (cell.attributes & (1 << 6) != 0) fg.a = @intCast(@as(u16, fg.a) / 2);
            const hide_ink = self.cellInkHidden(cell);
            if (hide_ink) fg.a = 0;
            var props = glyph.node.getText().?;
            const decorated = cell.attributes & (1 << 5) != 0 or (cell.underline != 0 and cell.underline != 2);
            const spans: []ui.types.TextSpan = if (!decorated)
                &.{}
            else
                try self.cx.allocator.alloc(ui.types.TextSpan, 1);
            var published = false;
            errdefer if (!published and spans.len > 0) self.cx.allocator.free(spans);
            try props.setContent(self.cx.allocator, if (text.len == 0) " " else text);
            props.font_size = self.options.font_size;
            props.line_height = self.options.row_height / self.options.font_size;
            props.baseline_ratio = deco.baseline_ratio;
            props.font_weight = if (cell.attributes & 1 != 0) @min(@as(u16, 900), self.options.weight +| 300) else self.options.weight;
            props.font_family = self.options.family_id;
            props.use_monospace_font = self.options.family_id == 0;
            props.use_italic_font = cell.attributes & 2 != 0;
            props.monospace_char_width = self.options.cell_width;
            props.strikethrough = cell.attributes & (1 << 5) != 0;
            props.color = fg;
            const selection_bg = row.selected.getBackground();
            const background_hint = if (selected) ui.Color.lerp(bg, selection_bg.withAlpha(255), @as(f32, @floatFromInt(selection_bg.a)) / 255) else bg;
            paint.prepareText(self.options.text_rendering, &props, background_hint);
            fg = props.color;
            if (spans.len > 0) spans[0] = .{ .start = 0, .end = @intCast(props.content.len), .strikethrough = props.strikethrough, .underline = cell.underline != 0 and cell.underline != 2, .underline_color = if (hide_ink) ui.Color.TRANSPARENT else paint.resolve(cell.underline_color, fg), .underline_style = switch (cell.underline) {
                3 => .wavy,
                4 => .dotted,
                5 => .dashed,
                else => .solid,
            }, .underline_thickness = 1, .underline_offset = if (cell.underline == 3) deco.wavy_underline_offset else deco.underline_offset };
            props.spans = spans;
            props.spans_owned = spans.len > 0;
            const graphic = cell_graphics.codepoint(text);
            if (graphic != null and glyph.drawing == null) {
                const drawing = try self.cx.allocator.create(cell_graphics.Drawing);
                drawing.* = .{};
                glyph.drawing = drawing;
                glyph.node.setCustomDraw(cell_graphics.Drawing.draw, drawing);
            }
            if (glyph.drawing) |drawing| {
                glyph.node.setPaintDisplayP3(paint.p3 != null);
                drawing.* = .{ .cp = graphic orelse 0, .color = fg, .font_size = self.options.font_size, .scale = self.cx.window_scale };
                // Keep the source grapheme and cell bounds; only replace its ink.
                if (graphic != null) props.color = ui.Color.TRANSPARENT;
                glyph.node.markRenderDirty();
            }
            glyph.node.setTextFixedBounds(props);
            published = true;
            // Reverse video paints the default background as an explicit fill
            // only while the canvas is opaque.
            const has_background = cell.background != .default or cell.attributes & (1 << 4) != 0 or (projection.modes.reverse_colors and !canvasTranslucent());
            // Cell backgrounds belong below the selection; text stays above it.
            if (has_background and glyph.background == null) {
                const background = try leaf(self.cx, bg);
                errdefer self.cx.destroyDetached(background);
                try row.root.insertChildBefore(self.cx.allocator, background, row.selected);
                glyph.background = background;
            }
            glyph.node.setBackground(ui.Color.TRANSPARENT);
            glyph.node.setDisplay(.flex);
            const x = self.bodyX() + row.layout.shift_x + @as(f32, @floatFromInt(start)) * self.options.cell_width;
            const width = self.options.cell_width * @as(f32, @floatFromInt(if (cell.width == .wide_lead) @as(usize, 2) else col - start));
            try absolute(self.cx, glyph.node, x, 0, width, self.options.row_height);
            if (glyph.background) |background| {
                background.setDisplay(if (has_background) .flex else .none);
                background.setBackground(bg);
                background.setPaintDisplayP3(paint.p3 != null);
                try absolute(self.cx, background, x, 0, width, self.options.row_height);
            }
            if (cell.attributes & (1 << 8) != 0 and glyph.overline == null) {
                const line = try leaf(self.cx, fg);
                errdefer self.cx.destroyDetached(line);
                try row.root.appendChild(self.cx.allocator, line);
                glyph.overline = line;
            }
            if (glyph.overline) |line| {
                line.setDisplay(if (cell.attributes & (1 << 8) != 0) .flex else .none);
                line.setBackground(fg);
                line.setPaintDisplayP3(paint.p3 != null);
                try absolute(self.cx, line, x, deco.overline_y, width, 1);
            }
            if (cell.underline == 2 and glyph.double_underline == null) {
                const line = try leaf(self.cx, ui.Color.TRANSPARENT);
                errdefer self.cx.destroyDetached(line);
                try row.root.appendChild(self.cx.allocator, line);
                glyph.double_underline = line;
            }
            if (glyph.double_underline) |line| {
                line.setDisplay(if (cell.underline == 2) .flex else .none);
                line.setPaintDisplayP3(paint.p3 != null);
                const color = if (hide_ink) ui.Color.TRANSPARENT else paint.resolve(cell.underline_color, fg);
                line.setStyleInline(self.cx.allocator, .{ .border_top_width = 1, .border_bottom_width = 1, .border_top_color = color, .border_bottom_color = color });
                try absolute(self.cx, line, x, deco.double_underline_y, width, 4);
            }
            used += 1;
        }
        for (row.glyphs.items[used..]) |glyph| {
            glyph.node.setDisplay(.none);
            if (glyph.background) |background| background.setDisplay(.none);
            if (glyph.overline) |line| line.setDisplay(.none);
            if (glyph.double_underline) |line| line.setDisplay(.none);
        }
        row.pending_col = col;
        row.pending_glyphs = used;
        return complete;
    }
    pub fn setCommandCaret(self: *Surface, advance: f32) void {
        if (self.command_caret_advance == advance) return;
        self.command_caret_advance = advance;
        if (self.snapshot != null) self.renderCaret() catch {};
        self.renderPreedit() catch {};
        self.cx.requestRedraw();
    }
    fn renderCaret(self: *Surface) !void {
        const value = &self.snapshot.?;
        const cursor = value.projection.cursor;
        const show = !value.read_only and (self.active or self.options.grouped) and cursor.visible and cursor.row < value.projection.visible_rows.len and (self.reduced_motion or !self.focused or self.blink or !value.projection.modes.cursor_blinking);
        self.caret.setDisplay(if (show) .flex else .none);
        if (!show) return;
        var x = self.bodyX() + @as(f32, @floatFromInt(cursor.col)) * self.options.cell_width + self.command_caret_advance;
        var y = self.presentationY(cursor.row);
        var width = self.options.cell_width;
        var height = self.options.row_height;
        if (self.preedit.len != 0) x += self.measured(self.preedit[0..self.preedit_cursor]);
        const shape: @TypeOf(cursor.shape) = if (self.displayed_theme != null) cursor.shape else switch (self.options.cursor_style) {
            .block => .block,
            .bar => .bar,
            .underline => .underline,
        };
        switch (shape) {
            .block, .hollow => {},
            .bar => width = 2,
            .underline => {
                height = 2;
                y += self.options.row_height - height;
            },
        }
        var paint = PaintColors.init(&value.projection.colors, self.displayed_theme, self.effectiveP3(), false);
        const original_cursor = paint.cursorBackground(self.options.cursor);
        const cursor_color = if (self.options.grouped and !self.active and paint.p3 == null and app_theme.isDefaultDark() and ui.Color.eql(original_cursor, group_styles.dark_focus)) group_styles.dark_idle_cursor else original_cursor;
        if (self.caret_glyph) |glyph| glyph.setDisplay(.none);
        const solid_block = self.focused and shape == .block;
        if (solid_block and self.preedit.len == 0 and self.command_caret_advance == 0) {
            const row = value.projection.visible_rows[cursor.row];
            const cells = value.projection.cells[row.cell_start..][0..row.cell_count];
            if (cursor.col < cells.len) {
                var column = cursor.col;
                if (cells[column].width == .wide_tail) column -|= 1;
                const cell = cells[column];
                if (cell.width == .wide_lead) width *= 2;
                x -= @as(f32, @floatFromInt(cursor.col - column)) * self.options.cell_width;
                // Themes without explicit cursor ink still need a readable
                // glyph under an opaque block, even on a matching background.
                const cursor_text = paint.cursorInk() orelse colors_math.ensureContrast(paint.defaultInk(false), cursor_color, 4.5, paint.p3 != null);
                try self.paintCaretGlyph(cell, value.projection.grapheme(cell), cursor_text, cursor_color, width, height, &paint);
            }
        }
        self.caret.setPaintDisplayP3(paint.p3 != null);
        const hollow = shape == .hollow or (!self.focused and shape == .block);
        const stroke: f32 = if (hollow) 1 else 0;
        if (self.caret.style.border.width != stroke) self.caret.setBorderWidth(stroke);
        self.caret.setBorderColor(cursor_color);
        self.caret.setBackground(if (hollow) ui.Color.TRANSPARENT else cursor_color.withAlpha(if (solid_block) 255 else if (self.focused) 160 else 65));
        try absolute(self.cx, self.caret, x, y, width, height);
        try self.renderPreedit();
    }
    fn cellInkHidden(self: *const Surface, cell: vt.Cell) bool {
        return cell.attributes & (1 << 7) != 0 or
            (cell.attributes & (1 << 3) != 0 and self.focused and !self.reduced_motion and !self.blink);
    }

    fn paintCaretGlyph(self: *Surface, cell: vt.Cell, text: []const u8, ink: ui.Color, background: ui.Color, width: f32, height: f32, paint: *const PaintColors) !void {
        if (text.len == 0 or self.cellInkHidden(cell)) return;
        const glyph = self.caret_glyph orelse node: {
            const node = try ui.text(self.cx, "", .{ .selectable = false });
            errdefer self.cx.destroyDetached(node);
            (try node.style.ensureExtFallible(self.cx.allocator)).hit_behavior = .pass_through;
            try self.caret.appendChild(self.cx.allocator, node);
            node.setCustomDraw(cell_graphics.Drawing.draw, &self.caret_drawing);
            self.caret_glyph = node;
            break :node node;
        };
        if (!std.mem.eql(u8, glyph.getText().?.content, text)) try glyph.setTextContent(self.cx.allocator, text);
        var props = glyph.getText().?;
        props.font_size = self.options.font_size;
        props.line_height = self.options.row_height / self.options.font_size;
        props.baseline_ratio = computeBaselineRatio(self.options.row_height, self.options.ascent, self.options.descent, self.cx.window_scale);
        props.font_weight = if (cell.attributes & 1 != 0) @min(@as(u16, 900), self.options.weight +| 300) else self.options.weight;
        props.font_family = self.options.family_id;
        props.use_monospace_font = self.options.family_id == 0;
        props.use_italic_font = cell.attributes & 2 != 0;
        props.monospace_char_width = self.options.cell_width;
        props.color = ink;
        paint.prepareText(self.options.text_rendering, &props, background);
        self.caret_drawing = .{ .cp = cell_graphics.codepoint(text) orelse 0, .color = props.color, .font_size = self.options.font_size, .scale = self.cx.window_scale };
        if (self.caret_drawing.cp != 0) props.color = ui.Color.TRANSPARENT;
        glyph.setPaintDisplayP3(paint.p3 != null);
        glyph.setTextFixedBounds(props);
        glyph.setDisplay(.flex);
        try absolute(self.cx, glyph, 0, 0, width, height);
    }

    pub fn measured(self: *Surface, bytes: []const u8) f32 {
        // Use the painter's own font/segment loop, including explicit grid
        // advances and fallback fonts in mixed CJK/emoji preedit text.
        if (self.cx.text.font_props_measure_fn) |measure| if (self.cx.text.font_resolve_ctx) |context| {
            if (measure(context, bytes, self.options.font_size, self.options.weight, false, self.options.family_id == 0, self.options.family_id, false, self.options.cell_width, self.options.text_rendering.font_ligatures)) |width| return width;
        };
        const ascii = for (bytes) |byte| {
            if (byte >= 0x80) break false;
        } else true;
        if (ascii) return @as(f32, @floatFromInt(bytes.len)) * self.options.cell_width;
        if (self.cx.text.shapeText(.{ .text = bytes, .font_family = self.options.family_name, .font_family_id = self.options.family_id, .font_size = self.options.font_size, .font_weight = self.options.weight, .use_monospace = self.options.family_id == 0, .font_ligatures = self.options.text_rendering.font_ligatures })) |run| return run.total_advance else |_| return 0;
    }
    pub fn setPreedit(self: *Surface, bytes: []const u8) void {
        if (self.control_grant != null and bytes.len != 0) return;
        const next = self.cx.allocator.dupe(u8, bytes) catch return;
        if (self.preedit.len != 0 or bytes.len != 0) self.noteStagingChange();
        self.cx.allocator.free(self.preedit);
        self.preedit = next;
        self.document_version = null;
        self.preedit_cursor = @intCast(bytes.len);
        self.renderPreedit() catch {};
        self.buildDocument() catch {};
        self.cx.requestRedraw();
    }
    fn renderPreedit(self: *Surface) !void {
        self.preedit_node.setDisplay(if (self.preedit.len != 0 and self.snapshot != null and !self.snapshot.?.read_only) .flex else .none);
        if (self.preedit.len == 0 or self.snapshot == null) return;
        const cursor = self.snapshot.?.projection.cursor;
        var props = self.preedit_node.getText().?;
        const spans = try self.cx.allocator.alloc(ui.types.TextSpan, 1);
        var published = false;
        errdefer if (!published) self.cx.allocator.free(spans);
        try props.setContent(self.cx.allocator, self.preedit);
        props.font_size = self.options.font_size;
        props.monospace_char_width = self.options.cell_width;
        props.font_family = self.options.family_id;
        props.use_monospace_font = self.options.family_id == 0;
        props.font_weight = self.options.weight;
        props.line_height = self.options.row_height / self.options.font_size;
        props.baseline_ratio = computeBaselineRatio(self.options.row_height, self.options.ascent, self.options.descent, self.cx.window_scale);
        var paint = PaintColors.init(&self.snapshot.?.projection.colors, self.displayed_theme, self.effectiveP3(), false);
        props.color = paint.fromSrgb(self.options.foreground);
        const background = self.textBackdrop(&paint);
        paint.prepareText(self.options.text_rendering, &props, background);
        spans[0] = .{ .start = 0, .end = @intCast(self.preedit.len), .underline = true };
        props.spans = spans;
        props.spans_owned = true;
        self.preedit_node.setText(props);
        published = true;
        self.preedit_node.setPaintDisplayP3(paint.p3 != null);
        self.preedit_node.setBackground(background.withAlpha(@min(background.a, 64)));
        try absolute(self.cx, self.preedit_node, self.bodyX() + @as(f32, @floatFromInt(cursor.col)) * self.options.cell_width + self.command_caret_advance, self.presentationY(cursor.row), @max(self.options.cell_width, self.measured(self.preedit)), self.options.row_height);
    }
    fn bytePayload(item: Pending) ?[]u8 {
        return switch (item) {
            .bytes, .protocol => |bytes| bytes,
            else => null,
        };
    }
    fn queueProtocolText(self: *Surface, bytes: []const u8) !void {
        return self.queueTextFrom(bytes, false);
    }
    pub fn queueText(self: *Surface, bytes: []const u8) !void {
        return self.queueTextFrom(bytes, true);
    }
    fn queueTextFrom(self: *Surface, bytes: []const u8, human: bool) !void {
        if (bytes.len == 0) return;
        if (self.control_grant != null) return error.TerminalControlled;
        if (self.snapshot == null or self.snapshot.?.read_only) return error.ReadOnlyTerminal;
        if (self.snapshot.?.projection.modes.keyboard_disabled) return error.KeyboardDisabled;
        const limit: usize = if (self.trusted_pending != null) terminal.trusted_edit.max_buffer else 1024 * 1024;
        if (self.pending.items.len >= 256 or self.pending_bytes > limit or bytes.len > limit - self.pending_bytes) return error.InputQueueFull;
        // Reserve before allocating bytes. After append, pending owns the
        // copy even if the first pump cannot acquire the worker guard.
        try self.pending.ensureUnusedCapacity(self.cx.allocator, 1);
        const owned = try self.cx.allocator.dupe(u8, bytes);
        if (self.timing) |trace| trace.begin(self.next_input + self.pending.items.len);
        self.pending.appendAssumeCapacity(if (human) .{ .bytes = owned } else .{ .protocol = owned });
        self.pending_bytes += bytes.len;
        self.pump() catch |err| {
            if (err != error.WorkerBusy) return err;
        };
    }
    pub fn requestTrustedEdit(self: *Surface, request: terminal.trusted_edit.Request) !void {
        if (self.control_grant != null) return error.TerminalControlled;
        if (self.pending.items.len != 0 or self.pending_paste != null or self.paste_requested != null or self.preedit.len != 0) return error.WorkerBusy;
        try self.service.trustedRequest(request);
        self.trusted_pending = request.operation;
    }
    pub fn cancelTrustedEdit(self: *Surface) !void {
        try self.service.cancelTrustedEdit();
        try self.recoverQueuedInput();
        self.trusted_pending = null;
    }
    fn recoverQueuedInput(self: *Surface) !void {
        for (self.pending.items) |item| if (item == .bytes) try self.recovered_input.appendSlice(self.cx.allocator, item.bytes);
        for (self.pending.items) |item| if (bytePayload(item)) |bytes| self.cx.allocator.free(bytes);
        self.pending.clearRetainingCapacity();
        self.pending_bytes = 0;
        self.cancelPaste();
    }
    pub fn noteUserInputAccepted(self: *Surface) void {
        self.user_input_revision +|= 1;
    }
    pub fn pump(self: *Surface) !void {
        if (self.control_grant != null) {
            try self.recoverQueuedInput();
            return;
        }
        defer if (self.pending.items.len > 0 or self.trusted_pending != null) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        const trusted_outcome = self.service.trustedOutcome() catch |err| {
            if (err == error.WorkerBusy) return;
            return err;
        };
        if (trusted_outcome) |outcome| {
            self.trusted_outcome = outcome;
            if (self.trusted_pending == outcome.operation) {
                self.trusted_pending = null;
                if (outcome.applied) self.noteUserInputAccepted();
                if (!outcome.applied) {
                    try self.recoverQueuedInput();
                    self.showError(error.TrustedEditRejected);
                }
            }
        }

        while (self.released_anchors.items.len > 0) {
            self.service.releaseAnchor(self.released_anchors.items[0]) catch |err| {
                if (err == error.WorkerBusy) break;
            };
            _ = self.released_anchors.orderedRemove(0);
        }
        while (self.service.takeWriteReceipt() catch |err| {
            if (err == error.WorkerBusy) return;
            return err;
        }) |receipt| {
            // Successful delivery updates input bookkeeping; a new viewport
            // arrives through publication. Do not clone/recompose the whole
            // screen once for a receipt and again for the shell's echo.
            if (receipt.state == .completed) {
                if (self.snapshot) |*snapshot| snapshot.input_revision = @max(snapshot.input_revision, receipt.input_sequence);
            } else self.force_snapshot = true;
            if (receipt.state == .failed) self.showError(if (receipt.failure == .stale_mode) error.StaleMode else error.TransportFailed);
        }
        while (self.pending.items.len > 0 and self.snapshot != null and !self.snapshot.?.read_only) {
            const item = self.pending.items[0];
            const mode = self.snapshot.?.projection.mode_revision;
            const admitted = switch (item) {
                .bytes => |bytes| self.service.write(.{ .input_sequence = self.next_input, .mode_revision = mode, .bytes = bytes }),
                .protocol => |bytes| self.service.write(.{ .input_sequence = self.next_input, .mode_revision = mode, .bytes = bytes, .protocol = true }),
                .key => |key| self.service.writeKey(.{ .input_sequence = self.next_input, .mode_revision = mode, .event = key }),
                .mouse => |request| value: {
                    var current = request;
                    current.input_sequence = self.next_input;
                    break :value self.service.writeMouse(current);
                },
            } catch |err| {
                if (err == error.WorkerBusy or err == error.InputFull or err == error.InputQueueFull or err == error.ReceiptQueueFull or err == error.TrustedEditPending) return;
                // These failures precede admission. Keep ordinary input in
                // order until refresh adopts the worker's modes/input epoch;
                // retrying an unaccepted item cannot duplicate a PTY write.
                if (item != .mouse and (err == error.StaleMode or err == error.StaleInput)) {
                    self.force_snapshot = true;
                    return;
                }
                if (bytePayload(item)) |bytes| {
                    self.pending_bytes -= bytes.len;
                    self.cx.allocator.free(bytes);
                }
                _ = self.pending.orderedRemove(0);
                if (!input.isSilentBlockedInputError(err)) self.showError(err);
                self.force_snapshot = true;
                continue;
            };
            if (item != .protocol and admitted.queued_bytes > 0) self.noteUserInputAccepted();
            if (self.shell_observer) |observer| switch (item) {
                .bytes => |bytes| observer.accepted(observer.context, self.owner, self.next_input, .{ .bytes = bytes }),
                .key => |key| observer.accepted(observer.context, self.owner, self.next_input, .{ .key = key }),
                .mouse, .protocol => {},
            };
            self.next_input = try std.math.add(u64, self.next_input, 1);
            if (bytePayload(item)) |bytes| {
                self.pending_bytes -= bytes.len;
                self.cx.allocator.free(bytes);
            }
            _ = self.pending.orderedRemove(0);
        }
        try input.pumpPaste(self);
    }
    pub fn showError(self: *Surface, err: anyerror) void {
        self.error_message = switch (err) {
            error.TrustedEditRejected => "Shell 编辑状态已变化；后续文字保留为本地草稿，提交键已取消。",
            error.TrustedEditUnavailable => "当前 Shell 尚未提供可信编辑能力。",
            error.StaleEdit => "Shell 输入已变化，请重新选择候选。",
            error.ClipboardUnavailable => "复制失败：剪贴板不可用。",
            error.InvalidPaste, error.PasteTooLarge => "粘贴未插入：请检查 UTF-8、1 MiB 上限及终端控制边界。",
            error.ReadOnlyTerminal => "当前会话只读，仍可选择和复制输出。",
            error.TerminalControlled => "AI 正在控制此终端；接管后可输入，仍可选择和复制输出。",
            error.StaleOwner, error.StaleSession, error.StaleBinding => "原会话已失效，本次操作未转交其它终端。",
            error.StaleMode, error.StaleInput => "终端输入或模式已变化，请重新发起操作。",
            error.StaleProjection => "终端输出已更新，请在新画面上继续选择。",
            error.WorkerBusy, error.InputQueueFull, error.ReceiptQueueFull => "终端繁忙，请稍后重试。",
            error.KeyboardDisabled => "终端程序暂时停用了键盘输入。",
            error.ThemeApplyFailed => "主题尚未应用，终端保留上一次已生效的配色。",
            else => "终端操作未完成，请重试。",
        };
        self.error_until_ms = self.cx.frame_time_ms + 3000;
        self.message_root.setDisplay(.none);
        self.message.setDisplay(.none);
        self.feedback.publish(self.feedback.context, self.cx, self.owner, self.error_message.?) catch |publish_err| {
            std.log.debug("terminal error feedback unavailable: {s}", .{@errorName(publish_err)});
        };
    }

    /// Shared by drag-release, Cmd-C and the host's captured menu-copy path.
    /// The acknowledgement is published only after a real clipboard write.
    pub fn copySelectionToClipboard(self: *Surface, text: []const u8) !void {
        if (text.len == 0) return;
        const status = try self.service.status();
        if (!status.owner.eql(self.owner)) return error.StaleOwner;
        if (!ui.platform_services.clipboardSetText(self.cx.system_sdk, text)) return error.ClipboardUnavailable;
        if (!self.options.text_rendering.copy_pulse or self.motionReduced()) return;
        if (self.selection) |selection| {
            self.copy_sheen = .{ .selection = selection, .start = self.cx.frame_time_ms };
            self.cx.requestRedraw();
        }
    }

    fn paintCopySheen(self: *Surface) !void {
        const duration = 240;
        const progress: ?f32 = if (self.copy_sheen) |pulse| blk: {
            const age = @max(0, self.cx.frame_time_ms - pulse.start);
            if (!self.options.text_rendering.copy_pulse or self.motionReduced() or
                age >= duration or !std.meta.eql(self.selection, @as(?terminal.Selection, pulse.selection)))
            {
                self.copy_sheen = null;
                break :blk null;
            }
            break :blk @floatCast(age / duration);
        } else null;
        if (progress == null and !self.sheen_visible) return;
        self.sheen_visible = progress != null;
        const stripe_width = 30;
        const tilt = 0.30;
        const Edge = struct { left: f32, right: f32, first_y: f32, last_y: f32 };
        var extents: ?Edge = null;
        if (progress != null) for (self.rows.items, 0..) |row, index| {
            const columns = row.selected_columns orelse continue;
            const x = row.layout.shift_x + @as(f32, @floatFromInt(columns[0])) * self.options.cell_width;
            const right = row.layout.shift_x + @as(f32, @floatFromInt(columns[1])) * self.options.cell_width;
            const y = self.presentationY(index);
            if (extents) |*edge| {
                edge.left = @min(edge.left, x);
                edge.right = @max(edge.right, right);
                edge.last_y = @max(edge.last_y, y);
            } else extents = .{ .left = x, .right = right, .first_y = y, .last_y = y };
        };
        for (self.rows.items, 0..) |*row, index| {
            const columns = row.selected_columns orelse {
                if (row.sheen) |node| node.setDisplay(.none);
                continue;
            };
            const edge = extents orelse {
                if (row.sheen) |node| node.setDisplay(.none);
                continue;
            };
            const sheen = row.sheen orelse try self.mountSheen(row);
            const phase = progress.?;
            const width = @as(f32, @floatFromInt(columns[1] - columns[0])) * self.options.cell_width;
            sheen.setDisplay(.flex);
            sheen.setOpacity(@sin(phase * std.math.pi));
            try absolute(self.cx, sheen, 0, 0, width, self.options.row_height);
            const local_x = row.layout.shift_x + @as(f32, @floatFromInt(columns[0])) * self.options.cell_width;
            const span = edge.right - edge.left + 2 * stripe_width + (edge.last_y - edge.first_y) * tilt;
            const x = edge.left - stripe_width + phase * span - (self.presentationY(index) - edge.first_y) * tilt - local_x;
            const strip = sheen.children.items[0];
            try absolute(self.cx, strip, 0, -self.options.row_height * 0.5, stripe_width, self.options.row_height * 2);
            strip.setTranslateX(x);
        }
        if (progress != null) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
    }

    fn mountSheen(self: *Surface, row: *Row) !*ui.Node {
        const node = try passiveLeaf(self.cx);
        errdefer self.cx.destroyDetached(node);
        node.meta.ownership.meta.test_id = "terminal.surface.selection_sheen";
        node.setBackground(ui.Color.WHITE.withAlpha(10));
        const stripe = try ui.box(self.cx, .{
            .position = .absolute,
            .hit_behavior = .pass_through,
            .rotate = 0.30,
            .multi_gradient = ui.MultiGradient.fromSlice(&.{
                .{ .position = 0, .color = ui.Color.WHITE.withAlpha(0) },
                .{ .position = 0.46, .color = ui.Color.WHITE.withAlpha(65) },
                .{ .position = 0.53, .color = ui.Color.WHITE.withAlpha(45) },
                .{ .position = 1, .color = ui.Color.WHITE.withAlpha(0) },
            }, .horizontal),
        }, .{});
        node.appendChild(self.cx.allocator, stripe) catch |err| {
            self.cx.destroyDetached(stripe);
            return err;
        };
        try row.selected.appendChild(self.cx.allocator, node);
        row.sheen = node;
        return node;
    }

    fn publishFeedback(_: ?*anyopaque, cx: *ui.Cx, owner: identity.SessionHandle, summary: []const u8) !void {
        try @import("plugin_window_host.zig").Host.publishFailure(cx, owner, summary);
    }
    // Input, selection and IME callbacks are below; they use only this binding.
    fn onKey(key: ui.events.KeyCode, modifiers: ui.events.Modifiers, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Surface = @ptrCast(@alignCast(raw orelse return .ignored));
        if (self.cx.focus_manager.getFocused() != self.host) return .ignored;
        if (self.control_grant != null) return input.onKey(self, key, modifiers);
        if (key == .c and modifiers.ctrl and !modifiers.alt and !modifiers.super) {
            self.cancelTrustedEdit() catch |err| {
                self.showError(err);
                return .stop;
            };
        }
        if (self.preedit.len == 0 and self.pending_paste == null and self.paste_requested == null) if (self.enhancement) |handler| {
            if (handler.key(handler.context, key, modifiers)) return .stop;
        };
        return input.onKey(self, key, modifiers);
    }
    fn captureLost(node: *ui.Node) void {
        const self: *Surface = @ptrCast(@alignCast(node.behavior.events.event_context orelse return));
        self.dragging = false;
        self.mouse_reporting = false;
        self.reported_button = .none;
    }
    pub fn focusInsidePasteModal(self: *const Surface, focused: ?*ui.Node) bool {
        const modal = self.modal orelse return false;
        const node = focused orelse return false;
        return node == modal.overlay or node.isDescendantOf(modal.overlay);
    }
    pub fn releaseAnchorLater(self: *Surface, anchor: terminal.Anchor) void {
        self.service.releaseAnchor(anchor) catch |err| {
            if (err == error.WorkerBusy) self.released_anchors.append(self.cx.allocator, anchor) catch {};
        };
    }
    fn onEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Surface = @ptrCast(@alignCast(raw orelse return .ignored));
        if (self.control_grant != null) switch (event) {
            .key_down => |key| {
                if (self.cx.focus_manager.getFocused() != self.host) return .ignored;
                return input.onKey(self, key.key, key.modifiers);
            },
            .key_up, .text_input, .ime_preedit, .ime_commit => return .stop,
            else => {},
        };
        if (self.enhancement) |handler| if (handler.event) |callback| if (callback(handler.context, event)) |result| return result;
        switch (event) {
            .key_down, .key_up, .text_input, .ime_preedit, .ime_commit => {
                if (self.cx.focus_manager.getFocused() != self.host) return .ignored;
            },
            // Pointer capture is deliberately held by the original host, so
            // an active canvas drag still receives release outside its rect.
            .mouse_move, .mouse_up => if (!self.dragging and !self.mouse_reporting) return .ignored,
            .mouse_down, .click, .scroll => return .ignored,
            else => {},
        }
        switch (event) {
            .text_input => |value| if (self.preedit.len == 0 and self.pending_paste == null and self.paste_requested == null) {
                if (self.glyphs_pending and value.text.len > 0) self.input_during_hydration +|= 1;
                if (self.enhancement) |handler| if (handler.text(handler.context, value.text)) return .stop;
            },
            .ime_commit => |value| if (self.pending_paste == null and self.paste_requested == null) {
                if (self.glyphs_pending and value.text.len > 0) self.input_during_hydration +|= 1;
                self.setPreedit("");
                if (self.enhancement) |handler| if (handler.text(handler.context, value.text)) return .stop;
            },
            else => {},
        }
        return input.onEvent(self, event);
    }
    fn onCanvasEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *Surface = @ptrCast(@alignCast(raw orelse return .ignored));
        switch (event) {
            .mouse_move => {
                if (self.updateCommandHover()) self.cx.requestRedraw();
            },
            .mouse_down, .mouse_up, .double_click => {
                _ = self.updateCommandHover();
                self.cx.requestRedraw();
            },
            else => {},
        }
        if (self.control_grant != null) if (self.control_tag) |tag| {
            const point: ?ui.Point = switch (event) {
                .mouse_down, .mouse_up => |mouse| .{ .x = mouse.x, .y = mouse.y },
                .mouse_move => |mouse| .{ .x = mouse.x, .y = mouse.y },
                .double_click => |mouse| .{ .x = mouse.x, .y = mouse.y },
                else => null,
            };
            if (point) |p| if (tag.globalRect().contains(p.x, p.y)) return .stop;
        };
        return switch (event) {
            .mouse_down, .mouse_move, .mouse_up, .double_click => input.onEvent(self, event),
            // The specialized callback declares the canvas as a scroll owner.
            // Deliver a wheel event exactly once after generic dispatch.
            else => .ignored,
        };
    }
    fn onScroll(event: ui.events.ScrollEvent, raw: ?*anyopaque) ui.events.EventResult {
        return input.onEvent(@ptrCast(@alignCast(raw orelse return .ignored)), .{ .scroll = event });
    }
    fn textLen(raw: *anyopaque) usize {
        const self: *Surface = @ptrCast(@alignCast(raw));
        return self.document.items.len;
    }
    fn copyText(raw: *anyopaque, offset: usize, out: []u8) usize {
        const self: *Surface = @ptrCast(@alignCast(raw));
        if (offset >= self.document.items.len) return 0;
        const count = @min(out.len, self.document.items.len - offset);
        @memcpy(out[0..count], self.document.items[offset..][0..count]);
        return count;
    }
    fn imeSelection(raw: *anyopaque) ui.TextInputSelection {
        const self: *Surface = @ptrCast(@alignCast(raw));
        const caret = self.caret_byte + self.preedit_cursor;
        return .{ .start = caret, .end = caret, .caret = caret };
    }
    fn frameForRange(raw: *anyopaque, start: u32, end: u32, out: *ui.types.A11yRect) bool {
        return input.frameForRange(@ptrCast(@alignCast(raw)), start, end, out);
    }
    fn rangeAtPoint(raw: *anyopaque, x: f32, y: f32, start: *u32, end: *u32) bool {
        return input.rangeAtPoint(@ptrCast(@alignCast(raw)), x, y, start, end);
    }
    pub fn clearSelection(self: *Surface) void {
        input.clearSelection(self);
    }
    fn cancelPaste(self: *Surface) void {
        input.cancelPaste(self);
    }
    pub fn setSelectionColumns(self: *Surface, row_index: usize, columns: ?[2]u16) void {
        const row = &self.rows.items[row_index];
        if (!std.meta.eql(row.selected_columns, columns)) {
            row.selected_columns = columns;
            self.paint_pending = true;
        }
        row.selected.setDisplay(if (columns != null) .flex else .none);
    }
    fn buildDocument(self: *Surface) !void {
        const version = if (self.snapshot) |value| value.projection.version else return;
        if (self.document_version == version) return;
        try input.buildDocument(self);
        self.document_version = version;
    }
    pub const InputConflictKind = enum { backlog, ime, paste, trusted_edit };

    /// Classifies the staged input states that block AI command submission.
    /// Keep in exact correspondence with the InputConflict condition in
    /// ai_execution_backend.captureBoundaryMode; the arbiter uses the kind to
    /// decide between a bounded drain wait and a user remediation card.
    pub fn inputConflictKind(self: *const Surface) ?InputConflictKind {
        if (self.trusted_pending != null) return .trusted_edit;
        if (self.pending_paste != null or self.paste_requested != null) return .paste;
        if (self.preedit.len != 0) return .ime;
        if (self.pending.items.len != 0 or self.pending_bytes != 0) return .backlog;
        return null;
    }

    pub const StagingDecision = struct { instance: u64, revision: u64, kind: InputConflictKind };

    pub fn noteStagingChange(self: *Surface) void {
        self.staging_revision +|= 1;
    }

    /// Only an unconfirmed user draft, in isolation, can be discarded.
    /// Queued key/text/protocol events and trusted edits are never cleared.
    pub fn stagingDecision(self: *const Surface) ?StagingDecision {
        if (self.staging_instance == 0 or self.staging_revision == std.math.maxInt(u64) or
            self.control_grant != null or self.pending.items.len != 0 or self.pending_bytes != 0 or self.paste_confirmed)
            return null;
        const kind = self.inputConflictKind() orelse return null;
        switch (kind) {
            .ime => {},
            .paste => if (self.preedit.len != 0 or self.pending_paste == null) return null,
            .backlog, .trusted_edit => return null,
        }
        return .{ .instance = self.staging_instance, .revision = self.staging_revision, .kind = kind };
    }

    pub fn discardStagedInput(self: *Surface, expected: StagingDecision) !void {
        const current = self.stagingDecision() orelse return error.TerminalInputConflictChanged;
        if (!std.meta.eql(current, expected)) return error.TerminalInputConflictChanged;
        switch (expected.kind) {
            .ime => self.setPreedit(""),
            .paste => self.cancelPaste(),
            else => unreachable,
        }
        if (self.inputConflictKind() != null) return error.InputConflict;
    }

    pub fn requestPaste(self: *Surface, bytes: []const u8) !void {
        try input.requestPaste(self, bytes);
    }
    pub fn hasSelection(self: *Surface) !bool {
        return input.hasSelection(self);
    }
    pub fn copySelectionText(self: *Surface, allocator: std.mem.Allocator) !?[]u8 {
        return input.copySelectionText(self, allocator);
    }
};

fn asciiCell(cell: vt.Cell, projection: *const vt.Projection) bool {
    const text = projection.grapheme(cell);
    return cell.width == .single and text.len == 1 and text[0] >= ' ' and text[0] <= '~';
}
fn sameCellStyle(a: vt.Cell, b: vt.Cell) bool {
    return a.attributes == b.attributes and a.underline == b.underline and
        std.meta.eql(a.foreground, b.foreground) and std.meta.eql(a.background, b.background) and
        std.meta.eql(a.underline_color, b.underline_color);
}

fn rgba(value: u32) ui.Color {
    return .{ .r = @truncate(value >> 24), .g = @truncate(value >> 16), .b = @truncate(value >> 8), .a = @truncate(value) };
}
pub fn absolute(cx: *ui.Cx, node: *ui.Node, x: f32, y: f32, w: f32, h: f32) !void {
    const ext = try node.style.ensureExtFallible(cx.allocator);
    const inset: ui.Inset = .{ .left = .{ .px = x }, .top = .{ .px = y } };
    if (node.style.position == .absolute and std.meta.eql(ext.inset, inset) and std.meta.eql(node.style.width, ui.Sizing{ .px = w }) and std.meta.eql(node.style.height, ui.Sizing{ .px = h })) return;
    node.style.position = .absolute;
    ext.inset = inset;
    node.style.width = .{ .px = w };
    node.style.height = .{ .px = h };
    node.markLayoutDirty();
}
fn passiveLeaf(cx: *ui.Cx) !*ui.Node {
    const node = try ui.box(cx, .{ .position = .absolute, .hit_behavior = .pass_through }, .{});
    node.setDisplay(.none);
    return node;
}

fn mountPaddingNodes(cx: *ui.Cx, root: *ui.Node, test_ids: [4][]const u8) ![4]*ui.Node {
    var nodes: [4]*ui.Node = undefined;
    for (test_ids, &nodes) |test_id, *out| {
        const node = try passiveLeaf(cx);
        errdefer cx.destroyDetached(node);
        node.meta.ownership.meta.test_id = test_id;
        try absolute(cx, node, 0, 0, 0, 0);
        try root.appendChild(cx.allocator, node);
        out.* = node;
    }
    return nodes;
}

fn paintPaddingBlock(cx: *ui.Cx, node: *ui.Node, color: ui.Color, p3: bool, x: f32, y: f32, w: f32, h: f32) !void {
    const visible = color.a != 0 and w > 0 and h > 0;
    node.setDisplay(if (visible) .flex else .none);
    if (!visible) return;
    node.setBackground(color);
    node.setPaintDisplayP3(p3);
    try absolute(cx, node, x, y, w, h);
}

fn paintPaddingRun(cx: *ui.Cx, strip: *ui.Node, used: *usize, color: ui.Color, p3: bool, x: f32, y: f32, w: f32, h: f32) !void {
    if (color.a == 0 or w <= 0 or h <= 0) return;
    const node = if (used.* < strip.children.items.len) strip.children.items[used.*] else new: {
        const leaf_node = try passiveLeaf(cx);
        errdefer cx.destroyDetached(leaf_node);
        try strip.appendChild(cx.allocator, leaf_node);
        break :new leaf_node;
    };
    try paintPaddingBlock(cx, node, color, p3, x, y, w, h);
    used.* += 1;
}

fn hideUnusedPadding(strip: *ui.Node, used: usize) void {
    strip.setDisplay(if (used == 0) .none else .flex);
    for (strip.children.items[used..]) |child| child.setDisplay(.none);
}

fn leaf(cx: *ui.Cx, color: ui.Color) !*ui.Node {
    const node = try ui.box(cx, .{ .position = .absolute, .background = color }, .{});
    node.setDisplay(.none);
    return node;
}

test "terminal text rendering uses integer physical grid advances" {
    for ([_]f32{ 1, 1.25, 1.5, 2, 3 }) |scale| {
        const width = snapToPhysicalPixel(7.8, scale);
        const height = snapToPhysicalPixel(13 * 1.5, scale);
        try std.testing.expectApproxEqAbs(@round(width * scale), width * scale, 0.0001);
        try std.testing.expectApproxEqAbs(@round(height * scale), height * scale, 0.0001);
    }
    try std.testing.expectEqual(@as(f32, 1), snapToPhysicalPixel(0, 0));
    try std.testing.expectEqual(@as(f32, 8), snapToPhysicalPixel(7.8, std.math.inf(f32)));
}

test "terminal baseline and decoration layout stay physical-pixel aligned across tight and loose pitches" {
    for ([_]f32{ 1, 1.5, 2 }) |scale| {
        for ([_]f32{ 12, 16, 18, 21, 30 }) |row_h| {
            const deco = decorationLayout(row_h, 13.0, 3.3, scale);
            const baseline_y = row_h * deco.baseline_ratio;
            try std.testing.expectApproxEqAbs(@round(baseline_y * scale), baseline_y * scale, 0.001);
            try std.testing.expect(deco.overline_y >= 0 and deco.overline_y < row_h);
            try std.testing.expect(deco.double_underline_y >= 0 and deco.double_underline_y <= row_h - 4.0 + 0.001);
            const ul_y = row_h - 2.0 + deco.underline_offset;
            const wavy_y = row_h - 2.0 + deco.wavy_underline_offset;
            try std.testing.expect(ul_y >= 0 and ul_y <= row_h - 2.0 + 0.001);
            try std.testing.expect(wavy_y >= 0 and wavy_y <= row_h - 3.0 + 0.001);
        }
    }
}

test "UI text inherits local backdrop color while explicit monospace runs stay decoupled from global text switches" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(400, 120);
    const global_bg = ui.Color.rgba(250, 250, 250, 255);
    const accent_bg = ui.Color.rgba(10, 96, 224, 255);
    const term_bg = ui.Color.rgba(18, 20, 24, 255);
    cx.setGlobalTextRendering(true, true, global_bg);

    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    const button = try ui.box(cx, .{ .width = .{ .px = 120 }, .height = .{ .px = 32 }, .background = accent_bg }, .{});
    const ui_label = try ui.text(cx, "Connect", .{ .color = ui.Color.WHITE, .font_size = 13 });
    try button.appendChild(allocator, ui_label);

    const term_span = try allocator.alloc(ui.types.TextSpan, 1);
    term_span[0] = .{ .start = 0, .end = 3, .underline = true, .underline_style = .wavy, .underline_thickness = 1 };
    const term_cell = try ui.text(cx, "err", .{
        .color = ui.Color.WHITE,
        .font_size = 14,
        .font_family = 7,
        .use_monospace_font = false,
        .monospace_char_width = 8.0,
        .font_smoothing = false,
        .linear_correction = false,
        .bg_hint_rgba = term_bg,
    });
    if (term_cell.getText()) |old| {
        var props = old;
        props.spans = term_span;
        props.spans_owned = true;
        term_cell.setText(props);
    }
    try root.appendChild(allocator, button);
    try root.appendChild(allocator, term_cell);
    cx.root = root;
    const items = cx.render();

    var saw_ui_label = false;
    var saw_term_cell = false;
    var saw_term_hint = false;
    var wavy_count: usize = 0;
    for (items) |item| {
        switch (item) {
            .text_run => |tr| {
                if (std.mem.eql(u8, tr.content, "err")) {
                    saw_term_hint = true;
                    try std.testing.expectEqual(term_bg, tr.bg_hint_rgba.?);
                }
            },
            else => {},
        }
    }
    for (cx.lowering.main_paint.items) |item| {
        if (item.isText()) {
            if (std.mem.eql(u8, item.text_content, "Connect")) {
                saw_ui_label = true;
                try std.testing.expect(item.text_background_luma != null);
                try std.testing.expectEqual(accent_bg.r, item.text_background_color.r);
                try std.testing.expectEqual(accent_bg.g, item.text_background_color.g);
                try std.testing.expectEqual(accent_bg.b, item.text_background_color.b);
            } else if (std.mem.eql(u8, item.text_content, "err")) {
                saw_term_cell = true;
                // Must stay decoupled from global font_smoothing=true / linear_correction=true
                try std.testing.expect((item.text_font_flags & 8) != 0);
                try std.testing.expect(item.text_background_luma == null);
            }
        } else if (item.isFillRect() and item.shape_kind == 3) {
            wavy_count += 1;
        }
    }
    try std.testing.expect(saw_ui_label);
    try std.testing.expect(saw_term_cell);
    try std.testing.expect(saw_term_hint);
    try std.testing.expectEqual(@as(usize, 1), wavy_count);
}
