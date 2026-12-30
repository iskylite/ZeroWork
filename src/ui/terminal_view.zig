const std = @import("std");
const applog = @import("../platform/applog.zig");
const ui = @import("ui");
const text_frame = @import("../vt/text_frame.zig");
const TextSlot = @import("../vt/text_slot.zig").TextSlot;
const Presentation = @import("../host/runtime_service.zig").Runtime;
const PastePolicy = @import("paste_policy.zig").Policy;
const terminal_selection = @import("terminal_selection.zig");
const command_palette = @import("command_palette.zig");
const builtin_commands = @import("builtin_commands.zig");
const terminal_search = @import("terminal_search.zig");
const design = @import("design.zig");
const app_theme = @import("app_theme.zig");
const overlay_styles = @import("terminal_overlay_styles.zig");
const command_icons = @import("command_icons.zig");
const history_replay = @import("history_replay.zig");
const completion_mod = @import("completion.zig");
const completion_controller = @import("completion_controller.zig");
const completion_input = @import("completion_input.zig");
const local_command_state = @import("local_command_state.zig");
const terminal_service = @import("../host/terminal_service.zig");
const SessionHandle = @import("../host/identity.zig").SessionHandle;
const terminal_surface = @import("terminal_surface.zig");
const TerminalSurface = terminal_surface.Surface;
const OperationKey = @import("../host/operation.zig").OperationKey;
pub const TerminalStatus = @import("terminal_status_snapshot.zig");

/// Overlay boxes per terminal view: one cursor block plus per-row selection
/// highlights. Selections longer than the pool clip visually (copy still works
/// off the exact cell coordinates).
const selection_overlay_count = 300;

const blink_interval_ms: i64 = 500;

/// ── @ 命令面板几何（docs/UI_V4/builtin-commands.svg）──────────────
const palette_width: f32 = overlay_styles.catalogue_width;
const palette_header_height: f32 = 36;
const palette_row_height: f32 = 38;
const palette_hint_height: f32 = 46;
const palette_z_index: i16 = 30;

/// Terminal typography. Row pitch = font_size × line_height (Zenit text
/// layout contract), column width = measured monospace advance.
const terminal_defaults = @import("../config/config.zig").Ui{};
const terminal_font_size_default: f32 = terminal_defaults.font_size;
const terminal_line_height_default: f32 = terminal_defaults.line_height;
const terminal_row_height_default = terminal_font_size_default * terminal_line_height_default;
const fallback_cell_width = terminal_font_size_default * 0.6;
/// Upper bound on VT grid rows we can display (PTY resize clamps to 300;
/// the row pool only materializes nodes for rows the frame actually has).
const max_grid_rows: usize = 300;

/// Last-placed overlay geometry: skip redundant node writes on idle frames.
const OverlayCache = struct {
    placed: bool = false,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

/// Choose a side before constraining height: clamping a full-size card across
/// the input line hides the very anchor the user is editing.
fn popupPlacement(top: f32, bottom: f32, anchor_top: f32, line_height: f32, desired: f32) struct { y: f32, height: f32 } {
    const gap: f32 = 4;
    const below = @max(0, bottom - anchor_top - line_height - gap);
    const above = @max(0, anchor_top - top - gap);
    const down = desired <= below or below >= above;
    const height = @min(desired, if (down) below else above);
    return .{ .y = if (down) anchor_top + line_height + gap else anchor_top - gap - height, .height = height };
}

test "command popup placement keeps caret line clear at both pane edges and shrinks before clamping" {
    for ([_]f32{ 12, 180, 348 }) |anchor| {
        const placed = popupPlacement(12, 380, anchor, 20, 276);
        try std.testing.expect(placed.y >= 12);
        try std.testing.expect(placed.y + placed.height <= 380);
        try std.testing.expect(placed.y + placed.height <= anchor - 4 or placed.y >= anchor + 24);
    }
    const middle = popupPlacement(12, 380, 180, 20, 276);
    try std.testing.expect(middle.height < 276);
}

/// Wall-clock milliseconds (same source as src/platform/realtime.zig; Zig
/// 0.17 std.time dropped milliTimestamp).
fn wallClockMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

pub const TakeoverHandler = TerminalSurface.TakeoverHandler;

pub const TerminalViewNode = struct {
    root: *ui.Node,
    rows_box: *ui.Node,
    cx: *ui.Cx,
    worker: ?*Presentation = null,
    archive_read_only: bool = false,
    history_help: ?*ui.Node = null,
    history_title_text: ?*ui.Node = null,
    history_title_icon: ?*ui.Node = null,
    terminal_surface: ?*TerminalSurface = null,
    command_info_visible: bool = true,
    command_history_partial: bool = false,
    command_history_pending: bool = false,
    command_history_fetch_ns: i128 = 0,
    command_history_revision: u64 = 0,
    legacy_document: ?*@import("terminal_document.zig").Document = null,
    terminal_theme: ?terminal_service.Theme = null,
    terminal_p3: ?terminal_surface.DisplayP3Palette = null,
    terminal_menu_handler: ?TerminalSurface.MenuHandler = null,
    terminal_takeover_handler: ?TakeoverHandler = null,
    worker_menu_owner: ?SessionHandle = null,
    paste_policy: PastePolicy = .{},
    paste_confirmation_pending: bool = false,
    pending_paste: ?[]u8 = null,
    pending_paste_offset: usize = 0,
    /// UI-side blink phase (wall-clock driven, independent of VT output).
    cursor_visible: bool = true,
    focus_border_color: ui.Color,
    idle_border_color: ui.Color,
    base_fg: ui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    selection: terminal_selection.SelectionState = .{},
    tombstone: @import("session_tombstone.zig").Tombstone = .{},
    reconnect_button_visible: bool = false,
    /// Latest decoded frame geometry. Text itself lives in the output node;
    /// overlays are reprojected from these every frame.
    frame_cursor: text_frame.Cursor = .{ .row = 0, .col = 0, .visible = false },
    frame_cols: u16 = 0,
    frame_rows: u16 = 0,
    has_frame: bool = false,
    row_style_hashes: [max_grid_rows]u64 = @splat(0),
    status_publication: ?TerminalStatus.Snapshot = null,
    status_operation: ?OperationKey = null,
    status_publication_cutoff: u64 = 0,
    /// Measured monospace cell geometry (advance of 'M' via CoreText; row
    /// pitch = font_size × line_height per Zenit's text layout). These anchor
    /// the cursor/selection overlays AND the PTY resize math.
    cell_width: f32 = fallback_cell_width,
    measured_cell_width: f32 = fallback_cell_width,
    measured_ascent: f32 = 0,
    measured_descent: f32 = 0,
    letter_spacing: f32 = 0,
    grid_scale: f32 = 1,
    text_rendering: terminal_surface.TextRendering = .{},
    cell_height: f32 = terminal_row_height_default,
    terminal_grouped: bool = false,
    terminal_font_size: f32 = terminal_font_size_default,
    terminal_font_weight: u16 = 400,
    terminal_font_family: ?[]u8 = null,
    terminal_font_family_id: u16 = 0,
    cursor_style: CursorStyle = .block,
    input_line_highlight: bool = true,
    pane_active: bool = true,
    pane_floating: bool = false,
    input_highlight_node: ?*ui.Node = null,
    input_highlight_bar: ?*ui.Node = null,
    terminal_line_height: f32 = terminal_line_height_default,
    metrics: terminal_selection.CellMetrics = .{ .origin_x = 18, .origin_y = 18, .cell_width = 8, .cell_height = 18, .cols = 160 },
    pointer_trace_metrics: ?terminal_selection.CellMetrics = null,
    cursor_overlay: *ui.Node,
    selection_overlays: [selection_overlay_count]*ui.Node = undefined,
    selection_overlay_len: usize = 0,
    /// Active IME composition text (owned). Rendered inline at the end of
    /// the frame text with an underline; keystrokes during composition are
    /// consumed by the IME, not forwarded to the remote.
    preedit: ?[]u8 = null,
    /// Per-row text nodes (lazily created up to max_grid_rows) with cached
    /// content for Ghostty-style damage tracking: a row whose content is
    /// byte-identical to the last frame is skipped entirely — no setText,
    /// no shape, no layout. This is the core display-plane optimization
    /// that makes scrolling/clear/echo proportional to actual changes
    /// instead of always paying the full-viewport cost.
    row_nodes: [max_grid_rows]?*ui.Node = @splat(null),
    row_texts: [max_grid_rows][]u8 = @splat(&[_]u8{}),
    timestamp_nodes: [max_grid_rows]?*ui.Node = @splat(null),
    record_markers: [max_grid_rows]?*ui.Node = @splat(null),
    record_times: [max_grid_rows]?*ui.Node = @splat(null),
    record_states: [max_grid_rows]?*ui.Node = @splat(null),
    record_backgrounds: [max_grid_rows]?*ui.Node = @splat(null),
    record_qrs: [max_grid_rows]@import("donation_qr_view.zig").View = @splat(.{}),
    history_command_info: [max_grid_rows]?*ui.Node = @splat(null),
    history_command_ids: [max_grid_rows]?u64 = @splat(null),
    history_command_cover: [max_grid_rows]?u64 = @splat(null),
    row_layouts: [max_grid_rows]@import("terminal_record_geometry.zig").Layout = @splat(.{}),
    row_timestamps: [max_grid_rows]?i64 = @splat(null),
    history_projection_version: u64 = 0,
    history_display_skip: u16 = 0,
    /// Per-row cached span arrays (owned). Parallel to row_texts.
    row_span_sets: [max_grid_rows][]ui.types.TextSpan = @splat(&.{}),
    /// Overlay dirty caches: skip node writes (and their render-dirty marks)
    /// when geometry is unchanged, so idle frames cost nothing.
    cursor_cache: OverlayCache = .{},
    selection_caches: [selection_overlay_count]OverlayCache = @splat(.{}),
    /// Token for the worker frame hook. The hook must stop running before the
    /// tab's runtime is cleaned up: it dereferences the worker (text slot) and
    /// the terminal nodes every frame. Close removes it synchronously on the
    /// UI thread (hooks are UI-thread driven, so no interleaving); the scope
    /// cleanup path is a fallback and both sides are idempotent via this token.
    frame_hook: ?*FrameHook = null,
    /// Optional status-bar node mirroring the live VT/PTY grid size. Written
    /// by the frame hook with a dirty-check, so idle frames cost nothing.
    grid_status_node: ?*ui.Node = null,
    /// Last grid size written to grid_status_node (dirty-check state).
    grid_label_cols: u16 = 0,
    grid_label_rows: u16 = 0,
    grid_label_shown: bool = false,

    /// ── @ 命令面板（行首触发，见 command_palette.zig）──────────────
    /// 过滤/选择/采纳状态机 + 行首检测的本地 line-buffer 追踪。
    trusted_snapshot: ?terminal_service.trusted_edit.Snapshot = null,
    trusted_operation: u64 = 0,
    trusted_action: ?enum { history, begin, end, literal } = null,
    trusted_lease: u64 = 0,
    local_ssh_palette: bool = false,
    trusted_execute: bool = false,
    trusted_submit: bool = false,
    trusted_literal_token: u64 = 0,
    trusted_suppressed: ?struct { token: u64, revision: u64 } = null,
    // A hook snapshot predating a locally accepted edit cannot describe that
    // edit (notably when a nested SSH session does not publish editor hooks).
    history_edit_barrier: ?struct { token: u64, revision: u64 } = null,
    history_hook_busy: bool = false,
    history_was_alternate: bool = false,
    history_owner: ?SessionHandle = null,
    observed_input_revision: u64 = 0,
    user_input_revision: u64 = 0,
    notification_observer: ?struct {
        context: ?*anyopaque = null,
        on_frame: ?*const fn (?*anyopaque) void = null,
    } = null,
    observed_input_anchor: ?completion_input.Anchor = null,
    observed_tab_version: ?u64 = null,
    observed_tab_prefix_len: usize = 0,
    observed_submission: ?struct { text: []u8, anchor: completion_input.Anchor, expires_ms: i64, tab_prefix_len: ?usize = null } = null,
    completion_refresh_stamp: ?struct { input: u64, token: u64, revision: u64, allowed: bool } = null,
    trusted_draft: std.ArrayList(u8) = .empty,
    completion_enabled: bool = true,
    completion: completion_controller.Controller,
    completion_matches: [64]completion_mod.Match = undefined,
    completion_count: usize = 0,
    completion_selected: usize = 0,
    completion_panel: *ui.Node,
    completion_scope: *ui.Scope,
    completion_scroll: ui.widgets.ScrollAreaResult,
    completion_rows: std.ArrayList(*ui.Node) = .empty,
    completion_cache: OverlayCache = .{},
    ghost_node: *ui.Node,
    ghost_cache: OverlayCache = .{},
    palette: command_palette.Palette = .{},
    local_editor: command_palette.Editor = .{},
    builtin_completion: @import("builtin_completion.zig").State = .{},
    builtin_cwd_requested: bool = false,
    parameter_panel: ?*ui.Node = null,
    parameter_scroll: ?ui.widgets.ScrollAreaResult = null,
    parameter_rows_box: ?*ui.Node = null,
    parameter_header_icon: ?*ui.Node = null,
    parameter_header_title: ?*ui.Node = null,
    parameter_header_badge: ?*ui.Node = null,
    parameter_hint: ?*ui.Node = null,
    parameter_scope: ?*ui.Scope = null,
    parameter_cache: OverlayCache = .{},
    parameter_color: ?ui.Color = null,
    parameter_rows: std.ArrayList(*ui.Node) = .empty,
    parameter_items: std.ArrayList([]u8) = .empty,
    parameter_selected: usize = 0,
    parameter_browsing: bool = false,
    parameter_filter: std.ArrayList(u8) = .empty,
    parameter_render_hash: u64 = 0,
    parameter_previewed_theme: ?[]u8 = null,
    notify_threshold_ms: ?u64 = null,
    notify_baseline_command_id: u64 = 0,
    active_command_record: ?u64 = null,
    command_record_retry: bool = false,
    command_message: ?*ui.Node = null,
    command_message_text: ?*ui.Node = null,
    shell_attach_pending: bool = false,
    shell_attach_record: ?u64 = null,
    shell_attach_owner: ?SessionHandle = null,
    history_command_record: ?u64 = null,
    history_command_owner: ?SessionHandle = null,
    line: command_palette.LineTracker = .{},
    local_input_node: *ui.Node,
    local_input_cache: OverlayCache = .{},
    /// 面板卡片节点：mount 时一次性创建（absolute + pass_through +
    /// z_index，默认隐藏）；行节点在 rows_box 里按匹配窗口重建。
    palette_panel: *ui.Node,
    palette_scope: *ui.Scope,
    palette_scroll: ui.widgets.ScrollAreaResult,
    palette_rows_box: *ui.Node,
    palette_header_title: *ui.Node,
    palette_count_text: *ui.Node,
    palette_example_text: *ui.Node,
    palette_rows: std.ArrayList(*ui.Node) = .empty,
    palette_row_tops: [builtin_commands.catalog.len]f32 = @splat(0),
    palette_content_height: f32 = 0,
    palette_hovered: ?usize = null,
    palette_last_width: f32 = overlay_styles.catalogue_width,
    /// 面板几何脏检查（复用光标/选区 overlay 的跳写机制）。
    palette_cache: OverlayCache = .{},
    /// 上次渲染的行窗口（first/count/selected_offset）：窗口没变时 ↑↓ 只用
    /// setBackground 刷两行，不走整表重建。
    palette_rendered: PaletteRendered = .{},
    /// Retained accessory nodes follow the same global appearance publication
    /// as the terminal, without rebuilding an open or hidden input overlay.
    overlay_colors: ?app_theme.Colors = null,
    overlay_blur: f32 = -1,
    /// Adopt notifications and execution both stay client-local.
    palette_observer: ?PaletteObserver = null,
    input_observer: ?InputObserver = null,
    broadcast_event: u64 = 0,
    keymap: ?*const @import("../config/keybindings.zig").Map = null,
    text_input_modified: bool = false,
    suppress_broadcast: bool = false,
    pending_paste_broadcast: bool = false,
    interaction_observer: ?InteractionObserver = null,
    /// Session-only switches set by @theme/@ts/@sync. They intentionally
    /// remain outside persisted Config and are owned by this terminal tab.
    local_state: local_command_state.State = .{},
    cmd_c_mode: CmdCMode = .smart,
    /// Updated by the worker/OSC state bridge. Fullscreen input is transparent.
    remote_input_context: RemoteInputContext = .{},
    history: history_replay.Timeline,
    history_live: ?history_replay.Timeline = null,
    history_player: ?*@import("history_player.zig").Player = null,
    history_player_owned: bool = false,
    history_surface: ?*TerminalSurface = null,
    history_surface_width: f32 = 0,
    history_surface_height: f32 = 0,
    history_hook_registered: bool = false,
    history_reading: ?@import("history_reading.zig").Model = null,
    history_reading_height: f32 = 0,
    history_reading_width: f32 = 0,
    history_reading_top: ?usize = null,
    // Borrowed only during renderFrameContent; the retained row layouts are copied.
    history_reading_presentation: ?[]const history_replay.Timeline.PresentationRow = null,
    history_notice: ?*ui.Node = null,
    profile_frame: u64 = 0,
    profile_refresh_calls: u64 = 0,
    profile_refresh_us: u64 = 0,
    profile_surface_us: u64 = 0,
    profile_history_us: u64 = 0,
    history_bar: ?*ui.Node = null,
    history_host: ?*ui.Node = null,
    history_track: ?*ui.Node = null,
    history_rail: ?*ui.Node = null,
    history_thumb: ?*ui.Node = null,
    /// Cached thumb translation so repositioning skips redundant dirty marks.
    history_thumb_x: f32 = 0,
    history_thumb_hovered: bool = false,
    live_scrollbar: ?*ui.Node = null,
    pending_pixel_scroll: f32 = 0,
    pixel_scroll_refresh: bool = false,
    history_fill: ?*ui.Node = null,
    history_dragging: bool = false,
    history_search_top: ?u32 = null,
    history_search_last_capture_ms: i64 = 0,
    history_search_dirty: bool = false,
    history_legacy_start: usize = 0,
    history_search_wire: std.ArrayList(u8) = .empty,
    search: terminal_search.Model,
    search_open: bool = false,
    search_scope: ?*ui.Scope = null,
    search_view: ?terminal_search.View = null,
    search_marks: std.ArrayList(*ui.Node) = .empty,
    service_search: ?terminal_service.SearchSnapshot = null,
    service_search_task: ?*terminal_service.SearchTask = null,
    service_search_shape: ?@import("../vt/search_task.zig").Shape = null,
    service_search_last_full_ms: ?f64 = null,
    service_search_background_scans: u64 = 0,
    service_search_synchronous_scans: u64 = 0,
    service_search_cancelled: u64 = 0,
    search_anchor: ?terminal_service.Anchor = null,
    search_locate_pending: bool = false,
    error_hint: ?*@import("command_error_hint_view.zig").View = null,

    const PaletteRendered = struct {
        first: usize = 0,
        count: usize = 0,
        selected_offset: ?usize = null,
    };

    /// Borrowed bytes and stable terminal identity are valid during callback.
    /// Called only after successful source input, with explicit @sync enabled.
    pub const InputObserver = struct {
        context: ?*anyopaque = null,
        on_input: *const fn (context: ?*anyopaque, source: *TerminalViewNode, bytes: []const u8) void,
        on_service_input: ?*const fn (?*anyopaque, SessionHandle, u64, @import("broadcast_event.zig").Payload) void = null,
        paste_stamp: ?*const fn (?*anyopaque, SessionHandle) u64 = null,
    };

    pub const PaletteObserver = struct {
        context: ?*anyopaque = null,
        on_command: *const fn (context: ?*anyopaque, command: []const u8, executed: bool) void,
        on_command_from: ?*const fn (?*anyopaque, *TerminalViewNode, []const u8, bool) void = null,
        parameter_candidates: ?*const fn (?*anyopaque, []const u8, std.mem.Allocator) anyerror![]const []const u8 = null,
        command_status: ?*const fn (?*anyopaque, *const TerminalViewNode, []const u8, []u8) ?[]const u8 = null,
        theme_card: ?*const fn (?*anyopaque, *ui.Cx, []const u8) anyerror!*ui.Node = null,
        preview_theme: ?*const fn (?*anyopaque, ?[]const u8) void = null,
        current_theme: ?*const fn (?*anyopaque) ?[]const u8 = null,
        host_detail: ?*const fn (?*anyopaque, []const u8, []u8) ?[]const u8 = null,
        on_command_notify: ?*const fn (?*anyopaque, *TerminalViewNode, []const u8, u64, i32) void = null,
    };

    pub const CmdCMode = enum { smart, copy_only, signal_only };
    pub const InteractionAction = enum { copy, paste, paste_without_newlines, menu };
    pub const InteractionObserver = struct {
        context: ?*anyopaque = null,
        on_action: *const fn (context: ?*anyopaque, action: InteractionAction, x: f32, y: f32) void,
    };
    pub const RemoteInputContext = struct {
        prompt_editing: bool = true,
        alternate_screen: bool = false,
        bracketed_paste: bool = false,
    };

    pub fn isHistoryOpen(self: *const TerminalViewNode) bool {
        return self.history_surface != null or self.history.selected != null;
    }

    fn activeSurface(self: *const TerminalViewNode) ?*TerminalSurface {
        return self.history_surface orelse self.terminal_surface;
    }

    pub fn bindHistoryPlayer(self: *TerminalViewNode, player: *@import("history_player.zig").Player, owned: bool) void {
        if (self.history_surface) |surface| {
            self.clearServiceSearch();
            self.history_surface = null;
            surface.destroy();
            self.history_surface_width = 0;
            self.history_surface_height = 0;
        }
        if (self.history_player_owned) if (self.history_player) |old| old.destroy();
        self.history_player = player;
        self.history_player_owned = owned;
    }

    fn canCaptureLiveHistory(self: *const TerminalViewNode) bool {
        if (self.terminal_surface) |surface| {
            if (surface.service.vtable.recording_lease != null) return true;
        }
        return self.worker != null;
    }

    fn captureLiveHistoryPlayer(self: *TerminalViewNode) ?*@import("history_player.zig").Player {
        const Player = @import("history_player.zig").Player;
        if (self.terminal_surface) |surface| {
            _ = surface.composite.flushRecording();
            if (surface.service.recordingLease()) |lease| {
                defer lease.release(lease.context);
                var timeline = lease.capture(lease.context, self.cx.allocator) catch return null;
                defer timeline.deinit();
                if (timeline.evicted_events == 0 and timeline.eventCount() > 0) {
                    return Player.initFromTimeline(self.cx.allocator, &timeline, lease.cols, lease.rows) catch return null;
                }
            } else |_| {}
        }
        if (self.worker) |worker| {
            if (worker.captureExport(self.cx.allocator)) |captured| {
                var snap = captured;
                defer snap.timeline.deinit();
                if (snap.timeline.evicted_events == 0 and snap.timeline.eventCount() > 0) {
                    return Player.initFromTimeline(self.cx.allocator, &snap.timeline, snap.cols, snap.rows) catch return null;
                }
            } else |_| {}
        }
        return null;
    }

    /// The workspace owns this slot outside its rounded content card.
    /// Return the bar to this view before tab switches or teardown.
    pub fn setHistoryHost(self: *TerminalViewNode, host: ?*ui.Node) !void {
        if (self.history_host != host) if (self.history_host) |previous| previous.setDisplay(.none);
        if (self.history_bar) |bar| {
            const parent = host orelse self.root;
            if (bar.parent != parent) {
                if (bar.parent) |old| self.cx.detachChild(old, bar);
                const anchor = self.history_notice orelse (if (self.history_surface) |s| s.root else self.rows_box);
                if (host != null) try parent.appendChild(self.cx.allocator, bar) else try parent.insertChildBefore(self.cx.allocator, bar, anchor);
            }
        }
        self.history_host = host;
        if (host) |slot| slot.setDisplay(if (self.isHistoryOpen()) .flex else .none);
    }

    fn mountHistoryBar(self: *TerminalViewNode) !void {
        const cx = self.cx;
        const c = app_theme.current();
        const bar = try ui.boxStyled(cx, @import("terminal_styles.zig").historyCard, .{});
        bar.meta.ownership.meta.test_id = "terminal.history.card";
        @import("layer_materials.zig").card(bar, .surface_1);
        const title = try ui.box(cx, .{ .direction = .row, .gap = 6, .align_items = .center, .flex_shrink = 0 }, .{});
        title.meta.ownership.meta.test_id = "terminal.history.title";
        const title_icon = try ui.iconTint(cx, ui.icons.history, c.accent, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
        const title_text = try ui.text(cx, "历史回溯 · 只读", .{ .font_size = 12, .color = c.fg_2 });
        try title.appendChild(cx.allocator, title_icon);
        try title.appendChild(cx.allocator, title_text);
        try bar.appendChild(cx.allocator, title);
        const styles = @import("terminal_styles.zig");
        // The track box is the pointer target: it keeps the 16px height so the
        // 6px visual rail never shrinks the click/drag area.
        const track = try ui.box(cx, .{
            .cursor = .pointer,
            .height = .{ .px = styles.history_track_height },
            .width = .fill(),
            .direction = .column,
            .justify = .center,
        }, .{});
        track.meta.ownership.meta.test_id = "terminal.history.track";
        // Visible groove, inset from the track box on the vertical axis.
        const rail = try ui.box(cx, .{
            .height = .{ .px = styles.history_rail_height },
            .width = .fill(),
            .background = c.well,
            .border = .{ .radius = styles.history_rail_height / 2 },
            .hit_behavior = .pass_through,
        }, .{});
        rail.meta.ownership.meta.test_id = "terminal.history.rail";
        // Replay progress paint. Anchored to the left edge and scaled so the
        // right edge lands on the current position.
        const fill = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } },
            .height = .{ .px = styles.history_rail_height },
            .width = .{ .percent = 100 },
            .background = c.accent,
            .border = .{ .radius = styles.history_rail_height / 2 },
            .hit_behavior = .pass_through,
        }, .{});
        fill.setTransformOrigin(cx.allocator, .topLeft());
        try rail.appendChild(cx.allocator, fill);
        // Positioning thumb: a pure indicator. It never takes pointer input, so
        // the track keeps the only focus/drag target.
        const thumb = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = styles.history_thumb_offset_y } },
            .width = .{ .px = styles.history_thumb_size },
            .height = .{ .px = styles.history_thumb_size },
            .background = styles.historyThumbFill(),
            .border = .{ .width = 0, .radius = styles.history_thumb_size / 2 },
            .shadow = .{ .color = ui.Color.rgba(0, 0, 0, 64), .blur = 4, .offset_x = 0, .offset_y = 1 },
            .hit_behavior = .pass_through,
        }, .{});
        thumb.meta.ownership.meta.test_id = "terminal.history.thumb";
        try rail.appendChild(cx.allocator, thumb);
        try track.appendChild(cx.allocator, rail);
        track.behavior.events.on_event = historyEvent;
        track.behavior.events.event_context = @ptrCast(self);
        track.on_capture_lost = historyCaptureLost;
        try bar.appendChild(cx.allocator, track);
        const help = try ui.text(cx, "--:-- · 100%", .{ .font_size = 11, .color = c.fg_2, .use_monospace_font = true, .text_align = .end });
        help.setStyleInline(cx.allocator, .{ .width = .{ .px = 116 }, .flex_shrink = 0 });
        help.meta.ownership.meta.test_id = "terminal.history.position";
        try bar.appendChild(cx.allocator, help);
        self.history_help = help;
        self.history_title_text = title_text;
        self.history_title_icon = title_icon;
        // Reserve a separate card above the terminal viewport. The card must
        // participate in layout rather than cover replay rows as an overlay.
        const bar_anchor = self.history_notice orelse (if (self.history_surface) |s| s.root else self.rows_box);
        try self.root.insertChildBefore(cx.allocator, bar, bar_anchor);
        bar.setDisplay(.none);
        self.history_bar = bar;
        self.history_track = track;
        self.history_rail = rail;
        self.history_fill = fill;
        self.history_thumb = thumb;
        try self.setHistoryHost(self.history_host);
    }

    pub fn openHistory(self: *TerminalViewNode) bool {
        if (self.isHistoryOpen()) return true;
        if (self.history_player == null and !self.archive_read_only) {
            if (self.captureLiveHistoryPlayer()) |player| {
                self.history_player = player;
                self.history_player_owned = true;
            }
        }
        if (self.history_player) |player| {
            const surface = TerminalSurface.create(self.cx, self.root, player.service(), self.surfaceOptions()) catch {
                if (self.history_player_owned) {
                    player.destroy();
                    self.history_player = null;
                    self.history_player_owned = false;
                }
                return false;
            };
            if (surface.root.parent) |parent| self.cx.detachChild(parent, surface.root);
            self.root.insertChildBefore(self.cx.allocator, surface.root, self.rows_box) catch {
                surface.destroy();
                if (self.history_player_owned) {
                    player.destroy();
                    self.history_player = null;
                    self.history_player_owned = false;
                }
                return false;
            };
            surface.root.setStyleInline(self.cx.allocator, .{ .flex = 1, .flex_shrink = 1, .min_height = 0 });
            surface.composite.viewport_follows_pane = true;
            surface.setCommandInfoVisible(self.command_info_visible);
            surface.menu_handler = self.terminal_menu_handler;
            surface.menu_owner = self.worker_menu_owner;
            surface.enhancement = .{ .context = self, .key = historySurfaceKey, .text = historySurfaceText, .event = null };
            if (self.terminal_theme) |theme| surface.setThemeWithPalette(theme, self.terminal_p3) catch {};
            if (player.has_application_events) player.syncApplicationRecords(&surface.composite) catch {};
            if (!self.history_hook_registered) {
                self.cx.addAfterLayoutHook(self, HistoryFrame.run) catch {};
                self.history_hook_registered = true;
            }
            self.refreshOverlayTheme();
            self.closeSearch();
            self.clearServiceSearch();
            self.cancelLocalCommand();
            self.clearPreedit();
            self.clearPendingPaste();
            self.paste_confirmation_pending = false;
            self.selection.clear();
            if (self.terminal_surface) |live| live.root.setDisplay(.none);
            self.rows_box.setDisplay(.none);
            self.cursor_overlay.setDisplay(.none);
            for (self.selection_overlays[0..self.selection_overlay_len]) |node| node.setDisplay(.none);
            if (self.input_highlight_node) |node| node.setDisplay(.none);
            if (self.input_highlight_bar) |node| node.setDisplay(.none);
            self.history_surface = surface;
            self.history_surface_width = 0;
            self.history_surface_height = 0;
            surface.install();
            self.history.selected = player.current_event;
            if (self.history_bar) |bar| bar.setDisplay(.flex);
            if (self.history_host) |host| host.setDisplay(.flex);
            self.setHistoryThumbEmphasis(1);
            self.root.setStyle(self.cx.allocator, .padding, ui.Padding{});
            _ = self.refreshHistorySurface();
            self.updateHistoryPosition();
            self.focus();
            self.cx.requestRedraw();
            return true;
        }
        if (self.history.frames.items.len == 0) return false;
        if (!self.archive_read_only and self.history_live == null) self.history_live = self.history.clone() catch return false;
        if (self.history_reading == null) self.history_reading = @import("history_reading.zig").Model.init(self.cx.allocator, &self.history) catch {
            if (self.history_live) |*live| live.deinit();
            self.history_live = null;
            return false;
        };
        if (!self.history.open()) return false;
        if (self.terminal_surface) |surface| {
            surface.root.setDisplay(.none);
            self.rows_box.setDisplay(.flex);
            if (surface.snapshot) |snapshot| {
                const rgb = snapshot.projection.colors.foreground;
                self.setThemeColors(ui.Color.rgb(@truncate(rgb >> 16), @truncate(rgb >> 8), @truncate(rgb)), self.idle_border_color, self.focus_border_color);
            }
        }
        self.refreshOverlayTheme();
        self.closeSearch();
        self.cancelLocalCommand();
        self.clearPreedit();
        self.clearPendingPaste();
        self.paste_confirmation_pending = false;
        self.selection.clear();
        if (self.history_bar) |bar| bar.setDisplay(.flex);
        if (self.history_host) |host| host.setDisplay(.flex);
        self.setHistoryThumbEmphasis(1);
        self.rows_box.style.padding.top = self.historyContentPadding().top;
        self.rows_box.style.padding.bottom = self.historyContentPadding().bottom;
        self.layoutHistoryReading();
        self.renderHistoryReading() catch {};
        self.focus();
        return true;
    }

    pub fn closeHistory(self: *TerminalViewNode) void {
        if (self.archive_read_only) return;
        if (self.history_surface) |surface| {
            if (self.history_dragging) self.cx.releasePointerCapture();
            self.closeSearch();
            self.clearServiceSearch();
            self.history_dragging = false;
            self.history_thumb_hovered = false;
            if (self.history_thumb) |thumb| {
                thumb.snapTransition(self.cx.allocator, .scale_x, 1);
                thumb.snapTransition(self.cx.allocator, .scale_y, 1);
            }
            self.history_surface = null;
            surface.destroy();
            self.history_surface_width = 0;
            self.history_surface_height = 0;
            if (self.history_player_owned) {
                if (self.history_player) |player| player.destroy();
                self.history_player = null;
                self.history_player_owned = false;
            }
            self.history.selected = null;
            self.selection.clear();
            if (self.history_bar) |bar| bar.setDisplay(.none);
            if (self.history_host) |host| host.setDisplay(.none);
            if (self.terminal_surface) |live| {
                live.root.setDisplay(.flex);
                live.install();
                live.force_snapshot = true;
            } else {
                self.rows_box.setDisplay(.flex);
                if (self.worker != null) {
                    self.root.behavior.events.key_context = @ptrCast(self);
                    self.root.behavior.events.event_context = @ptrCast(self);
                    self.root.behavior.events.on_key_down = onWorkerKeyDown;
                    self.root.behavior.events.on_event = onWorkerEvent;
                    self.root.behavior.events.on_scroll = onWorkerScroll;
                    self.root.behavior.interaction.text_input_client = .{
                        .context = @ptrCast(self),
                        .text_len = textInputLen,
                        .copy_text = textInputCopy,
                        .selection = textInputSelection,
                    };
                }
            }
            if (self.history_command_record) |id| {
                if (self.history_command_owner) |owner| {
                    _ = self.finishCommandRecord(owner, id, .success, "已退出会话历史");
                }
                self.history_command_record = null;
                self.history_command_owner = null;
            }
            self.focus();
            self.cx.requestRedraw();
            return;
        }
        if (self.history_dragging) self.cx.releasePointerCapture();
        self.history.close();
        if (self.history_reading) |*reading| reading.deinit();
        self.history_reading = null;
        if (self.history_live) |live| {
            self.history.deinit();
            self.history = live;
            self.history_live = null;
        }
        if (self.terminal_surface) |surface| {
            surface.root.setDisplay(.flex);
            self.rows_box.setDisplay(.none);
        }
        self.history_search_top = null;
        self.history_reading_top = null;
        self.history_dragging = false;
        // Hiding the bar never delivers mouse_leave, so drop the hover emphasis
        // here; a reopen must not start with an enlarged indicator.
        self.history_thumb_hovered = false;
        if (self.history_thumb) |thumb| {
            thumb.snapTransition(self.cx.allocator, .scale_x, 1);
            thumb.snapTransition(self.cx.allocator, .scale_y, 1);
        }
        self.selection.clear();
        if (self.history_bar) |bar| bar.setDisplay(.none);
        if (self.history_host) |host| host.setDisplay(.none);
        self.rows_box.style.padding.top = self.historyContentPadding().top;
        self.rows_box.style.padding.bottom = self.historyContentPadding().bottom;
        if (self.history.latest()) |entry| _ = self.renderFrame(self.cx, text_frame.decode(entry.wire).?) catch {};
        if (self.terminal_surface != null) {
            for (self.record_markers) |maybe| if (maybe) |node| node.setDisplay(.none);
            for (&self.record_qrs) |*qr| qr.hide();
            for (self.record_times) |maybe| if (maybe) |node| node.setDisplay(.none);
            for (self.record_states) |maybe| if (maybe) |node| node.setDisplay(.none);
            for (self.history_command_info) |maybe| if (maybe) |node| node.setDisplay(.none);
            for (self.timestamp_nodes) |maybe| if (maybe) |node| node.setDisplay(.none);
        } else if (self.legacy_document != null and self.legacy_document.?.composed()) {
            _ = self.refreshLegacyDocument() catch false;
        }
        if (self.history_command_record) |id| {
            if (self.history_command_owner) |owner| {
                _ = self.finishCommandRecord(owner, id, .success, "已退出会话历史");
            }
            self.history_command_record = null;
            self.history_command_owner = null;
        }
        self.focus();
    }

    /// Extracts a selection from the frame currently shown by history replay.
    /// Archived panes have no worker, so copy must use the retained VT frame
    /// rather than the live worker selection API.
    fn copyHistorySelection(self: *TerminalViewNode, selection: @import("../vt/engine.zig").Selection, allocator: std.mem.Allocator) ![]u8 {
        const entry = self.history.current() orelse return allocator.alloc(u8, 0);
        if (self.history_reading_top != null) return self.copyReadingSelection(selection, allocator);
        if (entry.search) |document| if (entry.presentation.len > 0) {
            var first_row: ?usize = null;
            var last_row: ?usize = null;
            if (self.history_search_top) |top| {
                first_row = top + selection.start_row;
                last_row = top + selection.end_row;
            } else {
                const first_index = selection.start_row + self.history_display_skip;
                const last_index = selection.end_row + self.history_display_skip;
                if (first_index >= entry.presentation.len or last_index >= entry.presentation.len) return error.StaleSelection;
                for (document.rows, 0..) |row, i| {
                    if (std.meta.eql(row.id, entry.presentation[@intCast(first_index)].id)) first_row = i;
                    if (std.meta.eql(row.id, entry.presentation[@intCast(last_index)].id)) last_row = i;
                }
            }
            const first = first_row orelse return error.StaleSelection;
            const last = last_row orelse return error.StaleSelection;
            if (last >= document.rows.len or first > last) return error.StaleSelection;
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(allocator);
            var index = first;
            while (index <= last) : (index += 1) {
                if (index > first and (self.local_state.block_selection or !std.meta.eql(document.rows[index].logical_id, document.rows[index - 1].logical_id))) try text.append(allocator, '\n');
                const left = if (self.local_state.block_selection) @min(selection.start_col, selection.end_col) else if (index == first) selection.start_col else 0;
                const right = if (self.local_state.block_selection) @max(selection.start_col, selection.end_col) +| 1 else if (index == last) selection.end_col +| 1 else std.math.maxInt(u16);
                for (document.spans) |span| {
                    if (span.row < index) continue;
                    if (span.row > index) break;
                    if (span.columns(left, right)) |clipped| try text.appendSlice(allocator, document.text[clipped.start..clipped.end]);
                }
                if (text.items.len > 1024 * 1024) return error.SelectionTooLarge;
            }
            return text.toOwnedSlice(allocator);
        };
        const frame = text_frame.decode(if (self.history_search_top != null) self.history_search_wire.items else entry.wire) orelse return error.InvalidFrame;
        return extractFrameSelection(frame, selection, allocator);
    }

    fn copyReadingSelection(self: *TerminalViewNode, selection: @import("../vt/engine.zig").Selection, allocator: std.mem.Allocator) ![]u8 {
        const reading = self.history_reading orelse return error.StaleSelection;
        const top = self.history_reading_top orelse return error.StaleSelection;
        const first = top + selection.start_row;
        const last = top + selection.end_row;
        if (first > last or last >= reading.anchors.items.len) return error.StaleSelection;
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(allocator);
        for (reading.anchors.items[first .. last + 1], first..) |anchor, index| {
            const entry = self.history.frames.items[anchor.frame_index];
            if (index > first) {
                const previous = reading.anchors.items[index - 1];
                const continuation = anchor.has_document and previous.has_document and std.meta.eql(entry.search.?.rows[anchor.row].logical_id, self.history.frames.items[previous.frame_index].search.?.rows[previous.row].logical_id);
                if (self.local_state.block_selection or !continuation) try output.append(allocator, '\n');
            }
            const left = if (self.local_state.block_selection) @min(selection.start_col, selection.end_col) else if (index == first) selection.start_col else 0;
            const right = if (self.local_state.block_selection) @max(selection.start_col, selection.end_col) +| 1 else if (index == last) selection.end_col +| 1 else std.math.maxInt(u16);
            if (anchor.has_document) {
                const document = entry.search.?;
                for (document.spans) |span| {
                    if (span.row < anchor.row) continue;
                    if (span.row > anchor.row) break;
                    if (span.columns(left, right)) |clipped| try output.appendSlice(allocator, document.text[clipped.start..clipped.end]);
                }
            } else {
                const source = text_frame.decode(entry.wire) orelse return error.InvalidFrame;
                const copied = try extractFrameSelection(source, .{ .start_row = anchor.row, .end_row = anchor.row, .start_col = left, .end_col = right }, allocator);
                defer allocator.free(copied);
                try output.appendSlice(allocator, copied);
            }
            if (output.items.len > 1024 * 1024) return error.SelectionTooLarge;
        }
        return output.toOwnedSlice(allocator);
    }

    fn recordingHistory(self: *TerminalViewNode) *history_replay.Timeline {
        return if (self.history_live) |*live| live else &self.history;
    }
    fn historyViewportHeight(self: *TerminalViewNode) f32 {
        const bounds = self.rows_box.globalRect();
        const height = if (bounds.h > 0) bounds.h else self.root.globalRect().h;
        const padding = self.historyContentPadding();
        return @max(self.cell_height, height - padding.top - padding.bottom);
    }
    fn layoutHistoryReading(self: *TerminalViewNode) void {
        const reading = if (self.history_reading) |*value| value else return;
        self.history_reading_height = self.historyViewportHeight();
        self.history_reading_width = self.rows_box.globalRect().w;
        reading.layout(&self.history, self.cell_height, self.history_reading_height);
    }
    fn renderHistoryReading(self: *TerminalViewNode) !void {
        const reading = if (self.history_reading) |*value| value else return;
        if (reading.anchors.items.len == 0) return;
        const position = reading.position;
        self.history.selected = position.frame_index;
        self.history_reading_top = position.anchor;
        self.history_search_top = null;
        self.history_display_skip = 0;
        self.rows_box.style.padding.top = self.historyContentPadding().top - position.pixel;
        self.selection.clear();

        // The reading index can cross frame boundaries within one viewport.
        // Paint each indexed row from its retained witness, including rows
        // after an older frame's blank tail, rather than repainting one frame.
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(self.cx.allocator);
        var spans: std.ArrayList(text_frame.WireSpan) = .empty;
        defer spans.deinit(self.cx.allocator);
        var presentation: [max_grid_rows]history_replay.Timeline.PresentationRow = undefined;
        var count: usize = 0;
        var cols: u16 = 1;
        const origin = reading.anchors.items[position.anchor].y;
        for (reading.anchors.items[position.anchor..]) |anchor| {
            if (count == max_grid_rows or (count > 0 and anchor.y >= reading.offset + reading.viewport)) break;
            const entry = self.history.frames.items[anchor.frame_index];
            const recorded = text_frame.decode(entry.wire) orelse return error.InvalidFrame;
            cols = @max(cols, recorded.cols);
            if (count > 0) try output.append(self.cx.allocator, '\n');
            var meta: history_replay.Timeline.PresentationRow = .{ .y = @intCast(count), .id = .{ 0, anchor.row }, .kind = 0, .state = 0, .timestamp = anchor.timestamp };
            if (anchor.has_document) {
                const document = entry.search.?;
                const row = document.rows[anchor.row];
                meta = .{ .layout = row.presentation, .y = @intCast(count), .id = row.id, .kind = row.application_kind, .state = row.application_state, .timestamp = row.timestamp_ms };
                var lo: usize = 0;
                var hi = document.spans.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (document.spans[mid].row < anchor.row) lo = mid + 1 else hi = mid;
                }
                var column: u16 = 0;
                for (document.spans[lo..]) |cell| {
                    if (cell.row != anchor.row) break;
                    if (cell.col > column) try output.appendNTimes(self.cx.allocator, ' ', cell.col - column);
                    const at = output.items.len;
                    try output.appendSlice(self.cx.allocator, document.text[cell.start..cell.end]);
                    column = cell.col + cell.width;
                    const style = @import("history_colors.zig").resolve(cell, row.application_kind, self.terminal_theme, entry.reverse_colors);
                    try appendHistoryStyle(self.cx.allocator, &spans, at, output.items.len, style);
                }
            } else {
                if (anchor.row < entry.presentation.len) {
                    meta = entry.presentation[anchor.row];
                    meta.y = @intCast(count);
                }
                var start: usize = 0;
                for (0..anchor.row) |_| start = (std.mem.indexOfScalarPos(u8, recorded.text, start, '\n') orelse return error.InvalidFrame) + 1;
                const end = std.mem.indexOfScalarPos(u8, recorded.text, start, '\n') orelse recorded.text.len;
                const at = output.items.len;
                try output.appendSlice(self.cx.allocator, recorded.text[start..end]);
                const painted = try @import("history_colors.zig").frame(self.cx.allocator, entry, self.terminal_theme);
                defer painted.deinit(self.cx.allocator);
                for (painted.frame.spans) |span| {
                    const from = @max(start, span.start);
                    const to = @min(end, span.end);
                    if (to <= from) continue;
                    try appendHistoryStyle(self.cx.allocator, &spans, at + from - start, at + to - start, .{ .color = span.color, .bg = span.bg, .flags = span.flags });
                }
            }
            const glyph_y = anchor.y - origin + meta.layout.before;
            meta.layout.article_y += glyph_y - (meta.layout.y orelse @as(f32, @floatFromInt(anchor.row)) * self.cell_height);
            meta.layout.y = glyph_y;
            presentation[count] = meta;
            count += 1;
        }
        self.history_search_wire.clearRetainingCapacity();
        const style_bytes = spans.items.len * text_frame.span_wire_bytes;
        try self.history_search_wire.resize(self.cx.allocator, text_frame.header_bytes + style_bytes + output.items.len);
        text_frame.encodeHeader(self.history_search_wire.items[0..text_frame.header_bytes], .{ .visible = false }, cols, @intCast(count), spans.items.len, output.items.len);
        for (spans.items, 0..) |span, index| {
            const at = text_frame.header_bytes + index * text_frame.span_wire_bytes;
            const bytes = self.history_search_wire.items[at..][0..text_frame.span_wire_bytes];
            std.mem.writeInt(u32, bytes[0..4], span.start, .little);
            std.mem.writeInt(u32, bytes[4..8], span.end, .little);
            std.mem.writeInt(u32, bytes[8..12], span.color, .little);
            std.mem.writeInt(u32, bytes[12..16], span.bg, .little);
            std.mem.writeInt(u32, bytes[16..20], span.flags, .little);
        }
        @memcpy(self.history_search_wire.items[text_frame.header_bytes + style_bytes ..], output.items);
        self.history_reading_presentation = presentation[0..count];
        defer self.history_reading_presentation = null;
        _ = try self.renderFrameContent(self.cx, text_frame.decode(self.history_search_wire.items) orelse return error.InvalidFrame);
        self.updateHistoryPosition();
        self.updateMetrics();
        if (self.search_open) try self.refreshSearchMarks();
        self.cx.requestRedraw();
    }
    fn appendHistoryStyle(allocator: std.mem.Allocator, spans: *std.ArrayList(text_frame.WireSpan), start: usize, end: usize, style: @import("history_colors.zig").Style) !void {
        if (style.color == 0 and style.bg == 0 and style.flags == 0) return;
        if (spans.items.len > 0) {
            const previous = &spans.items[spans.items.len - 1];
            if (previous.end == start and previous.color == style.color and previous.bg == style.bg and previous.flags == style.flags) {
                previous.end = @intCast(end);
                return;
            }
        }
        if (spans.items.len == std.math.maxInt(u16)) return error.SearchTooLarge;
        try spans.append(allocator, .{ .start = @intCast(start), .end = @intCast(end), .color = style.color, .bg = style.bg, .flags = style.flags });
    }
    /// Move the positioning thumb to the current replay position. The thumb is
    /// a composite-only offset, so this never invalidates layout.
    fn positionHistoryThumb(self: *TerminalViewNode) void {
        const thumb = self.history_thumb orelse return;
        // The rail is the thumb's containing block, so its width is the travel
        // span the offset is resolved against.
        const rail = self.history_rail orelse return;
        const fraction: f32 = if (self.history_surface != null)
            if (self.history_player) |player| player.fraction() else return
        else if (self.history_reading) |*value|
            value.fraction()
        else
            return;
        const rail_width = rail.rectFromWorldOrFallback().w;
        if (rail_width <= 0) return;
        const travel = @max(@as(f32, 0), rail_width - @import("terminal_styles.zig").history_thumb_size);
        const x = travel * std.math.clamp(fraction, 0, 1);
        if (@abs(x - self.history_thumb_x) <= 0.1) return;
        self.history_thumb_x = x;
        thumb.setTranslateX(x);
    }
    /// Hover/drag emphasis for the positioning thumb. The thumb carries no
    /// interaction of its own; the track drives this from its own hover/drag
    /// state so the indicator never becomes a second target.
    fn setHistoryThumbEmphasis(self: *TerminalViewNode, scale: f32) void {
        const thumb = self.history_thumb orelse return;
        if (@abs(thumb.style.scale_x() - scale) <= 0.001) return;
        ui.animateNode(thumb, self.cx.allocator, .{ .prop = .scale_x, .to = scale, .duration = 0.14 });
        ui.animateNode(thumb, self.cx.allocator, .{ .prop = .scale_y, .to = scale, .duration = 0.14 });
    }
    fn historyThumbRestScale(self: *const TerminalViewNode) f32 {
        return if (self.history_dragging or self.history_thumb_hovered) @import("terminal_styles.zig").history_thumb_hover_scale else 1;
    }
    fn updateHistoryPosition(self: *TerminalViewNode) void {
        const fraction: f32, const focusable: bool, const time: ?i64, const frame_time: bool = if (self.history_surface != null) blk: {
            const player = self.history_player orelse return;
            break :blk .{ player.fraction(), player.events.len > 1, player.currentTimeMs(), player.frame_time_mode };
        } else if (self.history_reading) |*reading|
            .{ reading.fraction(), reading.maximum > 0, reading.position.time_ms, reading.position.frame_time }
        else
            return;
        if (self.history_fill) |fill| fill.snapTransition(self.cx.allocator, .scale_x, fraction);
        if (self.history_track) |track| track.behavior.interaction.focusable = focusable;
        self.positionHistoryThumb();
        if (self.history_help) |help| {
            var buffer: [96]u8 = undefined;
            const percent: u32 = @intFromFloat(@round(fraction * 100));
            const label = if (time) |ms| blk: {
                if (frame_time and ms < 1_000_000_000_000) {
                    const positive: u64 = @intCast(@max(0, ms));
                    break :blk std.fmt.bufPrint(&buffer, "帧 {d}:{d:0>2} · {d}%", .{ positive / 60000, (positive / 1000) % 60, percent }) catch "时间未知";
                }
                var date: [64]u8 = undefined;
                const local = @import("history_styles.zig").dateLabel(&date, ms);
                if (local.len < 16) break :blk "时间未知";
                const seconds: u64 = @intCast(@mod(@divFloor(ms, 1000), 60));
                break :blk std.fmt.bufPrint(&buffer, "{s}:{d:0>2} · {d}%", .{ local[11..16], seconds, percent }) catch "时间未知";
            } else "时间未知";
            help.setTextContent(self.cx.allocator, label) catch {};
        }
    }
    fn seekHistoryEvent(self: *TerminalViewNode, target: usize) void {
        const player = self.history_player orelse return;
        const surface = self.history_surface orelse return;
        player.seekTo(target, &surface.composite) catch return;
        self.history.selected = player.current_event;
        surface.clearSelection();
        surface.force_snapshot = true;
        if (self.search_open) self.clearServiceSearch();
        _ = self.refreshHistorySurface();
        self.updateHistoryPosition();
        self.cx.requestRedraw();
    }
    fn seekHistory(self: *TerminalViewNode, x: f32) void {
        const track = self.history_track orelse return;
        const rect = track.globalRect();
        if (rect.w <= 0) return;
        if (self.history_surface != null) {
            const player = self.history_player orelse return;
            if (player.events.len <= 1) return;
            self.seekHistoryEvent(player.eventIndexForFraction(std.math.clamp((x - rect.x) / rect.w, 0, 1)));
            return;
        }
        const reading = if (self.history_reading) |*value| value else return;
        if (reading.maximum <= 0) return;
        reading.seek(std.math.clamp((x - rect.x) / rect.w, 0, 1));
        self.renderHistoryReading() catch {};
        if (self.search_open) self.refreshSearchMarks() catch {};
    }
    fn scrollHistory(self: *TerminalViewNode, delta: f32) void {
        const reading = if (self.history_reading) |*value| value else return;
        reading.scroll(delta);
        self.renderHistoryReading() catch {};
    }
    pub fn refreshHistorySurface(self: *TerminalViewNode) bool {
        const surface = self.history_surface orelse return false;
        if (self.grid_scale != self.cx.window_scale) self.refreshGridScale();
        surface.configure(self.surfaceOptions());
        const rect = surface.root.rectFromWorldOrFallback();
        const bounds_changed = @abs(rect.w - self.history_surface_width) > 0.1 or @abs(rect.h - self.history_surface_height) > 0.1;
        if (bounds_changed) {
            self.history_surface_width = rect.w;
            self.history_surface_height = rect.h;
            surface.paint_pending = true;
        }
        const changed = surface.refresh(surface.owner, self.pane_active) catch |err| blk: {
            applog.warn(.ui, "history surface refresh failed: {s}", .{@errorName(err)});
            break :blk false;
        };
        const canvas = surface.root.globalRect();
        self.metrics.origin_x = canvas.x + surface.contentPadding().left + surface.bodyX();
        self.metrics.origin_y = canvas.y + surface.contentPadding().top;
        self.metrics.cell_width = surface.options.cell_width;
        self.metrics.cell_height = surface.options.row_height;
        if (surface.snapshot) |snap| {
            self.frame_cols = snap.projection.cols;
            self.frame_rows = snap.projection.rows;
            self.frame_cursor = .{ .row = snap.projection.cursor.row, .col = snap.projection.cursor.col, .visible = false };
            self.has_frame = true;
            self.metrics.cols = self.frame_cols;
        }
        self.updateGridStatus();
        if (self.search_open) {
            self.refreshServiceSearch() catch {};
            if (self.search_view) |*view| view.fitPane(self.root.rectFromWorldOrFallback().w);
            self.refreshSearchMarks() catch {};
        }
        return changed or bounds_changed;
    }
    fn historySurfaceKey(raw: *anyopaque, key: ui.events.KeyCode, modifiers: ui.events.Modifiers) bool {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
        if (key == .escape) {
            if (self.search_open) {
                self.closeSearch();
            } else if (!self.archive_read_only) {
                self.closeHistory();
            }
            return true;
        }
        if (key == .f and ui.events.primaryModifier(modifiers)) {
            self.openSearch();
            return true;
        }
        if (!modifiers.super and !modifiers.ctrl and !modifiers.alt) {
            const surface = self.history_surface orelse return false;
            switch (key) {
                .home => {
                    surface.service.scroll(.top) catch {};
                    surface.force_snapshot = true;
                    _ = self.refreshHistorySurface();
                    return true;
                },
                .end => {
                    surface.service.scroll(.bottom) catch {};
                    surface.force_snapshot = true;
                    _ = self.refreshHistorySurface();
                    return true;
                },
                .page_up, .page_down => {
                    const step: i32 = if (surface.snapshot) |snap| @max(1, @as(i32, @intCast(snap.projection.scrollback.viewport_rows))) else 10;
                    surface.pending_scroll_rows +|= if (key == .page_up) -step else step;
                    surface.force_snapshot = true;
                    _ = self.refreshHistorySurface();
                    return true;
                },
                else => {},
            }
        }
        return false;
    }
    fn historySurfaceText(_: *anyopaque, _: []const u8) bool {
        return true;
    }
    pub fn setArchiveNotice(self: *TerminalViewNode, message: []const u8) void {
        if (self.history_notice == null) {
            const node = ui.text(self.cx, message, .{ .font_size = 11, .line_height = 1.4, .color = app_theme.current().fg_2, .wrap = .word }) catch return;
            node.meta.ownership.meta.test_id = "terminal.history.notice";
            node.setStyleInline(self.cx.allocator, .{ .width = .fill(), .padding = .{ .left = 14, .right = 14, .top = 6, .bottom = 6 }, .flex_shrink = 0 });
            const anchor = if (self.history_surface) |s| s.root else self.rows_box;
            self.root.insertChildBefore(self.cx.allocator, node, anchor) catch return;
            self.history_notice = node;
        } else self.history_notice.?.setTextContent(self.cx.allocator, message) catch {};
    }
    const HistoryFrame = struct {
        fn run(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
            const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
            var ancestor: ?*ui.Node = self.root;
            while (ancestor) |node| : (ancestor = node.parent) if (node.style.display == .none) return .done;
            if (self.history_surface != null) {
                const changed = self.refreshHistorySurface();
                self.positionHistoryThumb();
                return if (changed) .needs_layout else .done;
            }
            if (self.history.selected == null or self.history_reading == null) return .done;
            self.updateHistoricalCommandHover();
            const height = self.historyViewportHeight();
            const width = self.rows_box.globalRect().w;
            if (@abs(height - self.history_reading_height) > 0.1 or @abs(width - self.history_reading_width) > 0.1 or self.history_reading.?.row_height != self.cell_height) {
                self.layoutHistoryReading();
                self.renderHistoryReading() catch {};
                return .needs_layout;
            }
            // The thumb offset depends on the laid-out rail width, so refresh it
            // here as well; it is composite-only and never asks for relayout.
            self.positionHistoryThumb();
            return .done;
        }
    };

    fn historyCaptureLost(node: *ui.Node) void {
        const self: *TerminalViewNode = @ptrCast(@alignCast(node.behavior.events.event_context orelse return));
        self.history_dragging = false;
        self.setHistoryThumbEmphasis(self.historyThumbRestScale());
    }

    fn historyEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw orelse return .ignored));
        switch (event) {
            .mouse_enter => {
                self.history_thumb_hovered = true;
                self.setHistoryThumbEmphasis(self.historyThumbRestScale());
                return .ignored;
            },
            .mouse_leave => {
                self.history_thumb_hovered = false;
                self.setHistoryThumbEmphasis(self.historyThumbRestScale());
                return .ignored;
            },
            .mouse_down => |mouse| {
                if (mouse.button != .left) return .ignored;
                const track = self.history_track orelse return .ignored;
                self.cx.setPointerCapture(track);
                // The cursor lease expires when the track loses capture.
                _ = self.cx.acquireCursor(track, track.style.cursor) catch {};
                self.history_dragging = true;
                self.setHistoryThumbEmphasis(self.historyThumbRestScale());
                self.seekHistory(mouse.x);
                return .stop;
            },
            .mouse_move => |mouse| {
                if (!self.history_dragging) return .ignored;
                self.seekHistory(mouse.x);
                return .stop;
            },
            .mouse_up => |mouse| {
                if (!self.history_dragging) return .ignored;
                self.seekHistory(mouse.x);
                self.history_dragging = false;
                self.setHistoryThumbEmphasis(self.historyThumbRestScale());
                self.cx.releasePointerCapture();
                return .stop;
            },
            .key_down => |key| {
                if (key.key == .escape) {
                    if (self.search_open) self.closeSearch() else self.closeHistory();
                    return .stop;
                }
                if (key.key == .f and ui.events.primaryModifier(key.modifiers)) {
                    self.openSearch();
                    return .stop;
                }
                if (self.history_surface != null) {
                    const player = self.history_player orelse return .ignored;
                    if (player.events.len <= 1) return .ignored;
                    const target = switch (key.key) {
                        .left, .up => player.current_event -| 1,
                        .right, .down => @min(player.events.len - 1, player.current_event + 1),
                        .home => 0,
                        .end => player.events.len - 1,
                        else => return .ignored,
                    };
                    self.seekHistoryEvent(target);
                    return .stop;
                }
                const reading = if (self.history_reading) |*value| value else return .ignored;
                if (reading.maximum <= 0) return .ignored;
                switch (key.key) {
                    .left, .up => reading.scroll(-self.cell_height),
                    .right, .down => reading.scroll(self.cell_height),
                    .home => reading.seek(0),
                    .end => reading.seek(1),
                    else => return .ignored,
                }
                self.renderHistoryReading() catch {};
                return .stop;
            },
            else => return .ignored,
        }
    }

    pub fn openSearch(self: *TerminalViewNode) void {
        self.search_open = true;
        self.search.open = true;
        if (self.history_surface != null) {
            self.refreshServiceSearch() catch {};
        } else if (self.history_reading) |reading| {
            self.search.setSource(reading.text.items) catch {};
        } else if (self.history.current()) |entry| {
            self.history_legacy_start = self.history.legacyOffset(self.history.selected.?);
            if (entry.search) |document| {
                self.search.setSource(document.text) catch {};
            } else if (self.history.legacySource(self.cx.allocator)) |source| {
                defer self.cx.allocator.free(source);
                self.search.setSource(source) catch {};
            } else |_| {}
        } else if (self.terminal_surface != null) {
            self.refreshServiceSearch() catch {};
        } else if (self.worker != null) {
            if (self.legacySearchText(self.cx.allocator)) |text| {
                defer self.cx.allocator.free(text);
                self.search.setSource(text) catch {};
            } else |_| {}
        }
        if (self.search_view) |*view| {
            view.root.setDisplay(.flex);
            view.refresh();
            view.focus();
        }
        if (self.search.query.items.len > 0) self.locateSearch();
        self.cx.requestRedraw();
    }
    pub fn closeSearch(self: *TerminalViewNode) void {
        self.cancelServiceSearch();
        self.search_open = false;
        self.search.close();
        self.search_locate_pending = false;
        if (self.search_view) |*view| view.root.setDisplay(.none);
        for (self.search_marks.items) |mark| mark.setDisplay(.none);
        self.focus();
    }

    /// Called after the view has been moved into its stable SessionTab address.
    pub fn attachSearch(self: *TerminalViewNode, scope: *ui.Scope) !void {
        const child = try scope.childScope();
        self.search_scope = child;
        try self.cx.addAfterLayoutHook(self, HistoryFrame.run);
        self.history_hook_registered = true;
        self.palette_panel.behavior.events.capture_context = @ptrCast(self);
        self.palette_panel.behavior.events.on_event_capture = palettePointer;
        try self.mountHistoryBar();
        const view = try terminal_search.mount(self.cx, child, &self.search, .{
            .context = @ptrCast(self),
            .on_query = searchQuery,
            .on_next = searchNext,
            .on_previous = searchPrevious,
            .on_close = searchClose,
        });
        self.search_view = view;
        view.root.setDisplay(.none);
        try self.root.appendChild(self.cx.allocator, view.root);
        // Workspace parent scopes dispose children before their own cleanup.
        // Retire the borrowed child pointer while it is still alive, and blur
        // search before the Input's event contexts are released.
        try child.onCleanup(TerminalViewNode, self, disposeSearchScope);
    }

    fn disposeSearchScope(self: *TerminalViewNode) void {
        self.search_scope = null;
        if (self.search_view) |view| if (view.root.parent) |parent| self.cx.detachChild(parent, view.root);
    }

    fn searchQuery(raw: ?*anyopaque, _: []const u8) void {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw.?));
        self.releaseSearchAnchor();
        self.locateSearch();
    }
    fn searchNext(raw: ?*anyopaque) void {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw.?));
        self.search.next();
        self.locateSearch();
    }
    fn searchPrevious(raw: ?*anyopaque) void {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw.?));
        self.search.previous();
        self.locateSearch();
    }
    fn searchClose(raw: ?*anyopaque) void {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw.?));
        self.closeSearch();
    }
    fn locateSearch(self: *TerminalViewNode) void {
        if (self.search_view) |*view| view.refresh();
        if (self.search.currentIndex()) |index| if (self.search.match(index)) |hit| {
            if (self.history_surface) |surface| {
                self.search_locate_pending = true;
                self.locateServiceSearch(surface, hit) catch {};
                _ = self.refreshHistorySurface();
            } else if (self.history_reading) |*reading| {
                reading.locate(hit.start);
                self.renderHistoryReading() catch {};
            } else if (self.history.current()) |entry| {
                if (entry.search != null) {
                    self.locateHistorySearch(hit) catch {};
                } else if (self.history.legacyLocation(hit.start)) |location| {
                    self.history.selected = location.frame;
                    self.history_legacy_start = location.start;
                    _ = self.renderFrame(self.cx, text_frame.decode(self.history.current().?.wire).?) catch {};
                }
            } else if (self.terminal_surface) |surface| {
                self.search_locate_pending = true;
                self.locateServiceSearch(surface, hit) catch {};
            } else if (self.legacy_document != null and self.legacy_document.?.composed() and !self.legacy_document.?.alternate) {
                const doc = self.legacy_document.?;
                if (doc.cached) |captured| if (captured.point(hit.start)) |point| {
                    const anchor = doc.service().createAnchor(point) catch return;
                    defer doc.service().releaseAnchor(anchor) catch {};
                    doc.service().scroll(.{ .anchor = anchor }) catch {};
                    _ = self.refreshLegacyDocument() catch false;
                };
            } else if (self.worker) |worker| {
                worker.locateSearchRow(std.mem.count(u8, self.search.source.items[0..hit.start], "\n"));
            }
        };
        self.cx.requestRedraw();
        self.refreshSearchMarks() catch {};
    }

    fn releaseSearchAnchor(self: *TerminalViewNode) void {
        if (self.search_anchor) |anchor| if (self.activeSurface()) |surface| {
            if (surface.owner.eql(anchor.owner)) surface.releaseAnchorLater(anchor);
        };
        self.search_anchor = null;
    }
    fn cancelServiceSearch(self: *TerminalViewNode) void {
        if (self.service_search_task) |task| {
            task.cancelled.store(true, .release);
            task.release();
            self.service_search_task = null;
            self.service_search_cancelled += 1;
        }
    }
    fn clearServiceSearch(self: *TerminalViewNode) void {
        self.cancelServiceSearch();
        self.releaseSearchAnchor();
        if (self.service_search) |*snapshot| snapshot.deinit(std.heap.page_allocator);
        self.service_search = null;
        self.service_search_shape = null;
        self.service_search_last_full_ms = null;
        self.search_locate_pending = false;
    }
    fn serviceSearchSnapshot(self: *TerminalViewNode, surface: *TerminalSurface) !terminal_service.SearchSnapshot {
        if (self.service_search_task) |task| {
            if (!task.done.load(.acquire)) {
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                return error.WorkerBusy;
            }
            self.service_search_task = null;
            defer task.release();
            if (task.cancelled.load(.acquire)) return error.Cancelled;
            var result = task.take() orelse return task.failure orelse error.SearchUnavailable;
            const displayed = surface.snapshot orelse {
                result.document.deinit(std.heap.page_allocator);
                return error.WorkerBusy;
            };
            if (!result.owner.eql(surface.owner) or !result.shape.matches(&displayed.projection)) {
                result.document.deinit(std.heap.page_allocator);
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                return error.StaleProjection;
            }
            return .{ .owner = result.owner, .document = result.document };
        }
        const displayed = surface.snapshot orelse return error.WorkerBusy;
        // Prefer a bounded tail to another full capture. A stale publication
        // retries this tail; it must not flood the CPU queue with full scans.
        if (self.service_search) |*previous| if (self.service_search_shape) |shape| {
            const source = &previous.document;
            if (shape.matches(&displayed.projection) and source.source_version < displayed.projection.version and source.rows.len >= displayed.projection.rows and displayed.projection.scrollback.total_rows >= source.rows.len) {
                var start = source.rows.len - displayed.projection.rows;
                if (start > 0) start -= 1;
                const limit = displayed.projection.rows *| 2 +| 1;
                while (start > 0 and source.rows.len - start <= limit and !std.meta.eql(source.rows[start].id, source.rows[start].logical_id)) start -= 1;
                if (surface.service.searchTail(.{ .start_row = @intCast(start), .max_rows = limit, .version = displayed.projection.version }, std.heap.page_allocator)) |value| {
                    var tail = value;
                    defer tail.deinit(std.heap.page_allocator);
                    if (tail.owner.eql(surface.owner) and tail.document.rows.len > 0 and (start == 0 or std.meta.eql(tail.document.rows[0].id, source.rows[start].id))) {
                        try @import("../vt/search_snapshot.zig").spliceTail(source, std.heap.page_allocator, start, &tail.document);
                        const moved = previous.*;
                        self.service_search = null;
                        return moved;
                    }
                } else |err| switch (err) {
                    error.WorkerBusy, error.StaleProjection => {
                        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                        return error.WorkerBusy;
                    },
                    else => {},
                }
            }
        };
        // Full-history refresh while the source is streaming has a fixed CPU
        // budget. Existing snapshot matches remain visible; native anchors
        // still validate the exact source version before changing selection.
        if (self.service_search != null) if (self.service_search_last_full_ms) |last| {
            if (self.cx.frame_time_ms - last < 200) {
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                return error.WorkerBusy;
            }
        };
        const task = surface.service.beginSearch() catch |err| switch (err) {
            error.SearchAsyncUnavailable => {
                self.service_search_synchronous_scans += 1;
                return surface.service.searchSnapshot(std.heap.page_allocator);
            },
            error.WorkerBusy => {
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                return err;
            },
            else => return err,
        };
        self.service_search_task = task;
        self.service_search_background_scans += 1;
        self.service_search_last_full_ms = self.cx.frame_time_ms;
        if (task.done.load(.acquire)) return self.serviceSearchSnapshot(surface);
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        return error.WorkerBusy;
    }
    fn refreshServiceSearch(self: *TerminalViewNode) !void {
        const surface = self.activeSurface() orelse return;
        const displayed = surface.snapshot orelse return;
        if (!displayed.owner.eql(surface.owner)) return error.StaleOwner;
        if (self.service_search) |*previous| {
            if (previous.owner.eql(surface.owner) and previous.document.source_version == displayed.projection.version) {
                if (self.search_locate_pending) if (self.search.currentIndex()) |index| if (self.search.match(index)) |hit| try self.locateServiceSearch(surface, hit);
                return;
            }
        }
        var next = try self.serviceSearchSnapshot(surface);
        errdefer next.deinit(std.heap.page_allocator);
        if (!next.owner.eql(surface.owner)) return error.StaleOwner;
        var retained = if (self.search_anchor) |anchor| surface.service.resolveAnchor(anchor) catch |err| switch (err) {
            error.WorkerBusy => return err,
            else => null,
        } else null;
        // A tracked anchor can be newer than an immutable async capture.
        // Publish the coherent captured matches without mapping future row
        // coordinates onto it; locate still refuses stale native versions.
        if (retained) |point| if (point.source_version != next.document.source_version) {
            retained = null;
        };
        try self.search.setSource(next.document.text);
        var restored = false;
        if (retained) |point| {
            if (point.source_version == next.document.source_version and point.alternate_screen == next.document.alternate_screen) {
                for (self.search.matches.items, 0..) |hit, index| {
                    const mapped = next.document.point(hit.start) orelse continue;
                    const before = if (hit.start > 0) next.document.spanAt(hit.start - 1) else null;
                    // Selection anchors track the gap after the preceding cell.
                    // Reflow can put that gap at the end of the previous visual
                    // row while the hit begins at column zero of its continuation.
                    const gap_matches = if (before) |cell| cell.end == hit.start and cell.row + 1 == next.document.spanAt(hit.start).?.row and
                        std.meta.eql(next.document.rows[cell.row].logical_id, next.document.rows[cell.row + 1].logical_id) and
                        next.document.rows[cell.row].screen_row == point.row and cell.col + cell.width == point.col else false;
                    if ((mapped.row == point.row and mapped.col == point.col) or gap_matches) {
                        self.search.current = index;
                        restored = true;
                        break;
                    }
                }
            }
        }
        if (self.search_anchor != null and !restored) {
            self.releaseSearchAnchor();
            self.search.current = 0;
        }
        if (self.service_search) |*previous| previous.deinit(std.heap.page_allocator);
        self.service_search = next;
        self.service_search_shape = @import("../vt/search_task.zig").Shape.from(&displayed.projection);
        if (self.search_view) |*view| view.refresh();
        if (next.document.source_version != displayed.projection.version) surface.force_snapshot = true;
        if (self.search_locate_pending) if (self.search.currentIndex()) |index| if (self.search.match(index)) |hit| try self.locateServiceSearch(surface, hit);
    }
    fn locateServiceSearch(self: *TerminalViewNode, surface: *TerminalSurface, hit: terminal_search.Model.Match) !void {
        const snapshot = if (self.service_search) |*value| value else return;
        if (!snapshot.owner.eql(surface.owner)) return error.StaleOwner;
        const point = snapshot.document.point(hit.start) orelse return;
        // createAnchor checks source_version while holding the original
        // service's serialization guard. A stale row index is never reused.
        const anchor = surface.service.createAnchor(point) catch |err| {
            if (err == error.StaleProjection) surface.force_snapshot = true;
            return err;
        };
        surface.service.scroll(.{ .anchor = anchor }) catch |err| {
            surface.releaseAnchorLater(anchor);
            return err;
        };
        self.releaseSearchAnchor();
        self.search_anchor = anchor;
        self.search_locate_pending = false;
        surface.force_snapshot = true;
    }

    fn refreshSearchMarks(self: *TerminalViewNode) !void {
        for (self.search_marks.items) |mark| {
            mark.setDisplay(.none);
            self.cx.setNodeExternalClipRect(mark.id, null);
        }
        if (!self.search_open or self.search.query.items.len == 0) return;
        if (self.history_surface) |surface| return self.refreshServiceSearchMarks(surface);
        if (self.history_reading_top != null) return self.refreshReadingSearchMarks();
        if (self.history.current()) |entry| {
            if (entry.search) |document| return self.refreshHistorySearchMarks(&document);
        }
        if (self.terminal_surface) |surface| return self.refreshServiceSearchMarks(surface);
        if (self.history.selected == null) if (self.legacy_document) |doc| if (doc.composed() and !doc.alternate) if (doc.cached) |*captured| {
            const previous = self.history_search_top;
            self.history_search_top = @intCast(doc.top);
            defer self.history_search_top = previous;
            return self.refreshHistorySearchMarks(captured);
        };
        const offset = if (self.worker) |worker| worker.searchViewportOffset() else 0;
        const root_rect = self.root.globalRect();
        var used: usize = 0;
        for (self.search.matches.items, 0..) |hit, index| {
            const source_start = if (self.history.current() != null) self.history_legacy_start else 0;
            if (hit.start < source_start) continue;
            if (self.history.current()) |entry| {
                const source_end = source_start + text_frame.decode(entry.wire).?.text.len;
                if (hit.end > source_end) continue;
            }
            const absolute_row = std.mem.count(u8, self.search.source.items[source_start..hit.start], "\n");
            if (absolute_row < offset or absolute_row >= offset + self.frame_rows) continue;
            const line_begin = if (std.mem.lastIndexOfScalar(u8, self.search.source.items[0..hit.start], '\n')) |at| at + 1 else 0;
            const prefix = self.search.source.items[line_begin..hit.start];
            const col = displayCellWidth(prefix);
            const width = displayCellWidth(self.search.source.items[hit.start..hit.end]);
            var mark: *ui.Node = undefined;
            if (used < self.search_marks.items.len) {
                mark = self.search_marks.items[used];
            } else {
                mark = try ui.box(self.cx, .{ .position = .absolute, .direction = .row, .align_items = .center, .z_index = 8, .border = .{ .width = 0, .color = design.color.accent, .radius = 3 } }, .{});
                (try mark.style.ensureExtFallible(self.cx.allocator)).hit_behavior = .pass_through;
                try mark.appendChild(self.cx.allocator, try ui.text(self.cx, "", .{ .use_monospace_font = true, .font_size = self.terminal_font_size, .line_height = self.terminal_line_height }));
                try self.root.appendChild(self.cx.allocator, mark);
                try self.search_marks.append(self.cx.allocator, mark);
            }
            const current = index == self.search.current;
            (try mark.style.ensureExtFallible(self.cx.allocator)).inset = .{ .left = .{ .px = self.metrics.origin_x - root_rect.x + @as(f32, @floatFromInt(col)) * self.cell_width }, .top = .{ .px = self.metrics.origin_y - root_rect.y + @as(f32, @floatFromInt(absolute_row - offset)) * self.cell_height } };
            mark.style.width = .{ .px = @as(f32, @floatFromInt(width)) * self.cell_width };
            mark.style.height = .{ .px = self.cell_height };
            mark.setBackground(if (current) app_theme.states().search_current else app_theme.states().search_match);
            const text = mark.children.items[0];
            try text.setTextContent(self.cx.allocator, self.search.source.items[hit.start..hit.end]);
            if (text.getText()) |old| {
                var properties = old;
                properties.color = if (current) app_theme.states().search_current_ink else app_theme.states().search_match_ink;
                properties.font_size = self.terminal_font_size;
                self.text_rendering.apply(&properties, mark.getBackground());
                text.setText(properties);
            }
            mark.setDisplay(.flex);
            mark.markLayoutDirty();
            used += 1;
        }
    }

    fn locateHistorySearch(self: *TerminalViewNode, hit: terminal_search.Model.Match) !void {
        const entry = self.history.current() orelse return;
        const document = entry.search orelse return;
        const span = document.spanAt(hit.start) orelse return;
        try self.renderHistoryDocumentRow(span.row);
    }
    fn renderHistoryDocumentRow(self: *TerminalViewNode, top: u32) !void {
        const entry = self.history.current() orelse return;
        const document = entry.search orelse return;
        const original = text_frame.decode(entry.wire) orelse return error.InvalidFrame;
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(self.cx.allocator);
        var styles: std.ArrayList(text_frame.WireSpan) = .empty;
        defer styles.deinit(self.cx.allocator);
        const display_rows: u16 = @intFromFloat(@min(@as(f32, max_grid_rows), @ceil(self.historyViewportHeight() / @max(1, self.cell_height)) + 1));
        const end = @min(document.rows.len, @as(usize, top) + display_rows);
        var cell_index: usize = 0;
        while (cell_index < document.spans.len and document.spans[cell_index].row < top) : (cell_index += 1) {}
        for (document.rows[top..end], 0..) |_, index| {
            if (index > 0) try output.append(self.cx.allocator, '\n');
            var column: u16 = 0;
            while (cell_index < document.spans.len and document.spans[cell_index].row == top + index) : (cell_index += 1) {
                const cell = document.spans[cell_index];
                if (cell.col > column) try output.appendNTimes(self.cx.allocator, ' ', cell.col - column);
                const offset = output.items.len;
                try output.appendSlice(self.cx.allocator, document.text[cell.start..cell.end]);
                column = cell.col + cell.width;
                const resolved = @import("history_colors.zig").resolve(cell, document.rows[top + index].application_kind, self.terminal_theme, entry.reverse_colors);
                if (resolved.color == 0 and resolved.bg == 0 and resolved.flags == 0) continue;
                const style: text_frame.WireSpan = .{ .start = @intCast(offset), .end = @intCast(output.items.len), .color = resolved.color, .bg = resolved.bg, .flags = resolved.flags };
                if (styles.items.len > 0) {
                    const previous = &styles.items[styles.items.len - 1];
                    if (previous.end == style.start and previous.color == style.color and previous.bg == style.bg and previous.flags == style.flags) {
                        previous.end = style.end;
                        continue;
                    }
                }
                if (styles.items.len == std.math.maxInt(u16)) return error.SearchTooLarge;
                try styles.append(self.cx.allocator, style);
            }
        }
        self.history_search_wire.clearRetainingCapacity();
        const style_bytes = styles.items.len * text_frame.span_wire_bytes;
        try self.history_search_wire.resize(self.cx.allocator, text_frame.header_bytes + style_bytes + output.items.len);
        text_frame.encodeHeader(self.history_search_wire.items[0..text_frame.header_bytes], .{ .visible = false }, original.cols, display_rows, styles.items.len, output.items.len);
        for (styles.items, 0..) |style, index| {
            const at = text_frame.header_bytes + index * text_frame.span_wire_bytes;
            const bytes = self.history_search_wire.items[at..][0..text_frame.span_wire_bytes];
            std.mem.writeInt(u32, bytes[0..4], style.start, .little);
            std.mem.writeInt(u32, bytes[4..8], style.end, .little);
            std.mem.writeInt(u32, bytes[8..12], style.color, .little);
            std.mem.writeInt(u32, bytes[12..16], style.bg, .little);
            std.mem.writeInt(u32, bytes[16..20], style.flags, .little);
        }
        @memcpy(self.history_search_wire.items[text_frame.header_bytes + style_bytes ..], output.items);
        self.history_search_top = top;
        self.selection.clear();
        self.history_display_skip = 0;
        _ = try self.renderFrameContent(self.cx, text_frame.decode(self.history_search_wire.items).?);
    }

    fn refreshReadingSearchMarks(self: *TerminalViewNode) !void {
        const reading = self.history_reading orelse return;
        const top = self.history_reading_top orelse return;
        const root = self.root.globalRect();
        var used: usize = 0;
        const end = @min(reading.anchors.items.len, top + self.frame_rows);
        for (reading.anchors.items[top..end], 0..) |anchor, row_index| {
            for (self.search.matches.items, 0..) |hit, index| {
                const from = @max(hit.start, anchor.start);
                const to = @min(hit.end, anchor.end);
                if (to <= from) continue;
                var col = displayCellWidth(reading.text.items[anchor.start..from]);
                var width = displayCellWidth(reading.text.items[from..to]);
                if (anchor.has_document) {
                    const document = self.history.frames.items[anchor.frame_index].search.?;
                    const source = document.rows[anchor.row];
                    const first = document.spanAt(source.start + from - anchor.start) orelse continue;
                    const last = document.spanAt(source.start + to - anchor.start - 1) orelse continue;
                    col = first.col;
                    width = last.col + last.width - first.col;
                }
                const mark = if (used < self.search_marks.items.len) self.search_marks.items[used] else block: {
                    const node = try ui.box(self.cx, .{ .position = .absolute, .z_index = 8, .hit_behavior = .pass_through }, .{});
                    try node.appendChild(self.cx.allocator, try ui.text(self.cx, "", .{ .use_monospace_font = true }));
                    try self.root.appendChild(self.cx.allocator, node);
                    try self.search_marks.append(self.cx.allocator, node);
                    break :block node;
                };
                const current = index == self.search.current;
                @import("builtin_records_styles.zig").place(self.cx, mark, self.metrics.origin_x - root.x + self.row_layouts[row_index].shift_x + @as(f32, @floatFromInt(col)) * self.cell_width, self.metrics.origin_y - root.y + self.presentationRowY(row_index), @as(f32, @floatFromInt(width)) * self.cell_width, self.cell_height);
                mark.setBackground(if (current) app_theme.states().search_current else app_theme.states().search_match);
                const label = mark.children.items[0];
                try label.setTextContent(self.cx.allocator, reading.text.items[from..to]);
                var props = label.getText().?;
                props.color = if (current) app_theme.states().search_current_ink else app_theme.states().search_match_ink;
                props.font_size = self.terminal_font_size;
                props.font_family = self.terminal_font_family_id;
                props.use_monospace_font = self.terminal_font_family_id == 0;
                props.monospace_char_width = self.cell_width;
                props.line_height = self.cell_height / self.terminal_font_size;
                self.text_rendering.apply(&props, mark.getBackground());
                label.setText(props);
                @import("builtin_records_styles.zig").place(self.cx, label, 0, 0, @as(f32, @floatFromInt(width)) * self.cell_width, self.cell_height);
                mark.setDisplay(.flex);
                used += 1;
            }
        }
    }

    fn refreshHistorySearchMarks(self: *TerminalViewNode, document: *const @import("../vt/search_snapshot.zig").Document) !void {
        const top = self.history_search_top orelse return;
        const root_rect = self.root.globalRect();
        var used: usize = 0;
        for (self.search.matches.items, 0..) |hit, index| {
            var source_start: usize = hit.start;
            var source_end: usize = hit.end;
            if (self.history_reading) |reading| {
                const anchor = for (reading.anchors.items) |candidate| {
                    if (hit.start >= candidate.start and hit.start < candidate.end) break candidate;
                } else continue;
                if (anchor.frame_index != self.history.selected.? or !anchor.has_document) continue;
                const source_row = document.rows[anchor.row];
                source_start = source_row.start + hit.start - anchor.start;
                source_end = @min(document.text.len, source_start + hit.end - hit.start);
            }
            const first = document.spanAt(source_start) orelse continue;
            const last = document.spanAt(source_end -| 1) orelse continue;
            var row_index = first.row;
            while (row_index <= last.row) : (row_index += 1) {
                if (row_index < top or row_index >= top + self.frame_rows) continue;
                const row = document.rows[row_index];
                const start = document.spanAt(@max(source_start, row.start)) orelse continue;
                const end = document.spanAt(@min(source_end, row.end) -| 1) orelse continue;
                if (start.row != row_index or end.row != row_index) continue;
                const mark = if (used < self.search_marks.items.len) self.search_marks.items[used] else block: {
                    const node = try ui.box(self.cx, .{ .position = .absolute, .z_index = 8 }, .{});
                    (try node.style.ensureExtFallible(self.cx.allocator)).hit_behavior = .pass_through;
                    try node.appendChild(self.cx.allocator, try ui.text(self.cx, "", .{ .use_monospace_font = true }));
                    try self.root.appendChild(self.cx.allocator, node);
                    try self.search_marks.append(self.cx.allocator, node);
                    break :block node;
                };
                (try mark.style.ensureExtFallible(self.cx.allocator)).inset = .{ .left = .{ .px = self.metrics.origin_x - root_rect.x + self.row_layouts[@min(row_index - top, max_grid_rows - 1)].shift_x + @as(f32, @floatFromInt(start.col)) * self.cell_width }, .top = .{ .px = self.metrics.origin_y - root_rect.y + self.presentationRowY(row_index - top) } };
                mark.style.width = .{ .px = @as(f32, @floatFromInt(end.col + end.width - start.col)) * self.cell_width };
                mark.style.height = .{ .px = self.cell_height };
                mark.setBackground(if (index == self.search.current) app_theme.states().search_current else app_theme.states().search_match);
                const text = mark.children.items[0];
                try text.setTextContent(self.cx.allocator, document.text[start.start..end.end]);
                if (text.getText()) |old| {
                    var props = old;
                    props.color = if (index == self.search.current) app_theme.states().search_current_ink else app_theme.states().search_match_ink;
                    props.font_size = self.terminal_font_size;
                    props.line_height = self.cell_height / self.terminal_font_size;
                    self.text_rendering.apply(&props, mark.getBackground());
                    text.setText(props);
                }
                mark.setDisplay(.flex);
                mark.markLayoutDirty();
                used += 1;
            }
        }
    }

    fn refreshServiceSearchMarks(self: *TerminalViewNode, surface: *TerminalSurface) !void {
        const captured = if (self.service_search) |*value| value else return;
        const displayed = surface.snapshot orelse return;
        if (!captured.owner.eql(surface.owner) or !displayed.owner.eql(captured.owner) or captured.document.source_version != displayed.projection.version) return;
        const document = &captured.document;
        const root = self.root.globalRect();
        const canvas = surface.root.globalRect();
        const origin_x = canvas.x - root.x + surface.contentPadding().left + surface.bodyX();
        const origin_y = canvas.y - root.y + surface.contentPadding().top;
        const clip: [4]f32 = .{ canvas.x, canvas.y + surface.contentPadding().top, canvas.w, @max(0, canvas.h - surface.contentPadding().top - surface.contentPadding().bottom) };
        if (displayed.projection.visible_rows.len == 0 or self.search.matches.items.len == 0 or document.rows.len == 0) return;

        // Precompute visible row -> viewport_y map and visible byte bounds so
        // large scrollback match lists (10k+ hits) binary-search directly into
        // the viewport instead of scanning every match against every row.
        var vis_map = std.AutoHashMapUnmanaged(@import("../vt/snapshot.zig").RowId, usize).empty;
        defer vis_map.deinit(self.cx.allocator);
        try vis_map.ensureTotalCapacity(self.cx.allocator, @intCast(displayed.projection.visible_rows.len));
        for (displayed.projection.visible_rows) |line| {
            vis_map.putAssumeCapacity(line.id, line.viewport_y);
        }
        var min_byte: usize = std.math.maxInt(usize);
        var max_byte: usize = 0;
        var vis_doc_row_min: usize = std.math.maxInt(usize);
        var vis_doc_row_max: usize = 0;
        // Scan document rows near viewport_offset first (common case), fall back if needed.
        const approx_start = @min(document.rows.len, displayed.projection.scrollback.viewport_offset);
        const approx_end = @min(document.rows.len, approx_start + displayed.projection.visible_rows.len + 4);
        var matched_vis: usize = 0;
        for (document.rows[approx_start..approx_end], approx_start..) |row, doc_idx| {
            if (vis_map.contains(row.id)) {
                min_byte = @min(min_byte, row.start);
                max_byte = @max(max_byte, row.end);
                vis_doc_row_min = @min(vis_doc_row_min, doc_idx);
                vis_doc_row_max = @max(vis_doc_row_max, doc_idx);
                matched_vis += 1;
            }
        }
        if (matched_vis < displayed.projection.visible_rows.len) {
            for (document.rows, 0..) |row, doc_idx| {
                if (doc_idx >= approx_start and doc_idx < approx_end) continue;
                if (vis_map.contains(row.id)) {
                    min_byte = @min(min_byte, row.start);
                    max_byte = @max(max_byte, row.end);
                    vis_doc_row_min = @min(vis_doc_row_min, doc_idx);
                    vis_doc_row_max = @max(vis_doc_row_max, doc_idx);
                    matched_vis += 1;
                    if (matched_vis == displayed.projection.visible_rows.len) break;
                }
            }
        }
        if (min_byte >= max_byte) return;

        // Binary search for first match with hit.end > min_byte.
        const matches = self.search.matches.items;
        var lo: usize = 0;
        var hi: usize = matches.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (matches[mid].end <= min_byte) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }

        var used: usize = 0;
        var index: usize = lo;
        while (index < matches.len) : (index += 1) {
            const hit = matches[index];
            if (hit.start >= max_byte) break;
            const first = document.spanAt(hit.start) orelse continue;
            const last = document.spanAt(hit.end - 1) orelse continue;
            var row_index = first.row;
            while (row_index <= last.row) : (row_index += 1) {
                const row = document.rows[row_index];
                const visible = vis_map.get(row.id) orelse continue;
                const start = document.spanAt(@max(hit.start, row.start)) orelse continue;
                const end = document.spanAt(@min(hit.end, row.end) -| 1) orelse continue;
                if (start.row != row_index or end.row != row_index) continue;
                const width = end.col + end.width - start.col;
                if (width == 0) continue;
                const mark = if (used < self.search_marks.items.len) self.search_marks.items[used] else value: {
                    const node = try ui.box(self.cx, .{ .position = .absolute, .direction = .row, .align_items = .center, .z_index = 8, .border = .{ .radius = 3 } }, .{});
                    (try node.style.ensureExtFallible(self.cx.allocator)).hit_behavior = .pass_through;
                    try node.appendChild(self.cx.allocator, try ui.text(self.cx, "", .{ .font_size = self.terminal_font_size, .line_height = self.terminal_line_height, .font_family = self.terminal_font_family_id, .use_monospace_font = self.terminal_font_family_id == 0 }));
                    try self.root.appendChild(self.cx.allocator, node);
                    try self.search_marks.append(self.cx.allocator, node);
                    break :value node;
                };
                (try mark.style.ensureExtFallible(self.cx.allocator)).inset = .{ .left = .{ .px = origin_x + displayed.projection.visible_rows[visible].presentation.shift_x + @as(f32, @floatFromInt(start.col)) * surface.options.cell_width }, .top = .{ .px = origin_y + surface.presentationY(visible) } };
                self.cx.setNodeExternalClipRect(mark.id, clip);
                mark.style.width = .{ .px = @as(f32, @floatFromInt(width)) * surface.options.cell_width };
                mark.style.height = .{ .px = surface.options.row_height };
                mark.setBackground(if (index == self.search.current) app_theme.states().search_current else app_theme.states().search_match);
                const text = mark.children.items[0];
                const slice = document.text[start.start..end.end];
                if (text.getText()) |old| {
                    if (!std.mem.eql(u8, old.content, slice)) try text.setTextContent(self.cx.allocator, slice);
                } else try text.setTextContent(self.cx.allocator, slice);
                if (text.getText()) |old| {
                    var props = old;
                    props.color = if (index == self.search.current) app_theme.states().search_current_ink else app_theme.states().search_match_ink;
                    props.font_family = self.terminal_font_family_id;
                    props.use_monospace_font = self.terminal_font_family_id == 0;
                    props.font_size = self.terminal_font_size;
                    props.line_height = self.terminal_line_height;
                    text.setText(props);
                }
                mark.setDisplay(.flex);
                mark.markLayoutDirty();
                used += 1;
            }
        }
    }

    pub fn searchModel(self: *TerminalViewNode) *terminal_search.Model {
        return &self.search;
    }

    pub fn setRemoteInputContext(self: *TerminalViewNode, input: RemoteInputContext) void {
        self.remote_input_context = input;
        if (input.alternate_screen or !input.prompt_editing) {
            self.cancelLocalCommand();
            self.completion.dismiss();
            self.renderCompletion();
        }
    }

    /// Apply a settings change to an already-mounted terminal without
    /// rebuilding its node tree or stealing focus from the active editor.
    pub fn refreshCompletionState(self: *TerminalViewNode) void {
        self.refreshCompletion();
    }

    pub fn mount(cx: *ui.Cx) !TerminalViewNode {
        const c = app_theme.current();
        const root = try ui.box(cx, .{
            .width = .fill(),
            .height = .fill(),
            .direction = .column,
            .padding = .ZERO,
            .background = ui.Color.TRANSPARENT,
            // Borderless by design: the terminal pane blends into the page.
            // Focus feedback comes from the tab bar highlight, not a frame.
            .border = .{ .width = 0, .color = cx.tokens.tokens.color.border, .radius = 10 },
            .cursor = .text,
        }, .{});
        root.meta.ownership.meta.test_id = "terminal.input";
        // Monospace + explicit advance: terminal column semantics (1 cell =
        // 1 advance) for both the glyphs and the overlay/resize math below.
        // Measuring once via CoreText and pinning monospace_char_width keeps
        // the renderer's fast path and the overlay geometry on one number.
        var cell_width: f32 = fallback_cell_width;
        if (cx.text.shapeText(.{
            .text = "M",
            .font_family = "system",
            .font_size = terminal_font_size_default,
            .font_weight = 400,
            .use_monospace = true,
        })) |run| {
            if (run.total_advance > 0) cell_width = run.total_advance;
        } else |_| {}
        const measured_cell_width = cell_width;
        cell_width = terminal_surface.snapToPhysicalPixel(cell_width, cx.window_scale);
        // Ghostty-style row pool: the content area is a column of fixed-height
        // text nodes, one per VT grid row. Row nodes are created lazily as
        // frames arrive; unchanged rows are skipped entirely on consume.
        const rows_box = try ui.box(cx, .{
            .width = .fill(),
            .height = .fill(),
            .direction = .column,
            .padding = @import("terminal_styles.zig").contentPadding(false),
            .flex_shrink = 1,
            .min_height = 0,
        }, .{});
        try root.appendChild(cx.allocator, rows_box);
        root.behavior.interaction.focusable = true;

        // Passive overlays (cursor block + selection rows). Absolute inside
        // root, pointer-transparent; geometry is reprojected every frame from
        // the output node's world rect and the frame's grid metadata.
        const cursor_overlay = try makeOverlay(cx, cx.tokens.tokens.color.accent, 2);
        try root.appendChild(cx.allocator, cursor_overlay);

        // @ 命令面板：一次性创建的浮动卡片（absolute + z_index，
        // 默认隐藏）；行节点在打开/过滤时于 rows_box 内重建（几十个节点，便宜）。
        const palette_nodes = try makeCatalogueNodes(cx);
        try root.appendChild(cx.allocator, palette_nodes.panel);
        const local_input_node = try ui.text(cx, "", .{
            .font_size = terminal_font_size_default,
            .font_weight = 600,
            .line_height = terminal_line_height_default,
            .color = c.accent_ink,
            .use_monospace_font = true,
            .monospace_char_width = cell_width,
            .font_smoothing = false,
            .font_ligatures = true,
            .linear_correction = true,
            .bg_hint_rgba = c.terminal,
            .wrap = .none,
        });
        local_input_node.meta.ownership.meta.test_id = "terminal.command.input";
        local_input_node.style.position = .absolute;
        const local_ext = try local_input_node.style.ensureExtFallible(cx.allocator);
        local_ext.inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } };
        local_ext.hit_behavior = .pass_through;
        local_ext.z_index = 3;
        local_input_node.setDisplay(.none);
        try root.appendChild(cx.allocator, local_input_node);

        const completion_nodes = try makeCompletionNodes(cx);
        try root.appendChild(cx.allocator, completion_nodes.panel);
        const ghost_node = try ui.text(cx, "", .{ .font_size = terminal_font_size_default, .line_height = terminal_line_height_default, .color = c.fg_3, .use_monospace_font = true, .monospace_char_width = cell_width, .wrap = .none, .font_smoothing = false, .font_ligatures = true, .linear_correction = true, .bg_hint_rgba = c.terminal });
        ghost_node.style.position = .absolute;
        const ghost_ext = try ghost_node.style.ensureExtFallible(cx.allocator);
        ghost_ext.inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } };
        ghost_ext.hit_behavior = .pass_through;
        ghost_ext.z_index = 3;
        ghost_node.setDisplay(.none);
        try root.appendChild(cx.allocator, ghost_node);
        var completer = completion_controller.Controller.init(cx.allocator, true);
        errdefer completer.deinit();
        // Real built-in commands, not the screenshot's example history.
        for ([_][]const u8{ "git status", "git diff", "git log", "git branch", "ls -la", "pwd", "df -h", "du -sh ", "ps aux", "systemctl status ", "journalctl -f", "kubectl get pods", "kubectl get nodes -o wide", "kubectl describe pod ", "docker ps", "docker logs " }) |command| try completer.add(command, .builtin, 1, 0);
        return .{
            .completion = completer,
            .completion_panel = completion_nodes.panel,
            .completion_scope = completion_nodes.scope,
            .completion_scroll = completion_nodes.scroll,
            .ghost_node = ghost_node,
            .root = root,
            .rows_box = rows_box,
            .cx = cx,
            .focus_border_color = cx.tokens.tokens.color.accent,
            .idle_border_color = cx.tokens.tokens.color.border,
            .cell_width = cell_width,
            .measured_cell_width = measured_cell_width,
            .grid_scale = cx.window_scale,
            .cell_height = terminal_surface.snapToPhysicalPixel(terminal_font_size_default * terminal_line_height_default, cx.window_scale),
            .terminal_font_size = terminal_font_size_default,
            .terminal_line_height = terminal_line_height_default,
            .cursor_overlay = cursor_overlay,
            .palette_panel = palette_nodes.panel,
            .palette_scope = palette_nodes.scope,
            .palette_scroll = palette_nodes.scroll,
            .palette_rows_box = palette_nodes.rows_box,
            .palette_header_title = palette_nodes.header_title,
            .palette_count_text = palette_nodes.count_text,
            .palette_example_text = palette_nodes.example_text,
            .local_input_node = local_input_node,
            .search = terminal_search.Model.init(cx.allocator),
            .history = history_replay.Timeline.init(cx.allocator, 16 * 1024 * 1024),
        };
    }

    /// Workspace theme injection: terminal base fg (default text), the idle
    /// border color and the focused border color. Called after mount;
    /// overrides the generic dark-theme tokens that made the pale theme's
    /// terminal text near-invisible and the border a black frame.
    pub fn setThemeColors(self: *TerminalViewNode, base_fg: ui.Color, idle_border: ui.Color, focus_border: ui.Color) void {
        self.refreshOverlayTheme();
        self.idle_border_color = idle_border;
        self.focus_border_color = focus_border;
        self.base_fg = base_fg;
        for (self.row_nodes) |maybe| {
            if (maybe) |node| {
                if (node.getText()) |props| {
                    var next = props;
                    next.color = base_fg;
                    self.text_rendering.apply(&next, self.textBackground());
                    node.setText(next);
                    node.markRenderDirty();
                }
            }
        }
        self.root.setBorderColor(idle_border);
    }

    fn paintPaletteShell(self: *TerminalViewNode, panel: *ui.Node) void {
        const c = app_theme.current();
        panel.setStyleInline(self.cx.allocator, overlay_styles.panelPaint());
        const header = panel.children.items[0];
        const footer = panel.children.items[2];
        if (panel == self.palette_panel) {
            header.setStyleInline(self.cx.allocator, .{ .border_bottom_color = c.border.withAlpha(110) });
            footer.setStyleInline(self.cx.allocator, .{ .border_top_color = c.border.withAlpha(110) });
            _ = header.children.items[0].setTint(c.accent);
            header.children.items[1].setTextColor(c.fg_1);
            if (header.children.items.len > 2) header.children.items[header.children.items.len - 1].setTextColor(c.fg_3);
            for (footer.children.items) |node| node.setTextColor(c.fg_2);
            return;
        }
        header.setStyleInline(self.cx.allocator, .{ .border_bottom_color = c.border });
        footer.setStyleInline(self.cx.allocator, .{ .border_top_color = c.border });
        for (header.children.items) |node| node.setTextColor(c.fg_2);
        for (footer.children.items) |node| node.setTextColor(c.fg_2);
    }

    /// Paint only: preserve node IDs, row matching, scroll, selection, focus,
    /// history drag state and every coordinate used by terminal gestures.
    fn refreshOverlayTheme(self: *TerminalViewNode) void {
        const c = app_theme.current();
        const blur = app_theme.materialParameters().blur;
        if (self.overlay_colors) |old| if (std.meta.eql(old, c) and self.overlay_blur == blur) return;
        self.overlay_blur = blur;
        self.paintPaletteShell(self.palette_panel);
        self.paintPaletteShell(self.completion_panel);
        for (self.palette_rows_box.children.items) |child| {
            // Re-theme category group headers created by catalogueGroupRow().
            if (child.children.items.len == 1 and child.children.items[0].getText() != null) {
                child.children.items[0].setTextColor(c.fg_3);
            }
        }
        for (self.palette_rows.items, 0..) |row, i| {
            const sel = self.palette_rendered.selected_offset == i;
            const hov = self.palette_hovered != null and self.palette_hovered.? == i;
            row.setBackground(overlay_styles.rowStateBackground(sel, hov));
            _ = row.children.items[0].setTint(if (sel) c.accent_ink else c.fg_2);
            row.children.items[1].setTextColor(c.accent_ink);
            if (row.children.items.len >= 4) {
                row.children.items[2].setTextColor(c.fg_3);
                row.children.items[3].setTextColor(c.fg_1);
            } else if (row.children.items.len >= 3) {
                row.children.items[2].setTextColor(c.fg_1);
            }
            if (row.children.items.len >= 5) {
                const badge = row.children.items[4];
                const active = badge.children.items.len >= 2;
                const pill = overlay_styles.statePill(active);
                badge.setBackground(pill.background.?);
                if (active) {
                    badge.children.items[0].setBackground(c.accent);
                    badge.children.items[1].setTextColor(c.accent_ink);
                } else if (badge.children.items.len == 1) {
                    badge.children.items[0].setTextColor(c.fg_2);
                }
            }
        }
        for (self.completion_rows.items, 0..) |row, i| {
            row.setBackground(overlay_styles.rowBackground(self.completion_selected == i));
            const label = row.children.items[0];
            if (label.getText()) |old| {
                var next = old;
                next.color = c.fg_1;
                // getText borrows node-owned spans. Transfer a repainted copy
                // back to the same label, preserving the byte range/weight.
                const spans = self.cx.allocator.dupe(ui.types.TextSpan, next.spans) catch continue;
                for (spans) |*span| {
                    span.color = c.accent_ink;
                }
                next.spans = spans;
                next.spans_owned = true;
                label.setText(next);
                label.markRenderDirty();
            }
            const badge = row.children.items[1];
            const source = self.completion_matches[i].candidate.source;
            badge.setBackground(overlay_styles.badgeBackground(source));
            badge.children.items[0].setTextColor(overlay_styles.badgeForeground(source));
            if (row.children.items.len > 2) row.children.items[2].setTextColor(c.fg_2);
        }
        if (self.history_bar) |bar| bar.setBackground(c.surface_1);
        if (self.history_title_icon) |icon| _ = icon.setTint(c.accent);
        if (self.history_title_text) |text| text.setTextColor(c.fg_2);
        if (self.history_help) |help| help.setTextColor(c.fg_2);
        if (self.history_notice) |notice| notice.setTextColor(c.fg_2);
        if (self.history_rail) |rail| rail.setBackground(c.well);
        if (self.history_fill) |fill| fill.setBackground(c.accent);
        if (self.history_thumb) |thumb| thumb.setBackground(@import("terminal_styles.zig").historyThumbFill());
        self.local_input_node.setTextColor(c.accent_ink);
        self.ghost_node.setTextColor(c.fg_3);
        self.renderCursorOverlay();
        for (self.selection_overlays[0..self.selection_overlay_len]) |node| node.setBackground(c.selection);
        if (self.input_highlight_node) |node| node.setBackground(@import("terminal_styles.zig").inputHighlight(self.cx.tokens));
        if (self.input_highlight_bar) |node| node.setBackground(c.accent.withAlpha(150));
        if (self.search_view) |*view| view.retheme();
        self.overlay_colors = c;
        self.cx.requestRedraw();
    }

    pub fn localCommandState(self: *const TerminalViewNode) local_command_state.State {
        return self.local_state;
    }

    /// Toggle the session-local timestamp gutter from the terminal context menu.
    pub fn toggleTimestampGutter(self: *TerminalViewNode) bool {
        const next = !self.local_state.timestamp_gutter;
        _ = self.local_state.applyTimestamp(next);
        self.cx.requestRedraw();
        return next;
    }

    pub fn toggleBlockSelection(self: *TerminalViewNode) bool {
        const next = !self.local_state.block_selection;
        _ = self.local_state.applyBlockSelection(next);
        self.cx.requestRedraw();
        return next;
    }

    fn shellMessage(self: *TerminalViewNode, state: CommandRecordState, text: []const u8) void {
        if (self.active_command_record) |id| if (self.commandRecordOwner()) |owner| {
            _ = self.finishCommandRecord(owner, id, state, text);
        };
        if (self.terminal_surface == null and self.legacy_document == null) self.showInlineCommandMessage(text);
    }
    fn finishShellAttachment(self: *TerminalViewNode, state: CommandRecordState, text: []const u8) void {
        self.shell_attach_pending = false;
        if (self.shell_attach_record) |id| if (self.shell_attach_owner) |owner| {
            _ = self.finishCommandRecord(owner, id, state, text);
        };
        self.shell_attach_record = null;
        self.shell_attach_owner = null;
        if (self.terminal_surface == null and self.legacy_document == null) self.showInlineCommandMessage(text);
    }
    fn refreshShellAttachment(self: *TerminalViewNode) void {
        if (!self.shell_attach_pending) return;
        const worker = self.worker orelse {
            self.shell_attach_pending = false;
            return;
        };
        const service = worker.terminalService() catch return;
        const snapshot = service.executionSnapshot() catch return;
        if (snapshot.failure) |reason| {
            if (std.mem.eql(u8, reason, "ShellIntegrationPending")) return;
            self.finishShellAttachment(.failure, @import("../ai/step_failure.zig").explanation(reason));
        } else if ((snapshot.input_ready and (snapshot.shell.prompt_ready orelse true))) {
            self.finishShellAttachment(.success, "当前 Shell 已就绪，可继续让 AI 执行命令。进入其他 Shell 后，AI 会尝试连接，也可使用 @shell attach 手动连接。");
        }
    }
    fn applyLocalCommand(self: *TerminalViewNode, command: builtin_commands.Command) bool {
        switch (command) {
            .dots => return true,
            .mark => return true,
            .notify => |action| {
                switch (action) {
                    .disable => {
                        self.notify_threshold_ms = null;
                        self.notify_baseline_command_id = 0;
                    },
                    .enable => |seconds| {
                        self.notify_threshold_ms = @as(u64, seconds orelse 0) * 1000;
                        const cmds = self.recordingHistory().commands.items;
                        self.notify_baseline_command_id = if (cmds.len > 0) cmds[cmds.len - 1].id else 0;
                    },
                }
                return true;
            },
            .shell => |action| {
                const worker = self.worker orelse {
                    self.shellMessage(.failure, "当前会话不支持远程 Shell 接入；请在 SSH 终端中使用 @shell attach。");
                    return true;
                };
                if (action == .attach) {
                    worker.attachCurrentShell() catch |err| {
                        self.shellMessage(.failure, @import("../ai/step_failure.zig").explanation(@errorName(err)));
                        return true;
                    };
                    self.shell_attach_pending = true;
                    self.shell_attach_record = self.active_command_record;
                    self.shell_attach_owner = self.commandRecordOwner();
                    self.shellMessage(.pending, "正在接入当前 Shell…保留当前目录和环境；完成前请暂缓输入。使用 @shell 查看结果。");
                } else {
                    const service = worker.terminalService() catch {
                        self.shellMessage(.failure, "当前会话的终端服务不可用。");
                        return true;
                    };
                    const snapshot = service.executionSnapshot() catch {
                        self.shellMessage(.failure, "Shell 状态正在更新，请稍后使用 @shell 查看。");
                        return true;
                    };
                    var buffer: [384]u8 = undefined;
                    const message = if (snapshot.failure) |reason| @import("../ai/step_failure.zig").explanation(reason) else if (!(snapshot.input_ready and (snapshot.shell.prompt_ready orelse true))) "尚未确认当前 Shell 已准备好接收命令。若已进入 SSH、su、bash 或容器内的 Shell，请确认停在空提示符后执行 @shell attach。" else std.fmt.bufPrint(&buffer, "当前 Shell 已就绪 · {s} · 已接入层级 {d}。进入新层后可用 @shell attach 接入；退出后自动恢复已接入父层。", .{ @tagName(snapshot.shell.kind), snapshot.shell.depth + 1 }) catch "当前 Shell 已就绪";
                    self.shellMessage(if ((snapshot.input_ready and (snapshot.shell.prompt_ready orelse true))) .success else .failure, message);
                }
                return true;
            },
            .log => {
                if (self.history.latest() == null and !self.canCaptureLiveHistory()) {
                    self.command_record_retry = false;
                    return false;
                }
                // Keep this record pending with "已打开会话历史" while replay is
                // active, then finalize it when closeHistory() exits replay.
                if (!self.command_record_retry) {
                    if (self.active_command_record) |id| if (self.commandRecordOwner()) |owner| {
                        _ = self.finishCommandRecord(owner, id, .pending, "已打开会话历史");
                    };
                }
                if (self.terminal_surface) |surface| {
                    if (surface.service.snapshot(self.cx.allocator)) |value| {
                        var captured = value;
                        defer captured.deinit(self.cx.allocator);
                        self.captureHistoryProjection(surface, &captured.projection) catch {};
                    } else |err| switch (err) {
                        error.WorkerBusy, error.StaleProjection, error.SnapshotUnavailable => {
                            self.command_record_retry = true;
                            self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                            return false;
                        },
                        else => {
                            self.command_record_retry = false;
                            return false;
                        },
                    }
                }
                self.command_record_retry = false;
                if (!self.openHistory()) return false;
                self.history_command_record = self.active_command_record;
                self.history_command_owner = self.commandRecordOwner();
                return true;
            },
            .timestamp => |enabled| {
                _ = self.local_state.applyTimestamp(enabled orelse !self.local_state.timestamp_gutter);
                self.refreshLegacyTimestamps();
                return true;
            },
            .sync => return false,
            .theme => |name| {
                if (self.local_state.applyTheme(name) == .invalid_theme) return false;
                // Session themes affect this terminal pane only. Keep the
                // surrounding chrome untouched and reuse the existing row
                // styling path so no alternate UI is introduced.
                const Colors = struct { fg: ui.Color, bg: ui.Color, border: ui.Color };
                const colors: Colors = switch (self.local_state.theme) {
                    .default => .{ .fg = ui.Color.rgb(15, 23, 42), .bg = ui.Color.rgb(247, 253, 249), .border = ui.Color.rgb(207, 229, 216) },
                    .dark_pro => .{ .fg = ui.Color.rgb(226, 232, 240), .bg = ui.Color.rgb(15, 23, 42), .border = ui.Color.rgb(71, 85, 105) },
                    .solarized_dark => .{ .fg = ui.Color.rgb(147, 161, 161), .bg = ui.Color.rgb(0, 43, 54), .border = ui.Color.rgb(88, 110, 117) },
                    .dracula => .{ .fg = ui.Color.rgb(248, 248, 242), .bg = ui.Color.rgb(40, 42, 54), .border = ui.Color.rgb(98, 114, 164) },
                    .catppuccin_mocha => .{ .fg = ui.Color.rgb(205, 214, 244), .bg = ui.Color.rgb(30, 30, 46), .border = ui.Color.rgb(88, 91, 112) },
                };
                self.root.setBackground(colors.bg);
                self.setThemeColors(colors.fg, colors.border, self.focus_border_color);
                return true;
            },
            else => return false,
        }
    }

    pub const CursorStyle = enum { block, bar, underline };

    /// The name is copied before old storage is released; the process-owned
    /// registry id is what Zenit's render pipeline stores on text nodes.
    pub fn setTypographyFamily(self: *TerminalViewNode, size: f32, line_height: f32, weight: u16, family: []const u8, family_id: u16) !void {
        const owned = try self.cx.allocator.dupe(u8, family);
        const previous = self.terminal_font_family;
        self.terminal_font_family = owned;
        self.terminal_font_family_id = family_id;
        self.setTypography(size, line_height, weight);
        if (previous) |old| self.cx.allocator.free(old);
    }

    pub fn setCursorStyle(self: *TerminalViewNode, style: CursorStyle) void {
        self.cursor_style = style;
        self.renderCursorOverlay();
        self.cx.requestRedraw();
    }

    // Selection belongs to the pane, even when a popup owns keyboard focus.
    pub fn setPaneActivity(self: *TerminalViewNode, active: bool, floating: bool) void {
        if (self.pane_active == active and self.pane_floating == floating) return;
        self.pane_active = active;
        self.pane_floating = floating;
        self.refreshInputHighlight();
        self.renderCursorOverlay();
    }

    fn highlightEnabled(self: *const TerminalViewNode) bool {
        return self.input_line_highlight and (self.pane_active or self.pane_floating);
    }

    pub fn setInputLineHighlight(self: *TerminalViewNode, enabled: bool) !void {
        if (enabled and self.input_highlight_node == null) {
            const row = try makeOverlay(self.cx, @import("terminal_styles.zig").inputHighlight(self.cx.tokens), 1);
            errdefer self.cx.destroyDetached(row);
            const bar = try makeOverlay(self.cx, app_theme.current().accent.withAlpha(150), 2);
            errdefer self.cx.destroyDetached(bar);
            try self.root.appendChild(self.cx.allocator, row);
            self.root.appendChild(self.cx.allocator, bar) catch |err| {
                self.cx.detachChild(self.root, row);
                return err;
            };
            self.input_highlight_node = row;
            self.input_highlight_bar = bar;
        }
        self.input_line_highlight = enabled;
        self.refreshInputHighlight();
    }

    fn refreshInputHighlight(self: *TerminalViewNode) void {
        if (self.terminal_surface) |surface| surface.setInputHighlight(self.highlightEnabled());
        self.renderInputLineHighlight();
        self.cx.requestRedraw();
    }

    fn renderInputLineHighlight(self: *TerminalViewNode) void {
        const row = self.input_highlight_node orelse return;
        const bar = self.input_highlight_bar orelse return;
        if (self.terminal_surface != null) {
            row.setDisplay(.none);
            bar.setDisplay(.none);
            return;
        }
        const visible = self.highlightEnabled() and self.has_frame and self.frame_cursor.visible and
            self.frame_cursor.row < self.frame_rows and self.remote_input_context.prompt_editing and
            !self.remote_input_context.alternate_screen and !self.isHistoryOpen();
        row.setDisplay(if (visible) .flex else .none);
        bar.setDisplay(.none);
        if (!visible) return;
        const root = self.root.globalRect();
        const y = self.metrics.origin_y - root.y + self.presentationRowY(self.frame_cursor.row);
        const x = self.metrics.origin_x - root.x;
        for ([_]*ui.Node{ row, bar }, 0..) |node, index| {
            const ext = node.style.ensureExtFallible(self.cx.allocator) catch return;
            ext.inset = .{ .left = .{ .px = x }, .top = .{ .px = y } };
            node.style.width = .{ .px = if (index == 0) @as(f32, @floatFromInt(self.frame_cols)) * self.cell_width else 2 };
            node.style.height = .{ .px = self.cell_height };
            node.markLayoutDirty();
        }
    }

    pub fn setGrouped(self: *TerminalViewNode, grouped: bool) void {
        if (self.terminal_grouped == grouped) return;
        self.terminal_grouped = grouped;
        if (self.terminal_surface) |surface| surface.configure(self.surfaceOptions());
        if (self.history_surface) |surface| {
            surface.configure(self.surfaceOptions());
            _ = self.refreshHistorySurface();
        } else if (self.terminal_surface == null or self.history.selected != null) {
            self.rows_box.style.padding.top = self.historyContentPadding().top;
            self.rows_box.style.padding.bottom = self.historyContentPadding().bottom;
            self.rows_box.style.padding.left = self.legacyGutterWidth() + self.historyContentPadding().left;
            self.rows_box.style.padding.right = self.historyContentPadding().right;
        }
        self.cx.requestRedraw();
    }

    pub fn setTimestampGutter(self: *TerminalViewNode, enabled: bool) void {
        if (self.local_state.applyTimestamp(enabled) == .unchanged) return;
        if (self.history_surface) |surface| {
            surface.configure(self.surfaceOptions());
            _ = self.refreshHistorySurface();
        } else if (self.history.selected != null) {
            // Replay uses retained row nodes rather than the live surface.
            // Repaint at the same reading position to update both gutter and body.
            self.renderHistoryReading() catch {};
        } else self.refreshLegacyTimestamps();
        self.cx.requestRedraw();
    }

    pub fn setTextRendering(self: *TerminalViewNode, setting: @import("../config/config.zig").Ui) void {
        const rendering = terminal_surface.TextRendering.fromSettings(setting);
        if (std.meta.eql(self.text_rendering, rendering)) return;
        self.text_rendering = rendering;
        const input_nodes = [_]?*ui.Node{ self.ghost_node, self.local_input_node };
        for ([_][]const ?*ui.Node{ &self.row_nodes, &self.timestamp_nodes, &input_nodes }) |nodes| {
            for (nodes) |maybe| {
                const node = maybe orelse continue;
                var props = node.getText() orelse continue;
                rendering.apply(&props, self.textBackground());
                node.setText(props);
            }
        }
        if (self.terminal_surface) |surface| surface.configure(self.surfaceOptions());
        if (self.history_surface) |surface| {
            surface.configure(self.surfaceOptions());
            _ = self.refreshHistorySurface();
        }
        self.cx.requestRedraw();
    }

    pub fn setLetterSpacing(self: *TerminalViewNode, spacing: f32) void {
        if (self.letter_spacing == spacing) return;
        self.letter_spacing = spacing;
        self.refreshGridScale();
    }

    fn refreshGridScale(self: *TerminalViewNode) void {
        self.grid_scale = self.cx.window_scale;
        self.cell_width = terminal_surface.snapToPhysicalPixel(@import("../config/appearance_font.zig").cellAdvance(self.measured_cell_width, self.letter_spacing), self.grid_scale);
        self.cell_height = terminal_surface.snapToPhysicalPixel(self.terminal_font_size * self.terminal_line_height, self.grid_scale);
        self.applyGridTypography();
    }

    pub fn setFontVerticalMetrics(self: *TerminalViewNode, ascent: f32, descent: f32) void {
        if (self.measured_ascent == ascent and self.measured_descent == descent) return;
        self.measured_ascent = ascent;
        self.measured_descent = descent;
        self.applyGridTypography();
        if (self.terminal_surface) |surface| surface.configure(self.surfaceOptions());
        if (self.history_surface) |surface| {
            surface.configure(self.surfaceOptions());
            _ = self.refreshHistorySurface();
        }
    }

    pub fn setTypography(self: *TerminalViewNode, size: f32, line_height: f32, weight: u16) void {
        self.terminal_font_size = size;
        self.terminal_font_weight = weight;
        self.terminal_line_height = line_height;
        self.measured_ascent = 0;
        self.measured_descent = 0;
        if (self.cx.text.shapeText(.{ .text = "M", .font_family = self.terminal_font_family orelse "system", .font_family_id = self.terminal_font_family_id, .font_size = size, .font_weight = weight, .use_monospace = self.terminal_font_family_id == 0 })) |run| {
            if (run.total_advance > 0) self.measured_cell_width = run.total_advance;
            if (run.metrics.ascent > 0) {
                self.measured_ascent = run.metrics.ascent;
                self.measured_descent = run.metrics.descent;
            }
        } else |_| {}
        self.refreshGridScale();
    }

    fn applyGridTypography(self: *TerminalViewNode) void {
        const size = self.terminal_font_size;
        const weight = self.terminal_font_weight;
        const line_height = self.cell_height / size;
        const baseline_ratio = terminal_surface.computeBaselineRatio(self.cell_height, self.measured_ascent, self.measured_descent, self.grid_scale);
        for (self.row_nodes) |maybe| if (maybe) |node| {
            var props = node.getText() orelse continue;
            props.font_size = size;
            props.font_family = self.terminal_font_family_id;
            // An explicit prepared family must use its registry face. The
            // semantic mono flag would override it with the global mono slot.
            props.use_monospace_font = self.terminal_font_family_id == 0;
            if (props.spans.len > 0) {
                const adjusted = self.cx.allocator.dupe(ui.types.TextSpan, props.spans) catch continue;
                for (adjusted) |*span| if (span.font_weight != null) {
                    span.font_weight = boldWeight(weight);
                };
                if (props.spans_owned) self.cx.allocator.free(props.spans);
                props.spans = adjusted;
                props.spans_owned = true;
            }
            props.font_weight = weight;
            props.line_height = line_height;
            props.baseline_ratio = baseline_ratio;
            props.monospace_char_width = self.cell_width;
            node.setText(props);
            node.style.height = .{ .px = self.cell_height };
            node.markLayoutDirty();
        };
        for ([_]*ui.Node{ self.ghost_node, self.local_input_node }) |node| {
            if (node.getText()) |old| {
                var props = old;
                props.font_family = self.terminal_font_family_id;
                props.use_monospace_font = self.terminal_font_family_id == 0;
                props.font_size = size;
                props.font_weight = weight;
                props.line_height = line_height;
                props.baseline_ratio = baseline_ratio;
                props.monospace_char_width = self.cell_width;
                node.setText(props);
                node.markLayoutDirty();
            }
        }
        if (self.history_surface) |surface| {
            surface.configure(self.surfaceOptions());
            _ = self.refreshHistorySurface();
        }
        self.root.markLayoutDirty();
        self.cx.requestRedraw();
    }

    /// Creates (or returns the existing) text node for one grid row.
    /// Fixed height = one cell row, monospace, single line, no wrap.
    fn ensureRowNode(self: *TerminalViewNode, cx: *ui.Cx, row: usize) !*ui.Node {
        if (row >= max_grid_rows) return error.RowOutOfBounds;
        if (self.row_nodes[row]) |node| return node;
        const node = try ui.text(cx, "", .{
            .font_size = self.terminal_font_size,
            .font_weight = self.terminal_font_weight,
            .font_family = self.terminal_font_family_id,
            .use_monospace_font = self.terminal_font_family_id == 0,
            .line_height = self.cell_height / self.terminal_font_size,
            .baseline_ratio = terminal_surface.computeBaselineRatio(self.cell_height, self.measured_ascent, self.measured_descent, self.grid_scale),
            .font_smoothing = self.text_rendering.font_smoothing,
            .linear_correction = self.text_rendering.linear_correction,
            .font_ligatures = self.text_rendering.font_ligatures,
            .bg_hint_rgba = self.textBackground(),
            .color = self.base_fg,
            .wrap = .none,
            .monospace_char_width = self.cell_width,
        });
        node.style.width = .fill();
        node.style.height = .{ .px = self.cell_height };
        node.style.flex_shrink = 0;
        try self.rows_box.appendChild(cx.allocator, node);
        self.row_nodes[row] = node;
        return node;
    }

    fn makeOverlay(cx: *ui.Cx, background: ui.Color, z_index: i16) !*ui.Node {
        const node = try ui.box(cx, .{
            .position = .absolute,
            .width = .{ .px = 0 },
            .height = .{ .px = 0 },
            .background = background,
        }, .{});
        const ext = try node.style.ensureExtFallible(cx.allocator);
        ext.inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } };
        ext.hit_behavior = .pass_through;
        ext.z_index = z_index;
        node.setDisplay(.none);
        return node;
    }

    const CommandPaletteNodes = struct {
        panel: *ui.Node,
        rows_box: *ui.Node,
        scope: *ui.Scope,
        scroll: ui.widgets.ScrollAreaResult,
        header_title: *ui.Node,
        count_text: *ui.Node,
        example_text: *ui.Node,
    };

    fn makeCatalogueNodes(cx: *ui.Cx) !CommandPaletteNodes {
        const c = app_theme.current();
        const panel = try ui.box(cx, overlay_styles.cataloguePanel(), .{});
        @import("floating_input.zig").protect(cx, panel);
        panel.meta.ownership.meta.test_id = "terminal.commands";
        panel.setDisplay(.none);
        const header = try ui.box(cx, overlay_styles.catalogueHeader(), .{});
        try header.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.command, c.accent, .{ .width = .{ .px = 15 }, .height = .{ .px = 15 }, .flex_shrink = 0 }));
        const title = try ui.text(cx, "内置指令", overlay_styles.catalogueTitle());
        title.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .height = .{ .px = 18 }, .min_width = 0 });
        try header.appendChild(cx.allocator, title);
        const subtitle = try ui.text(cx, "本地执行 · 不发送远端", overlay_styles.catalogueSubtitle());
        subtitle.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
        try header.appendChild(cx.allocator, subtitle);
        try panel.appendChild(cx.allocator, header);
        const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
        errdefer scope.dispose();
        const scroll = try ui.widgets.ScrollArea(.{ .height = overlay_styles.catalogue_viewport_height, .direction = .vertical }).mount(scope, cx);
        @import("ai_card_scroll.zig").containVertical(scroll);
        scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .flex_shrink = 0, .min_width = 0, .min_height = 0, .overflow_hidden = true, .composited_group = true });
        scroll.container.meta.ownership.meta.test_id = "terminal.commands.rows";
        scroll.content.setStyleInline(cx.allocator, overlay_styles.catalogueRows());
        scroll.content.setStyleInline(cx.allocator, .{ .will_change_transform = false });
        try panel.appendChild(cx.allocator, scroll.container);
        const footer = try ui.box(cx, overlay_styles.catalogueFooter(), .{});
        const count = try ui.text(cx, "", overlay_styles.catalogueCount());
        count.setStyleInline(cx.allocator, .{ .flex_shrink = 0, .overflow = .visible });
        try footer.appendChild(cx.allocator, count);
        const example = try ui.text(cx, "", overlay_styles.catalogueSignature());
        example.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0, .flex_shrink = 1 });
        try footer.appendChild(cx.allocator, example);
        const keys = try ui.text(cx, "↑↓ · → · ↵ · Esc", overlay_styles.catalogueHint());
        keys.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
        try footer.appendChild(cx.allocator, keys);
        try panel.appendChild(cx.allocator, footer);
        return .{ .panel = panel, .rows_box = scroll.content, .header_title = title, .count_text = count, .example_text = example, .scope = scope, .scroll = scroll };
    }

    /// @ 命令面板卡片：标题行 + 行容器 + 底部提示行。mount 时一次性创建；
    /// 默认隐藏，打开时由 placeOverlay/hideOverlay 按光标行锚定显示。
    fn makeCommandPaletteNodes(cx: *ui.Cx) !CommandPaletteNodes {
        const c = app_theme.current();
        const panel = try ui.box(cx, .{
            .position = .absolute,
            .width = .{ .px = palette_width },
            .direction = .column,
            .background = c.overlay,
            .border = .{ .width = 0, .color = c.border, .radius = 12 },
            .shadow = .{ .color = c.shadow, .blur = 28, .offset_x = 0, .offset_y = 10 },
            .overflow = .hidden,
        }, .{});
        const ext = try panel.style.ensureExtFallible(cx.allocator);
        ext.inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } };
        ext.z_index = palette_z_index;
        @import("floating_input.zig").protect(cx, panel);
        panel.setDisplay(.none);

        // 标题行：“内置指令” + 触发规则说明（浅灰小字）。
        const header = try ui.box(cx, .{
            .height = .{ .px = palette_header_height },
            .direction = .row,
            .align_items = .center,
            .gap = 8,
            .padding = .{ .left = 14, .right = 14, .top = 0, .bottom = 0 },
            .border_bottom_width = 0,
            .border_bottom_color = c.border,
        }, .{});
        try header.appendChild(cx.allocator, try ui.text(cx, "内置指令", .{
            .font_size = 10.5,
            .font_weight = 600,
            .color = c.fg_2,
        }));
        try header.appendChild(cx.allocator, try ui.text(cx, "行首 @ 或 ⌘⇧P 打开 · 不发送远端", .{
            .font_size = 10.5,
            .color = c.fg_2,
        }));
        try panel.appendChild(cx.allocator, header);

        // 命令行容器：行节点每次打开/过滤时整体重建（文本是静态串，零拷贝）。
        const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
        errdefer scope.dispose();
        const scroll = try ui.widgets.ScrollArea(.{ .height = palette_row_height * command_palette.max_visible_rows, .direction = .vertical }).mount(scope, cx);
        const rows_box = scroll.content;
        try panel.appendChild(cx.allocator, scroll.container);

        // 底部提示行：共 N 条匹配（左）+ 键位说明（右）。
        const hint = try ui.box(cx, .{
            .height = .{ .px = palette_hint_height },
            .direction = .row,
            .align_items = .center,
            .gap = 12,
            .padding = .{ .left = 14, .right = 14, .top = 0, .bottom = 0 },
            .border_top_width = 0,
            .border_top_color = c.border,
        }, .{});
        const count_text = try ui.text(cx, "", .{ .font_size = 10, .color = c.fg_2 });
        try hint.appendChild(cx.allocator, count_text);
        try hint.appendChild(cx.allocator, try ui.spacer(cx));
        try hint.appendChild(cx.allocator, try ui.text(cx, "↑↓ 选择 · → 采纳 · ↵ 执行 · @@ 转义 @", .{
            .font_size = 10,
            .color = c.fg_2,
        }));
        try panel.appendChild(cx.allocator, hint);

        return .{ .panel = panel, .rows_box = rows_box, .header_title = header.children.items[0], .count_text = count_text, .example_text = count_text, .scope = scope, .scroll = scroll };
    }

    /// 面板单行：矢量图标 + 等宽命令名 + 参数签名 + 说明（带命中高亮）+ 可选右侧实时状态胶囊。
    fn makePaletteRow(cx: *ui.Cx, entry: builtin_commands.Entry, query: []const u8, status_label: ?[]const u8, compact: bool, selected: bool, hovered: bool) !*ui.Node {
        const c = app_theme.current();
        const row = try ui.box(cx, overlay_styles.catalogueRow(selected, hovered), .{});
        row.meta.ownership.meta.test_id = entry.name;
        try row.appendChild(cx.allocator, try ui.iconTint(cx, catalogueIcon(entry.name), if (selected) c.accent_ink else c.fg_2, overlay_styles.catalogueIcon()));
        const name = try ui.text(cx, entry.name, overlay_styles.catalogueName());
        name.setStyleInline(cx.allocator, .{ .width = .{ .px = 64 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
        try row.appendChild(cx.allocator, name);
        if (!compact) {
            const sig = try ui.text(cx, entry.signature, overlay_styles.catalogueSignature());
            sig.setStyleInline(cx.allocator, .{ .width = .{ .px = 92 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
            try row.appendChild(cx.allocator, sig);
        }
        const desc_text = entry.paletteDescription();
        const description = try ui.text(cx, desc_text, overlay_styles.catalogueDescription());
        if (command_palette.findHighlightRange(desc_text, query)) |hit| {
            if (description.getText()) |old| {
                var props = old;
                const spans = try cx.allocator.alloc(ui.types.TextSpan, 1);
                spans[0] = .{ .start = @intCast(hit.start), .end = @intCast(hit.end), .color = c.accent_ink, .font_weight = 650 };
                props.spans = spans;
                props.spans_owned = true;
                description.setText(props);
            }
        }
        description.setStyleInline(cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .height = .{ .px = 18 }, .min_width = 0 });
        try row.appendChild(cx.allocator, description);
        if (!compact) if (status_label) |label| if (label.len > 0) {
            const active = std.mem.startsWith(u8, label, "● ");
            const text = if (active) label[4..] else label;
            const badge = try ui.box(cx, overlay_styles.statePill(active), .{});
            if (active) try badge.appendChild(cx.allocator, try ui.box(cx, overlay_styles.statePillDot(), .{}));
            try badge.appendChild(cx.allocator, try ui.text(cx, text, overlay_styles.statePillText(active)));
            try row.appendChild(cx.allocator, badge);
        };
        return row;
    }

    fn catalogueIcon(name: []const u8) ui.SvgAsset {
        return command_icons.forCommand(name);
    }

    /// Refreshes the status-bar grid label from the latest frame geometry.
    /// Dirty-checked: unchanged frames skip the setText + render-dirty path.
    pub fn updateGridStatus(self: *TerminalViewNode) void {
        const node = self.grid_status_node orelse return;
        const grid_rows = if (!self.isHistoryOpen() and self.legacy_document != null and self.legacy_document.?.composed()) self.legacy_document.?.height else self.frame_rows;
        if (self.grid_label_shown and
            self.grid_label_cols == self.frame_cols and
            self.grid_label_rows == grid_rows) return;
        if (!self.has_frame) return;
        self.grid_label_cols = self.frame_cols;
        self.grid_label_rows = grid_rows;
        self.grid_label_shown = true;
        var buffer: [16]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{d}×{d}", .{ self.frame_cols, grid_rows }) catch return;
        node.setTextContent(self.cx.allocator, writer.buffered()) catch return;
        node.markRenderDirty();
    }

    fn makeCompletionNodes(cx: *ui.Cx) !CommandPaletteNodes {
        const nodes = try makeCommandPaletteNodes(cx);
        nodes.panel.meta.ownership.meta.test_id = "terminal.completion";
        // Completion rows are virtualized/rebuilt by the controller. Keep the
        // scroll state's content height under our control instead of letting
        // the layout pass replace it with the currently visible child rect.
        nodes.scroll.state.external_content_height = true;
        nodes.panel.style.width = .{ .px = 520 };
        nodes.scroll.content.style.direction = .column;

        // Reuse the scrolling shell, replace @-specific header/footer content.
        const header = nodes.panel.children.items[0];
        while (header.children.items.len > 0) {
            const child = header.children.items[0];
            header.removeChild(child);
            cx.destroyDetached(child);
        }
        try header.appendChild(cx.allocator, try ui.text(cx, "历史命令 · 可在设置关闭", .{ .font_size = 10.5, .color = app_theme.current().fg_2, .wrap = .none }));
        header.style.height = .{ .px = 32 };
        header.style.flex_shrink = 0;
        const footer = nodes.panel.children.items[2];
        while (footer.children.items.len > 0) {
            const child = footer.children.items[0];
            footer.removeChild(child);
            cx.destroyDetached(child);
        }
        try footer.appendChild(cx.allocator, try ui.text(cx, "↑↓ 选择    → 采纳到行    ↵ 提交原输入", .{ .font_size = 10, .color = app_theme.current().fg_2, .wrap = .none }));
        footer.style.height = .{ .px = 32 };
        footer.style.flex_shrink = 0;
        return nodes;
    }

    fn currentHistoryEdit(self: *const TerminalViewNode) ?terminal_service.trusted_edit.Snapshot {
        const edit = self.trusted_snapshot orelse return null;
        if (self.history_hook_busy) return null;
        if (self.history_edit_barrier) |barrier| {
            if (edit.token == barrier.token and edit.revision == barrier.revision) return null;
        }
        if (!self.line.unknown and self.observed_input_anchor != null and self.line.content.items.len != 0 and
            !std.mem.eql(u8, edit.buffer, self.line.content.items))
        {
            // An older prompt may publish one more *different* revision after
            // local typing. Never let it override a confirmed current draft.
            const surface = self.terminal_surface orelse return null;
            const projection = (surface.snapshot orelse return null).projection;
            if (completion_input.anchoredAtCursor(projection, self.observed_input_anchor.?, self.line.content.items)) return null;
            if (!completion_input.atCursor(projection, edit.buffer)) return null;
        }
        return edit;
    }

    fn completionAllowed(self: *TerminalViewNode) bool {
        if (!self.completion_enabled or !self.inputAssistContextAllowed()) return false;
        const surface = self.terminal_surface.?;
        const projection = surface.snapshot.?.projection;
        if (projection.modes.keyboard_disabled or projection.modes.mouse_tracking != .none or surface.control_grant != null) return false;
        if (self.trusted_snapshot) |snapshot| {
            if (!snapshot.owner.eql(surface.owner) or !snapshot.editable()) return false;
        }
        if (self.currentHistoryEdit() != null) return true;
        const start = self.observed_input_anchor orelse return false;
        const text = self.line.content.items;
        return !self.line.unknown and completion_input.observable(projection) and
            completion_input.anchoredAtCursor(projection, start, text);
    }

    fn inputAssistContextAllowed(self: *TerminalViewNode) bool {
        const surface = self.terminal_surface orelse return false;
        return !self.isHistoryOpen() and self.cx.focus_manager.getFocused() == self.root and surface.preedit.len == 0 and surface.selection == null and
            surface.pending.items.len == 0 and surface.trusted_pending == null and self.trusted_action == null and
            surface.snapshot != null and !surface.snapshot.?.read_only and !surface.snapshot.?.projection.modes.alternate_screen and
            !self.local_editor.active and !self.palette.isOpen() and surface.pending_paste == null and surface.paste_requested == null;
    }

    fn clientCommandsOffline(self: *const TerminalViewNode) bool {
        if (self.archive_read_only) return false;
        if (self.terminal_surface) |surface| return if (surface.snapshot) |snapshot| snapshot.eof_seen else false;
        return self.worker == null;
    }

    fn commandInputAllowed(self: *TerminalViewNode) bool {
        const surface = self.terminal_surface orelse return false;
        const snapshot = self.trusted_snapshot orelse return false;
        return snapshot.owner.eql(surface.owner) and snapshot.editable() and self.inputAssistContextAllowed();
    }

    fn completionRevision(self: *TerminalViewNode) @FieldType(TerminalViewNode, "trusted_suppressed") {
        if (self.currentHistoryEdit()) |snapshot| return .{ .token = snapshot.token, .revision = snapshot.revision };
        return .{ .token = 0, .revision = self.observed_input_revision };
    }

    fn clearTrustedSnapshot(self: *TerminalViewNode) void {
        if (self.trusted_snapshot) |*snapshot| snapshot.deinit(self.cx.allocator);
        self.trusted_snapshot = null;
    }

    fn requestTrusted(self: *TerminalViewNode, action: @FieldType(TerminalViewNode, "trusted_action"), replacement: []const u8) !void {
        const surface = self.terminal_surface orelse return error.TrustedEditUnavailable;
        const snapshot = self.trusted_snapshot orelse return error.TrustedEditUnavailable;
        self.trusted_operation = try std.math.add(u64, self.trusted_operation, 1);
        try surface.requestTrustedEdit(.{ .operation = self.trusted_operation, .token = snapshot.token, .revision = snapshot.revision, .kind = switch (action.?) {
            .begin => .begin,
            .end => .end,
            else => .replace,
        }, .replacement = replacement, .lease = self.trusted_lease });
        self.trusted_action = action;
        self.completion.dismiss();
    }

    fn refreshTrustedEdit(self: *TerminalViewNode) void {
        const surface = self.terminal_surface orelse return;
        // The private editor socket is optional. A busy socket must not block
        // ordinary PTY echo, queued input, or recollection of submissions.
        defer self.refreshHistoryView();
        const next = surface.service.trustedSnapshot(self.cx.allocator) catch |err| {
            self.history_hook_busy = true;
            if (err != error.WorkerBusy) self.clearTrustedSnapshot();
            return;
        };
        self.history_hook_busy = false;
        self.clearTrustedSnapshot();
        self.trusted_snapshot = next;
        if (surface.trusted_outcome) |outcome| {
            surface.trusted_outcome = null;
            if (outcome.operation == self.trusted_operation) {
                const action = self.trusted_action;
                self.trusted_action = null;
                if (outcome.applied) {
                    if (action == .begin) {
                        self.trusted_lease = outcome.lease;
                        self.openCommandPalette();
                        if (self.trusted_draft.items.len != 0) _ = serviceEditText(self, self.trusted_draft.items);
                        if (self.palette.isOpen()) self.refreshCommandPaletteRows();
                        if (self.trusted_submit) {
                            self.trusted_submit = false;
                            if (self.palette.isOpen()) {
                                _ = self.palette.handleKey(self.cx.allocator, .execute);
                                self.commitPaletteCommand(true);
                            }
                        }
                    } else if (action == .literal) {
                        self.trusted_literal_token = if (next) |value| value.token else 0;
                        self.trusted_lease = 0;
                    } else if (action == .end) {
                        self.trusted_lease = 0;
                        if (self.trusted_execute) {
                            self.trusted_execute = false;
                            self.executeLocalCommandChecked();
                        }
                    }
                } else {
                    if (action == .literal) self.local_editor.adopt(self.cx.allocator, "@@") catch {};
                    if (action == .begin) {
                        self.local_editor.adopt(self.cx.allocator, "@") catch {};
                        _ = self.local_editor.insert(self.cx.allocator, self.trusted_draft.items) catch false;
                    }
                    self.trusted_lease = 0;
                    self.trusted_execute = false;
                    self.closeCommandPalette();
                    surface.showError(error.TrustedEditRejected);
                }
                if (action != .begin and self.trusted_draft.items.len != 0) {
                    self.local_editor.adopt(self.cx.allocator, self.trusted_draft.items) catch {};
                }
                self.trusted_draft.clearRetainingCapacity();
            }
        }
        if (surface.recovered_input.items.len != 0) {
            self.local_editor.adopt(self.cx.allocator, surface.recovered_input.items) catch {};
            surface.recovered_input.clearRetainingCapacity();
        }
        if (self.trusted_lease != 0 and self.trusted_action == null) {
            if (next == null or next.?.lease != self.trusted_lease) {
                if (self.palette.isOpen()) {
                    const recovered = std.mem.concat(self.cx.allocator, u8, &.{ "@", self.palette.query.items }) catch null;
                    if (recovered) |text| {
                        defer self.cx.allocator.free(text);
                        self.local_editor.adopt(self.cx.allocator, text) catch {};
                    }
                }
                self.trusted_lease = 0;
                self.closeCommandPalette();
                // Keep the editor text available for recovery; Enter is gated
                // by the shell lease and cannot become a shell submission.
                surface.showError(error.TrustedEditRejected);
            }
        }
    }

    fn refreshHistoryView(self: *TerminalViewNode) void {
        if (self.terminal_surface.?.snapshot) |snapshot| {
            if (snapshot.projection.modes.alternate_screen != self.history_was_alternate) {
                // Never carry text from an alternate-screen program back to
                // its shell, nor poison the next normal prompt as "unknown".
                self.line.clearLine();
                self.observed_input_anchor = null;
                self.observed_tab_version = null;
                self.clearObservedSubmission();
                self.history_was_alternate = snapshot.projection.modes.alternate_screen;
            }
        }
        self.recoverObservedTab();
        self.collectObservedSubmission();
        const revision = self.completionRevision().?;
        const stamp: @typeInfo(@FieldType(TerminalViewNode, "completion_refresh_stamp")).optional.child = .{ .input = self.observed_input_revision, .token = revision.token, .revision = revision.revision, .allowed = self.completionAllowed() };
        // Recheck echo on every new screen, but do not rerank all history and
        // recreate UI nodes merely because unrelated output was repainted.
        if (self.completion_refresh_stamp == null or !std.meta.eql(self.completion_refresh_stamp.?, stamp)) {
            self.completion_refresh_stamp = stamp;
            self.refreshCompletion();
        }
        self.renderCommandPalette();
        self.renderLocalInput();
        self.renderCompletion();
    }

    fn serviceHistoryEvent(raw: *anyopaque, event: ui.events.Event) ?ui.events.EventResult {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
        if (self.history_surface != null) return null;
        if (self.history.selected == null) return null;
        const xy: ui.Point = switch (event) {
            .mouse_down => |v| .{ .x = v.x, .y = v.y },
            .mouse_move => |v| .{ .x = v.x, .y = v.y },
            .mouse_up => |v| .{ .x = v.x, .y = v.y },
            .scroll => |v| .{ .x = v.x, .y = v.y },
            else => return null,
        };
        if (!self.selection.dragging) {
            if (xy.y < self.metrics.origin_y) return null;
            if (self.search_open) if (self.search_view) |view| {
                const r = view.root.globalRect();
                if (xy.x >= r.x and xy.x < r.x + r.w and xy.y >= r.y and xy.y < r.y + r.h) return null;
            };
        }
        return onWorkerEvent(event, self);
    }
    fn localEditorKey(key: ui.events.KeyCode, modifiers: ui.events.Modifiers) ?command_palette.Editor.Key {
        if (modifiers.ctrl and !modifiers.super and !modifiers.alt) return switch (key) {
            .a => .home,
            .e => .end,
            .b => .left,
            .f => .right,
            .h => .backspace,
            .d => .delete,
            .w => .delete_word,
            .u => .kill_start,
            .k => .kill_end,
            .c => .escape,
            else => null,
        };
        return switch (key) {
            .left => if (modifiers.alt) .word_left else .left,
            .right => if (modifiers.alt) .word_right else .right,
            .home => .home,
            .end => .end,
            .delete => if (modifiers.alt) .delete_word else .backspace,
            .forward_delete => .delete,
            .escape => .escape,
            else => null,
        };
    }

    // Editing starts with the exact text typed in the palette, including
    // incomplete command names. Shell editing keys never escape to the PTY.
    fn adoptPaletteDraft(self: *TerminalViewNode) bool {
        const text = std.mem.concat(self.cx.allocator, u8, &.{ "@", self.palette.query.items }) catch return false;
        defer self.cx.allocator.free(text);
        self.local_editor.adopt(self.cx.allocator, text) catch return false;
        self.closeCommandPalette();
        return true;
    }
    fn editPaletteKey(self: *TerminalViewNode, key: ui.events.KeyCode, modifiers: ui.events.Modifiers) bool {
        if (!self.palette.isOpen()) return false;
        if (key == .tab and std.mem.indexOfAny(u8, self.palette.query.items, " \t") != null) {
            if (self.adoptPaletteDraft()) _ = self.completeBuiltinParameter(modifiers.shift);
            self.renderLocalInput();
            return true;
        }
        if (!(modifiers.ctrl or modifiers.alt or key == .home or key == .end or key == .left or key == .forward_delete)) return false;
        const mapped = localEditorKey(key, modifiers) orelse return false;
        if (self.adoptPaletteDraft()) _ = self.local_editor.key(mapped);
        self.renderLocalInput();
        return true;
    }

    fn handleLocalEditorKey(self: *TerminalViewNode, key: ui.events.KeyCode, modifiers: ui.events.Modifiers) bool {
        if (key == .tab) return self.completeBuiltinParameter(modifiers.shift);
        if (key == .@"return") {
            self.parameter_browsing = false;
            self.executeLocalCommand();
            return true;
        }
        if (self.parameterCommand() != null and (key == .up or key == .down) and !modifiers.super and !modifiers.ctrl and !modifiers.alt) {
            if (self.stepParameterCandidate(key == .up)) return true;
        }
        self.parameter_browsing = false;
        const mapped = localEditorKey(key, modifiers);
        if (mapped) |value| _ = self.local_editor.key(value);
        if (!self.local_editor.active and self.trusted_lease != 0) if (self.terminal_surface) |surface| self.requestTrusted(.end, "") catch |err| surface.showError(err);
        self.renderLocalInput();
        return true;
    }

    fn serviceEditKey(raw: *anyopaque, key: ui.events.KeyCode, modifiers: ui.events.Modifiers) bool {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
        const surface = self.terminal_surface orelse return false;
        if (key == .c and modifiers.ctrl and !modifiers.super) {
            self.trusted_action = null;
            self.trusted_submit = false;
            self.trusted_lease = 0;
            self.trusted_execute = false;
            self.trusted_draft.clearRetainingCapacity();
            self.closeCommandPalette();
            self.local_editor.cancel();
            self.command_record_retry = false;
            return false;
        }
        if (self.command_record_retry) {
            if (key == .escape) self.cancelLocalCommand();
            return true;
        }
        if (self.isHistoryOpen()) {
            if (self.history_surface != null) return false;
            if (key == .escape) self.closeHistory() else if (key == .c and modifiers.super) self.copyWorkerSelection() catch |err| self.clipboardError(err);
            return true;
        }
        if (self.trusted_execute) return true;
        if (self.trusted_action == .begin) {
            if (key == .@"return") self.trusted_submit = true;
            return true;
        }
        if (self.local_editor.active) return self.handleLocalEditorKey(key, modifiers);
        if (self.editPaletteKey(key, modifiers)) return true;
        if (self.palette.isOpen()) {
            if (key == .tab) {
                _ = self.palette.handleKey(self.cx.allocator, .adopt);
                self.commitPaletteCommand(false);
                return true;
            }
            if (key == .@"return" and self.palette.matchCount() == 0) {
                self.adoptUnknownCommand();
                return true;
            }
            switch (self.palette.handleKey(self.cx.allocator, paletteKeyFrom(key, modifiers))) {
                .adopt => self.commitPaletteCommand(false),
                .execute => self.commitPaletteCommand(true),
                .close => {
                    self.closeCommandPalette();
                    if (self.trusted_lease != 0) self.requestTrusted(.end, "") catch |err| surface.showError(err);
                },
                .none => self.refreshCommandPaletteSelection(),
                .forward, .escape_at => return true,
            }
            return true;
        }
        if (self.handleCompletionKey(key, modifiers)) return true;
        self.completion.dismiss();
        self.renderCompletion();
        return false;
    }

    fn serviceEditText(raw: *anyopaque, text: []const u8) bool {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
        const surface = self.terminal_surface orelse return false;
        if (self.isHistoryOpen() or self.command_record_retry) return true;
        if (self.trusted_action == .begin or self.trusted_execute) {
            if (text.len <= terminal_service.trusted_edit.max_buffer - self.trusted_draft.items.len) self.trusted_draft.appendSlice(self.cx.allocator, text) catch {} else surface.showError(error.InputQueueFull);
            return true;
        }
        if (self.local_editor.active) {
            self.parameter_browsing = false;
            _ = self.local_editor.insert(self.cx.allocator, text) catch false;
            self.hideCommandMessage();
            self.renderLocalInput();
            return true;
        }
        if (self.clientCommandsOffline() and !self.palette.isOpen() and text.len > 0 and text[0] == '@' and !containsControlByte(text)) {
            self.hideCommandMessage();
            self.openCommandPalette();
            if (text.len > 1) {
                _ = self.palette.handleChar(self.cx.allocator, text[1..]);
                self.refreshCommandPaletteRows();
            }
            return true;
        }
        // OSC 133 prompt markers are optional on SSH shells (ordinary bash
        // does not emit them). Keep the observed empty-line trigger while
        // excluding terminal application modes, as in the legacy input path.
        if (!self.palette.isOpen() and
            text.len > 0 and text[0] == '@' and !containsControlByte(text) and
            self.remote_input_context.prompt_editing and !self.remote_input_context.alternate_screen and
            surface.snapshot != null and !surface.snapshot.?.read_only and
            completion_input.observable(surface.snapshot.?.projection) and
            (if (self.worker != null) self.tombstone.allowsRemoteInput() and self.sshCommandAtLineStart() else self.localSshAtLineStart()))
        {
            self.hideCommandMessage();
            self.openPaletteForShell(self.worker == null);
            if (text.len > 1) return serviceEditText(self, text[1..]);
            return true;
        }
        if (self.palette.isOpen()) {
            if (self.worker != null or self.local_ssh_palette or self.clientCommandsOffline()) {
                if (self.palette.query.items.len == 0 and std.mem.startsWith(u8, text, "@")) {
                    self.closeCommandPalette();
                    surface.queueText(text) catch |err| if (!@import("terminal_surface_input.zig").isSilentBlockedInputError(err)) surface.showError(err);
                } else if ((std.mem.eql(u8, text, " ") or std.mem.eql(u8, text, "\t")) and self.palette.query.items.len > 0 and std.mem.indexOfAny(u8, self.palette.query.items, " \t") == null and isPaletteSpaceCommand(self.palette.query.items)) {
                    if (self.adoptPaletteDraft()) {
                        self.parameter_browsing = false;
                        _ = self.local_editor.insert(self.cx.allocator, " ") catch false;
                        self.hideCommandMessage();
                        self.renderLocalInput();
                    }
                } else if (self.palette.handleChar(self.cx.allocator, text) == .filtered) self.refreshCommandPaletteRows();
                return true;
            }
            if (self.palette.query.items.len == 0 and text.len > 0 and text[0] == '@') {
                self.closeCommandPalette();
                self.requestTrusted(.literal, "@") catch |err| {
                    surface.showError(err);
                    return true;
                };
                if (text.len > 1) surface.queueText(text[1..]) catch |err| if (!@import("terminal_surface_input.zig").isSilentBlockedInputError(err)) surface.showError(err);
                return true;
            }
            switch (self.palette.handleChar(self.cx.allocator, text)) {
                .filtered => self.refreshCommandPaletteRows(),
                .escape_at => self.requestTrusted(.literal, "@") catch |err| surface.showError(err),
                .none => {},
            }
            return true;
        }
        if (text.len > 0 and text[0] == '@' and !containsControlByte(text) and self.commandInputAllowed()) {
            const snapshot = self.trusted_snapshot.?;
            if (snapshot.buffer.len == 0 and self.trusted_literal_token != snapshot.token) {
                if (text.len > 1) self.trusted_draft.appendSlice(self.cx.allocator, text[1..]) catch return false;
                self.hideCommandMessage();
                self.requestTrusted(.begin, "") catch |err| {
                    surface.showError(err);
                    return false;
                };
                return true;
            }
        }
        if (text.len > 1 and text[0] == '@' and !containsControlByte(text) and !std.mem.startsWith(u8, text, "@@")) {
            const end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
            if (builtin_commands.find(text[0..end]) != null and surface.snapshot != null and surface.snapshot.?.projection.at_prompt) {
                self.showCommandMessage("内置指令尚未执行：Shell 编辑状态正在同步，请稍后重新输入；本次未发送到 Shell。");
                return true;
            }
        }
        self.completion.dismiss();
        self.renderCompletion();
        return false;
    }

    fn localSshAtLineStart(self: *TerminalViewNode) bool {
        // The parent ZLE cannot grant an editor lease inside ssh. Require
        // independent shell editing evidence so login questions pass through.
        const surface = self.terminal_surface.?;
        const projection = surface.snapshot.?.projection;
        if (!self.line.atLineStart() or !self.inputAssistContextAllowed() or self.trusted_lease != 0 or
            surface.control_grant != null or (!projection.modes.bracketed_paste and !projection.at_prompt)) return false;
        return self.hasLocalSshForeground();
    }

    fn hasLocalSshForeground(self: *TerminalViewNode) bool {
        const surface = self.terminal_surface orelse return false;
        const state = surface.service.executionSnapshot() catch return false;
        return state.owner.eql(surface.owner) and state.foreground_ssh and state.grant == null;
    }

    fn sshCommandAtLineStart(self: *TerminalViewNode) bool {
        if (self.line.atLineStart()) return true;
        const surface = self.terminal_surface orelse return false;
        if (surface.pending.items.len != 0 or surface.pending_paste != null or surface.paste_requested != null) return false;
        // Control keys, history edits and program exits can leave the local
        // tracker unknown after the shell has redrawn an empty prompt. Read
        // fresh owner-scoped shell evidence; screen text alone cannot reset it.
        const state = surface.service.executionSnapshot() catch return false;
        if (!state.owner.eql(surface.owner) or state.shell.prompt_ready != true or state.shell.suspended or
            !state.input_ready or !state.local_released or state.grant != null) return false;
        self.line.clearLine();
        self.observed_input_anchor = null;
        self.observed_tab_version = null;
        return true;
    }

    /// SFTP can feed only paths actually observed, never screenshot samples.
    pub fn addCompletionPath(self: *TerminalViewNode, command: []const u8) !void {
        try self.completion.add(command, .path, 1, wallClockMs());
    }

    fn recordCompletionHistory(self: *TerminalViewNode, raw_command: []const u8) void {
        const command = std.mem.trimEnd(u8, raw_command, " ");
        if (command.len == 0 or containsControlByte(command) or !std.unicode.utf8ValidateSlice(command)) return;
        self.completion_refresh_stamp = null;
        for (self.completion.candidates.items) |*candidate| {
            if (candidate.source == .history and std.mem.eql(u8, candidate.text, command)) {
                candidate.frequency +|= 1;
                candidate.last_used_ms = wallClockMs();
                return;
            }
        }
        self.completion.add(command, .history, 1, wallClockMs()) catch {};
    }

    /// Called only once a host-owned AI command has actually been submitted.
    /// Shares ordinary owner-scoped history; never replays input.
    pub fn observeSubmittedCommand(self: *TerminalViewNode, command: []const u8) void {
        self.recordCompletionHistory(command);
    }

    fn refreshCompletion(self: *TerminalViewNode) void {
        self.completion.enabled = self.completion_enabled;
        if (!self.completionAllowed()) {
            self.completion.dismiss();
        } else {
            const revision = self.completionRevision().?;
            const edit = self.currentHistoryEdit();
            const query = if (edit) |snapshot| snapshot.buffer else self.line.content.items;
            const suppressed = if (self.trusted_suppressed) |value| value.token == revision.token and value.revision == revision.revision else false;
            if (query.len == 0 or suppressed) {
                self.completion.dismiss();
            } else {
                self.completion_count = if (edit != null)
                    self.completion.historyMenu(query, wallClockMs(), self.completion_matches[0..6]).len
                else
                    self.completion.historyPrefixMenu(query, wallClockMs(), self.completion_matches[0..6]).len;
                self.completion.state.suggestion = null;
                self.completion.state.menu_open = self.completion_count != 0;
                self.completion_selected = @min(self.completion_selected, self.completion_count -| 1);
                self.rebuildCompletionRows(query) catch {};
            }
        }
        self.renderCompletion();
    }

    pub fn openCompletion(self: *TerminalViewNode) bool {
        if (!self.completionAllowed()) return false;
        self.trusted_suppressed = null;
        self.completion_selected = 0;
        self.refreshCompletion();
        return true;
    }

    fn handleCompletionKey(self: *TerminalViewNode, key: ui.events.KeyCode, modifiers: ui.events.Modifiers) bool {
        if (!self.completionAllowed()) {
            self.completion.dismiss();
            return false;
        }
        const keymap = if (self.keymap) |map| map.* else @import("../config/keybindings.zig").Map{};
        if (keymap.match(key, modifiers) == .completion) return self.openCompletion();
        if (key == .tab) {
            self.trusted_suppressed = self.completionRevision();
            // Close local UI before shell changes the remote line.
            self.completion.dismiss();
            self.renderCompletion();
            return false;
        }
        if (modifiers.ctrl or modifiers.alt or modifiers.super or modifiers.shift) return false;
        if (key == .escape and (self.completion.state.menu_open or self.completion.state.suggestion != null)) {
            self.trusted_suppressed = self.completionRevision();
            self.completion.dismiss();
            self.renderCompletion();
            return true;
        }
        if (self.completion.state.menu_open) {
            if (key == .up or key == .down) {
                if (self.completion_count > 0) self.completion_selected = if (key == .up) self.completion_selected -| 1 else @min(self.completion_selected + 1, self.completion_count - 1);
                for (self.completion_rows.items, 0..) |row, index| {
                    const background = overlay_styles.rowBackground(index == self.completion_selected);
                    if (!ui.Color.eql(row.getBackground(), background)) row.setBackground(background);
                }
                ui.widgets.scrollRectIntoView(self.completion_scroll.state, self.completion_scroll.content, @as(f32, @floatFromInt(self.completion_selected)) * 29, 29, .nearest);
                return true;
            }
            if (key == .right) {
                if (self.completion_count > 0) self.acceptCompletion(self.completion_matches[self.completion_selected].candidate.text, false);
                return true;
            }
        }
        return false;
    }

    fn acceptCompletion(self: *TerminalViewNode, command: []const u8, _: bool) void {
        if (!self.completionAllowed()) return;
        const surface = self.terminal_surface orelse return;
        if (self.currentHistoryEdit() != null) {
            self.requestTrusted(.history, command) catch |err| surface.showError(err);
        } else {
            const query = self.line.content.items;
            if (!std.mem.startsWith(u8, command, query) or command.len <= query.len or containsControlByte(command)) return;
            self.trusted_suppressed = self.completionRevision();
            surface.queueText(command[query.len..]) catch |err| surface.showError(err);
        }
        self.completion.dismiss();
        self.renderCompletion();
    }

    fn rebuildCompletionRows(self: *TerminalViewNode, query: []const u8) !void {
        const cx = self.cx;
        const c = app_theme.current();
        for (self.completion_rows.items) |node| {
            self.completion_scroll.content.removeChild(node);
            cx.destroyDetached(node);
        }
        self.completion_rows.clearRetainingCapacity();
        for (self.completion_matches[0..self.completion_count], 0..) |match, i| {
            const row = try ui.box(cx, .{ .height = .{ .px = 29 }, .width = .fill(), .direction = .row, .align_items = .center, .gap = 10, .padding = .{ .left = 14, .right = 14 }, .background = overlay_styles.rowBackground(i == self.completion_selected), .flex_shrink = 0, .overflow = .hidden }, .{});
            const label = try ui.text(cx, match.candidate.text, .{ .font_size = 12, .color = c.fg_1, .use_monospace_font = true, .wrap = .none });
            label.style.flex = 1;
            (try label.style.ensureExtFallible(cx.allocator)).min_width = 0;
            label.style.overflow = .hidden;
            var props = label.getText().?;
            const span = try cx.allocator.alloc(ui.types.TextSpan, 1);
            span[0] = .{ .start = @intCast(if (std.mem.startsWith(u8, match.candidate.text, query)) query.len else 0), .end = @intCast(match.candidate.text.len), .color = c.accent_ink, .font_weight = 700 };
            props.spans = span;
            props.spans_owned = true;
            label.setText(props);
            try row.appendChild(cx.allocator, label);
            const source = match.candidate.source;
            const badge = try ui.box(cx, .{ .padding = .{ .left = 7, .right = 7, .top = 2, .bottom = 2 }, .background = overlay_styles.badgeBackground(source), .border = .{ .radius = 4 }, .flex_shrink = 0 }, .{});
            try badge.appendChild(cx.allocator, try ui.text(cx, switch (source) {
                .history => "历史",
                .path => "路径缓存",
                .builtin => "内置",
            }, .{ .font_size = 9, .font_weight = 600, .color = overlay_styles.badgeForeground(source) }));
            try row.appendChild(cx.allocator, badge);
            if (source == .history) {
                var buf: [64]u8 = undefined;
                const minutes = @divTrunc(@max(0, wallClockMs() - match.candidate.last_used_ms), 60000);
                const freq = try std.fmt.bufPrint(&buf, "×{d} · {d}m前", .{ match.candidate.frequency, minutes });
                try row.appendChild(cx.allocator, try ui.text(cx, freq, .{ .font_size = 9.5, .color = c.fg_2, .use_monospace_font = true, .wrap = .none }));
            }
            row.behavior.events.on_event = completionPointer;
            row.behavior.events.event_context = @ptrCast(self);
            try self.completion_rows.append(cx.allocator, row);
            try self.completion_scroll.content.appendChild(cx.allocator, row);
        }
        self.completion_scroll.state.content_height = @as(f32, @floatFromInt(self.completion_count)) * 29;
        self.completion_scroll.state.external_content_height = true;
    }

    fn completionPointer(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw orelse return .ignored));
        if (event != .mouse_down or event.mouse_down.button != .left) return .ignored;
        for (self.completion_rows.items, 0..) |row, i| {
            const rect = row.rectFromWorldOrFallback();
            if (event.mouse_down.y >= rect.y and event.mouse_down.y < rect.y + rect.h) {
                self.completion_selected = i;
                self.acceptCompletion(self.completion_matches[i].candidate.text, false);
                return .handled;
            }
        }
        return .ignored;
    }

    fn renderCompletion(self: *TerminalViewNode) void {
        self.refreshOverlayTheme();
        if (!self.completionAllowed()) self.completion.dismiss();
        const root = self.root.globalRect();
        const content = if (self.terminal_surface) |surface| surface.root.globalRect() else self.rows_box.globalRect();
        const cursor_x = self.metrics.origin_x - root.x + @as(f32, @floatFromInt(self.frame_cursor.col)) * self.metrics.cell_width;
        const cursor_y = self.metrics.origin_y - root.y + self.presentationRowY(self.frame_cursor.row);
        if (self.completion.state.suggestion) |suffix| {
            const width = @max(0, content.x + content.w - root.x - cursor_x);
            if (width > 0 and self.preedit == null and self.frame_cursor.visible) {
                self.ghost_node.setTextContent(self.cx.allocator, suffix) catch {};
                if (self.ghost_node.getText()) |props| {
                    var next = props;
                    next.font_size = self.terminal_font_size;
                    next.line_height = self.terminal_line_height;
                    next.monospace_char_width = self.metrics.cell_width;
                    self.ghost_node.setText(next);
                }
                self.ghost_node.style.overflow = .hidden;
                placeOverlay(self.ghost_node, &self.ghost_cache, cursor_x, cursor_y, width, self.metrics.cell_height);
            } else hideOverlay(self.ghost_node, &self.ghost_cache);
        } else hideOverlay(self.ghost_node, &self.ghost_cache);
        if (!self.completion.state.menu_open or content.w <= 0 or content.h <= 0) {
            hideOverlay(self.completion_panel, &self.completion_cache);
            return;
        }
        const width = @min(@as(f32, 520), content.w);
        const placement = popupPlacement(content.y - root.y, content.y + content.h - root.y, cursor_y, self.metrics.cell_height, 64 + 29 * @as(f32, @floatFromInt(@min(@as(usize, 6), self.completion_count))));
        const height = placement.height;
        if (height <= 64) {
            hideOverlay(self.completion_panel, &self.completion_cache);
            return;
        }
        const rows_height = @max(0, height - 64);
        self.completion_scroll.container.style.height = .{ .px = rows_height };
        self.completion_scroll.state.viewport_height = rows_height;
        self.completion_scroll.container.markLayoutDirty();
        const left = content.x - root.x;
        const x = std.math.clamp(cursor_x, left, left + content.w - width);
        const y = placement.y;
        const resized = !self.completion_cache.placed or self.completion_cache.w != width or self.completion_cache.h != height;
        if (self.completion_panel.style.display == .none) self.cx.dispatcher.cancelScrollGesture();
        placeOverlay(self.completion_panel, &self.completion_cache, x, y, width, height);
        if (resized) self.completion_panel.markLayoutDirty();
    }

    /// ── @ 命令面板：打开/关闭/刷新/定位 ─────────────────────────────
    pub fn openExplicitCommandPalette(self: *TerminalViewNode) bool {
        // This is an explicit local action, not evidence of a Shell prompt.
        // It remains available after nested SSH loses prompt/line hooks, but
        // never interrupts IME, paste confirmation, replay or an input lease.
        if (self.archive_read_only or self.isHistoryOpen() or self.preedit != null or
            self.paste_confirmation_pending or self.pending_paste != null) return false;
        const local_ssh = self.worker == null and !self.clientCommandsOffline();
        if (local_ssh and (self.trusted_action != null or self.trusted_lease != 0 or !self.hasLocalSshForeground())) return false;
        if (self.terminal_surface) |surface| {
            if (surface.preedit.len != 0 or surface.pending_paste != null or surface.paste_requested != null or surface.control_grant != null) return false;
            if (surface.snapshot) |snapshot| if (snapshot.read_only) return false;
        }
        if (!self.palette.isOpen() and !self.local_editor.active) {
            self.hideCommandMessage();
            self.openPaletteForShell(local_ssh);
            self.renderLocalInput();
        }
        return true;
    }

    fn openCommandPalette(self: *TerminalViewNode) void {
        self.openPaletteForShell(false);
    }

    fn openPaletteForShell(self: *TerminalViewNode, local_ssh: bool) void {
        self.local_ssh_palette = local_ssh;
        self.palette.foreground_ssh = local_ssh;
        self.completion.dismiss();
        self.renderCompletion();
        self.palette.local_session = self.terminal_surface != null and self.worker == null;
        self.palette.open();
        self.refreshCommandPaletteRows();
        // 立即按当前光标行定位一次（FrameHook 每帧还会重锚定）。
        self.renderCommandPalette();
    }

    fn clearPaletteRowChildren(self: *TerminalViewNode) void {
        while (self.palette_rows_box.children.items.len > 0) {
            const child = self.palette_rows_box.children.items[0];
            self.palette_rows_box.removeChild(child);
            self.cx.freeNode(child);
        }
        self.palette_rows.clearRetainingCapacity();
    }

    fn commandStatusLabel(self: *const TerminalViewNode, name: []const u8, buffer: []u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "@ts") and self.local_state.timestamp_gutter) return "● 已开启";
        if (std.mem.eql(u8, name, "@notify") and self.notify_threshold_ms != null) return "● 已启用";
        if (self.palette_observer) |observer| {
            if (observer.command_status) |callback| {
                if (callback(observer.context, self, name, buffer)) |label| return label;
            }
        }
        return null;
    }

    fn updatePaletteExample(self: *TerminalViewNode) void {
        var buf: [160]u8 = undefined;
        const text = if (self.palette.selectedEntry()) |entry|
            std.fmt.bufPrint(&buf, "例：{s}", .{entry.example}) catch ""
        else
            "";
        self.palette_example_text.setTextContent(self.cx.allocator, text) catch {};
        self.palette_example_text.markRenderDirty();
    }

    fn closeCommandPalette(self: *TerminalViewNode) void {
        self.palette.close();
        self.palette_hovered = null;
        hideOverlay(self.palette_panel, &self.palette_cache);
        self.renderLocalInput();
        self.cx.requestRedraw();
    }

    /// 打开 / 过滤变化时重建匹配行；空查询时按语义分组，有滤词时扁平展示。
    fn refreshCommandPaletteRows(self: *TerminalViewNode) void {
        const cx = self.cx;
        self.clearPaletteRowChildren();
        self.palette_hovered = null;

        const content = if (self.terminal_surface) |surface| surface.root.globalRect() else self.rows_box.globalRect();
        const avail_w = if (content.w > 16) @min(palette_width, content.w - 16) else palette_width;
        self.palette_last_width = avail_w;
        const compact = avail_w < 420;
        const query = self.palette.query.items;
        const grouped = query.len == 0;

        var title_buf: [96]u8 = undefined;
        const header_text = if (query.len == 0)
            "内置指令"
        else
            std.fmt.bufPrint(&title_buf, "匹配“{s}”", .{query}) catch "内置指令";
        self.palette_header_title.setTextContent(cx.allocator, header_text) catch {};
        self.palette_header_title.markRenderDirty();

        const window: command_palette.Palette.VisibleWindow = .{ .first = 0, .count = self.palette.matchCount(), .selected_offset = if (self.palette.matchCount() > 0) self.palette.selected else null };
        var cursor_y: f32 = 0;
        var last_category: ?builtin_commands.Category = null;
        var index: usize = 0;
        while (index < window.count) : (index += 1) {
            const entry = self.palette.matchAt(window.first + index);
            if (grouped and (last_category == null or last_category.? != entry.category)) {
                last_category = entry.category;
                if (ui.box(cx, overlay_styles.catalogueGroupRow(), .{})) |group_row| {
                    if (ui.text(cx, entry.category.label(), overlay_styles.catalogueGroupText())) |label| {
                        group_row.appendChild(cx.allocator, label) catch {
                            cx.freeNode(label);
                        };
                    } else |_| {}
                    self.palette_rows_box.appendChild(cx.allocator, group_row) catch {
                        cx.freeNode(group_row);
                    };
                    cursor_y += overlay_styles.catalogue_group_height + overlay_styles.catalogue_row_gap;
                } else |_| {}
            }
            const selected = (window.selected_offset orelse std.math.maxInt(usize)) == index;
            var status_buf: [64]u8 = undefined;
            const status = self.commandStatusLabel(entry.name, &status_buf);
            const row = makePaletteRow(cx, entry, query, status, compact, selected, false) catch continue;
            self.palette_rows_box.appendChild(cx.allocator, row) catch {
                cx.freeNode(row);
                continue;
            };
            self.palette_row_tops[index] = cursor_y;
            cursor_y += overlay_styles.catalogue_row_pitch;
            self.palette_rows.append(cx.allocator, row) catch break;
        }
        self.palette_content_height = @max(0, cursor_y - overlay_styles.catalogue_row_gap);
        self.palette_scroll.state.content_height = self.palette_content_height;
        ui.widgets.scroll_area.setScrollY(self.palette_scroll.state, self.palette_scroll.content, 0);
        self.palette_rendered = .{
            .first = window.first,
            .count = window.count,
            .selected_offset = window.selected_offset,
        };

        var buffer: [32]u8 = undefined;
        const label = if (self.palette.matchCount() > 0)
            std.fmt.bufPrint(&buffer, "共{d}项", .{self.palette.matchCount()}) catch ""
        else
            "无匹配";
        self.palette_count_text.setTextContent(cx.allocator, label) catch {};
        self.palette_count_text.markRenderDirty();
        self.updatePaletteExample();
        if (self.palette_count_text.parent) |footer| {
            const keys = footer.children.items[footer.children.items.len - 1];
            keys.setTextContent(cx.allocator, if (window.count == 0) "Esc 关闭" else if (compact) "↑↓ · → · ↵" else "↑↓ · → · ↵ · Esc") catch {};
        }
        self.renderLocalInput();
        cx.requestRedraw();
    }

    fn repaintPaletteRowState(self: *TerminalViewNode, index: usize) void {
        if (index >= self.palette_rows.items.len) return;
        const c = app_theme.current();
        const sel = self.palette_rendered.selected_offset != null and self.palette_rendered.selected_offset.? == index;
        const hov = self.palette_hovered != null and self.palette_hovered.? == index;
        const row = self.palette_rows.items[index];
        row.setBackground(overlay_styles.rowStateBackground(sel, hov));
        if (row.children.items.len > 0) _ = row.children.items[0].setTint(if (sel) c.accent_ink else c.fg_2);
        row.markRenderDirty();
    }

    /// ↑↓ 选中移动后的轻量刷新：窗口未变时仅重刷旧/新两行与底部示例。
    fn refreshCommandPaletteSelection(self: *TerminalViewNode) void {
        const window: command_palette.Palette.VisibleWindow = .{ .first = 0, .count = self.palette.matchCount(), .selected_offset = if (self.palette.matchCount() > 0) self.palette.selected else null };
        if (self.palette_rendered.first == window.first and
            self.palette_rendered.count == window.count)
        {
            if (self.palette_rendered.selected_offset != window.selected_offset) {
                const previous = self.palette_rendered.selected_offset;
                self.palette_rendered.selected_offset = window.selected_offset;
                if (previous) |prev| self.repaintPaletteRowState(prev);
                if (window.selected_offset) |curr| self.repaintPaletteRowState(curr);
                self.updatePaletteExample();
                self.revealPaletteSelection();
                self.cx.requestRedraw();
            }
            return;
        }
        self.refreshCommandPaletteRows();
    }

    /// 每帧（FrameHook）重锚定：面板开着时挂在光标行下方（底部放不下则放
    /// 光标行上方），x 跟随 metrics.origin_x；几何脏检查跳过静止帧。
    fn renderCommandPalette(self: *TerminalViewNode) void {
        defer self.renderLocalInput();
        self.refreshOverlayTheme();
        if (!self.palette.isOpen()) {
            hideOverlay(self.palette_panel, &self.palette_cache);
            return;
        }
        const root_rect = self.root.globalRect();
        const content = if (self.terminal_surface) |surface| surface.root.globalRect() else self.rows_box.globalRect();
        if (content.w <= 16 or content.h <= 16) {
            hideOverlay(self.palette_panel, &self.palette_cache);
            return;
        }
        const panel_width = @min(palette_width, content.w - 16);
        if ((panel_width < 420) != (self.palette_last_width < 420)) {
            self.refreshCommandPaletteRows();
        }
        const matching_height = self.palette_content_height;
        const cursor_y = self.metrics.origin_y - root_rect.y + self.presentationRowY(self.frame_cursor.row);
        if (cursor_y < content.y - root_rect.y or cursor_y + self.metrics.cell_height > content.y + content.h - root_rect.y) {
            self.closeCommandPalette();
            return;
        }
        const placement = popupPlacement(content.y - root_rect.y + 8, content.y + content.h - root_rect.y - 8, cursor_y, self.metrics.cell_height, overlay_styles.catalogue_chrome_height + @min(overlay_styles.catalogue_viewport_height, matching_height));
        const panel_height = placement.height;
        if (panel_height <= overlay_styles.catalogue_chrome_height) {
            hideOverlay(self.palette_panel, &self.palette_cache);
            return;
        }
        const rows_height = panel_height - overlay_styles.catalogue_chrome_height;
        if (self.palette_scroll.state.viewport_height != rows_height) {
            self.palette_scroll.container.style.height = .{ .px = rows_height };
            self.palette_scroll.container.markLayoutDirty();
            self.palette_scroll.state.viewport_height = rows_height;
            self.revealPaletteSelection();
        }
        const y = placement.y;
        var x = self.metrics.origin_x - root_rect.x + @as(f32, @floatFromInt(self.frame_cursor.col)) * self.metrics.cell_width;
        const content_left = content.x - root_rect.x + 8;
        const content_right = content.x + content.w - root_rect.x - 8;
        x = std.math.clamp(x, content_left, content_right - panel_width);
        if (self.palette_panel.style.display == .none) self.cx.dispatcher.cancelScrollGesture();
        placeOverlay(self.palette_panel, &self.palette_cache, x, y, panel_width, panel_height);
    }

    fn revealPaletteSelection(self: *TerminalViewNode) void {
        if (self.palette.selected >= self.palette_rows.items.len) return;
        ui.widgets.scrollRectIntoView(self.palette_scroll.state, self.palette_scroll.content, self.palette_row_tops[self.palette.selected], overlay_styles.catalogue_row_height, .nearest);
    }

    fn paletteRowAt(self: *const TerminalViewNode, x: f32, y: f32) ?usize {
        const rect = self.palette_scroll.container.globalRect();
        if (y < rect.y or y >= rect.y + rect.h or x < rect.x or x >= rect.x + rect.w - 12) return null;
        const position = y - rect.y + self.palette_scroll.state.scroll_y;
        const count = @min(self.palette.matchCount(), self.palette_rows.items.len);
        for (0..count) |idx| {
            const top = self.palette_row_tops[idx];
            if (position >= top and position < top + overlay_styles.catalogue_row_height) return idx;
        }
        return null;
    }

    fn palettePointer(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw orelse return .ignored));
        if (event == .scroll) {
            const wheel = event.scroll;
            const rect = self.palette_scroll.container.globalRect();
            const inside = wheel.x >= rect.x and wheel.x < rect.x + rect.w and wheel.y >= rect.y and wheel.y < rect.y + rect.h;
            if (!inside) {
                if (self.palette_scroll.container.behavior.events.on_event_capture) |capture| {
                    _ = capture(.{ .scroll = wheel }, self.palette_scroll.container.behavior.events.capture_context);
                }
                return .stop;
            }
            return .ignored;
        }
        if (event == .mouse_move) {
            const next = self.paletteRowAt(event.mouse_move.x, event.mouse_move.y);
            if (next != self.palette_hovered) {
                const prev = self.palette_hovered;
                self.palette_hovered = next;
                if (prev) |p| self.repaintPaletteRowState(p);
                if (next) |n| self.repaintPaletteRowState(n);
                self.cx.requestRedraw();
            }
            return .ignored;
        }
        if (event == .mouse_leave) {
            if (self.palette_hovered) |prev| {
                self.palette_hovered = null;
                self.repaintPaletteRowState(prev);
                self.cx.requestRedraw();
            }
            return .ignored;
        }
        if (event != .mouse_down or event.mouse_down.button != .left) return .ignored;
        const mouse = event.mouse_down;
        const index = self.paletteRowAt(mouse.x, mouse.y) orelse return .stop;
        self.palette.selected = index;
        _ = self.palette.handleKey(self.cx.allocator, .adopt);
        self.commitPaletteCommand(false);
        self.focus();
        return .stop;
    }

    /// 采纳（→）/执行（↵）面板当前选中命令。
    ///
    /// → 采纳到本地编辑器；↵ 校验并执行本地动作。不会发送远端 shell。
    fn commitPaletteCommand(self: *TerminalViewNode, executed: bool) void {
        const text = self.palette.adoptedText() orelse {
            self.closeCommandPalette();
            return;
        };
        self.local_editor.adopt(self.cx.allocator, text) catch return;
        applog.info(.ui, "@palette {s}: {s}", .{ if (executed) "execute" else "adopt", text });
        self.closeCommandPalette();
        const parsed = builtin_commands.parse(text);
        if (parsed == .invalid and parsed.invalid.reason == .missing_parameter) {
            // Selecting a parameterized command starts editing, not execution.
            _ = self.local_editor.insert(self.cx.allocator, " ") catch false;
        } else if (executed) self.executeLocalCommand();
        self.focus();
        self.renderLocalInput();
    }

    fn adoptUnknownCommand(self: *TerminalViewNode) void {
        const text = std.mem.concat(self.cx.allocator, u8, &.{ "@", self.palette.query.items }) catch return;
        defer self.cx.allocator.free(text);
        self.local_editor.adopt(self.cx.allocator, text) catch return;
        self.closeCommandPalette();
        self.executeLocalCommand();
        self.renderLocalInput();
    }

    fn executeLocalCommand(self: *TerminalViewNode) void {
        self.closeCommandPalette();
        self.setParameterThemePreview(null);
        self.active_command_record = null;
        const parsed = builtin_commands.parse(self.local_editor.text.items);
        switch (parsed) {
            .upload, .download, .socks, .forward, .sftp => if (self.terminal_surface != null and self.worker == null and (parsed == .socks or parsed == .forward or parsed == .sftp or !self.local_ssh_palette)) {
                self.showCommandMessage("此指令仅支持 SSH 会话，本地终端不支持文件传输、SFTP 或端口转发。");
                return;
            },
            .invalid => |invalid| {
                var buffer: [512]u8 = undefined;
                self.showCommandMessage(builtin_commands.invalidMessage(invalid.name, invalid.reason, &buffer));
                return;
            },
            .not_command => {
                self.showCommandMessage("未知内置指令；输入 @help 查看支持的命令。");
                self.local_editor.cancel();
                if (self.terminal_surface) |surface| if (self.trusted_lease != 0) self.requestTrusted(.end, "") catch |err| surface.showError(err);
                self.renderLocalInput();
                return;
            },
            else => {},
        }
        self.hideCommandMessage();
        if (self.worker != null or self.local_ssh_palette or self.clientCommandsOffline()) {
            self.executeLocalCommandChecked();
            return;
        }
        if (self.terminal_surface) |surface| {
            const snapshot = self.trusted_snapshot orelse {
                surface.showError(error.StaleEdit);
                return;
            };
            if (self.trusted_lease == 0 or snapshot.lease != self.trusted_lease or !snapshot.editable() or self.trusted_action != null) {
                surface.showError(error.StaleEdit);
                return;
            }
            self.requestTrusted(.end, "") catch |err| {
                surface.showError(err);
                return;
            };
            self.trusted_execute = true;
            return;
        }
        self.executeLocalCommandChecked();
    }
    fn executeLocalCommandChecked(self: *TerminalViewNode) void {
        const parsed = builtin_commands.parse(self.local_editor.text.items);
        // A snapshot retry keeps the original @log record and local input.
        if (!(parsed == .log and self.command_record_retry and self.active_command_record != null)) self.active_command_record = self.beginCommandRecord(self.local_editor.text.items);
        if (self.active_command_record == null and !self.clientCommandsOffline() and (self.terminal_surface != null or self.legacy_document != null)) {
            if (self.command_record_retry) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
            return;
        }
        // Display-only commands are intrinsically session-local. @sync must
        // reach the workspace observer for frozen group approval. Other commands use the
        // existing workspace observer (which owns cross-session actions).
        if (switch (parsed) {
            .timestamp, .log, .shell, .dots, .mark, .notify => true,
            else => false,
        }) {
            const applied = self.applyLocalCommand(parsed);
            if (!applied and parsed == .log and self.command_record_retry) return;
            if (applied and parsed != .shell and parsed != .log) {
                if (self.active_command_record) |id| if (self.commandRecordOwner()) |owner| {
                    var msg_buf: [192]u8 = undefined;
                    const message: []const u8 = switch (parsed) {
                        .timestamp => if (self.local_state.timestamp_gutter) "已开启时间戳" else "已关闭时间戳",
                        .log => "已打开会话历史",
                        .dots => @import("donation_qr.zig").hint,
                        .mark => |label| blk: {
                            const tag = if (label.len > 0) label else "时间线书签";
                            break :blk std.fmt.bufPrint(&msg_buf, "已记录本地时间线书签「{s}」（仅客户端可见，已同步至 @log 历史）", .{tag}) catch "已记录本地时间线书签";
                        },
                        .notify => |action| switch (action) {
                            .disable => "已关闭下一条命令的完成提醒",
                            .enable => |sec| if (sec) |s|
                                std.fmt.bufPrint(&msg_buf, "已为下一条命令启用耗时提醒（执行超过 {d} 秒完成时通知）", .{s}) catch "已启用耗时提醒"
                            else
                                "已为下一条命令启用完成提醒（执行结束后通知）",
                        },
                        else => "已执行",
                    };
                    _ = self.finishCommandRecord(owner, id, .success, message);
                };
            } else if (!applied) self.showCommandMessage(switch (parsed) {
                .log => "@log：当前没有可回放的历史记录。",
                .theme => "@theme：主题名称无效，可用 default、dark-pro、solarized-dark、dracula、catppuccin-mocha。",
                else => "内置指令执行失败。",
            });
            self.local_editor.cancel();
            self.renderLocalInput();
            self.cx.requestRedraw();
            return;
        }
        const observer = self.palette_observer orelse return;
        if (observer.on_command_from) |callback| callback(observer.context, self, self.local_editor.text.items, true) else observer.on_command(observer.context, self.local_editor.text.items, true);
        self.local_editor.cancel();
        self.renderLocalInput();
    }

    pub const CommandRecordState = @import("terminal_document.zig").State;
    pub fn transferService(self: *TerminalViewNode, owner: SessionHandle) !terminal_service.Service {
        const surface = self.terminal_surface orelse return error.TransferOwnerExpired;
        if (!surface.owner.eql(owner) or self.archive_read_only or self.isHistoryOpen()) return error.TransferOwnerExpired;
        return surface.service;
    }

    pub fn commandRecordOwner(self: *TerminalViewNode) ?SessionHandle {
        return if (self.terminal_surface) |surface| surface.owner else if (self.legacy_document) |doc| doc.owner else null;
    }
    pub fn beginCommandRecord(self: *TerminalViewNode, text: []const u8) ?u64 {
        self.command_record_retry = false;
        if (self.legacy_document) |doc| {
            self.selection.clear();
            const id = doc.begin(text, wallClockMs()) catch return null;
            _ = self.refreshLegacyDocument() catch false;
            return id;
        }
        const surface = self.terminal_surface orelse return null;
        surface.clearSelection();
        const id = surface.composite.begin(text, wallClockMs()) catch |err| {
            self.command_record_retry = err == error.WorkerBusy or err == error.StaleProjection or err == error.SnapshotUnavailable;
            if (!self.command_record_retry) surface.showError(err);
            return null;
        };
        surface.force_snapshot = true;
        self.cx.requestRedraw();
        return id;
    }
    pub fn updateUploadCommandRecord(self: *TerminalViewNode, owner: SessionHandle, id: u64, paths: []const []const u8) bool {
        const command = @import("builtin_commands.zig").uploadDisplayCommand(self.cx.allocator, paths) catch return false;
        defer self.cx.allocator.free(command);
        if (self.legacy_document) |doc| {
            doc.updatePendingCommand(owner, id, command) catch return false;
            _ = self.refreshLegacyDocument() catch false;
            return true;
        }
        const surface = self.terminal_surface orelse return false;
        surface.composite.updatePendingCommand(owner, id, command) catch return false;
        surface.force_snapshot = true;
        self.cx.requestRedraw();
        return true;
    }
    /// Owner and command identity are captured at dispatch, never at completion.
    pub fn finishCommandRecord(self: *TerminalViewNode, owner: SessionHandle, id: u64, state: CommandRecordState, text: []const u8) bool {
        if (self.legacy_document) |doc| {
            doc.finish(owner, id, state, text) catch return false;
            _ = self.refreshLegacyDocument() catch false;
            return true;
        }
        const surface = self.terminal_surface orelse return false;
        surface.composite.finish(owner, id, state, text) catch return false;
        surface.force_snapshot = true;
        self.cx.requestRedraw();
        return true;
    }
    /// Diagnostics are retained in the same document as the attempted command.
    pub fn showCommandMessage(self: *TerminalViewNode, text: []const u8) void {
        if (self.terminal_surface != null or self.legacy_document != null) {
            const id = self.active_command_record orelse if (self.local_editor.active) self.beginCommandRecord(self.local_editor.text.items) else null;
            self.active_command_record = id;
            if (id == null and self.command_record_retry) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
            if (id) |record| if (self.commandRecordOwner()) |owner| {
                _ = self.finishCommandRecord(owner, record, .failure, text);
            };
            return;
        }
        self.showInlineCommandMessage(text);
    }
    fn showInlineCommandMessage(self: *TerminalViewNode, text: []const u8) void {
        if (self.command_message_text == null) {
            const label = ui.text(self.cx, "", .{ .font_size = self.terminal_font_size, .color = app_theme.current().fg_1, .use_monospace_font = true, .wrap = .word }) catch return;
            label.setStyleInline(self.cx.allocator, .{ .position = .absolute, .z_index = 4, .hit_behavior = .pass_through });
            label.meta.ownership.meta.test_id = "terminal.command.output";
            self.root.appendChild(self.cx.allocator, label) catch return;
            self.command_message = label;
            self.command_message_text = label;
        }
        const label = self.command_message_text.?;
        label.setTextContent(self.cx.allocator, text) catch return;
        label.setDisplay(.flex);
        self.renderCommandMessage();
    }
    fn renderCommandMessage(self: *TerminalViewNode) void {
        const label = self.command_message_text orelse return;
        if (label.style.display == .none) return;
        const bounds = self.root.globalRect();
        const y = self.metrics.origin_y - bounds.y + @as(f32, @floatFromInt(self.frame_cursor.row + 1)) * self.metrics.cell_height;
        label.setStyleInline(self.cx.allocator, .{ .width = .{ .px = @max(1, bounds.w - 16) }, .height = .{ .fit = .{} }, .inset = .{ .left = .{ .px = 8 }, .top = .{ .px = @min(y, @max(0, bounds.h - self.metrics.cell_height * 2)) } } });
        label.markLayoutDirty();
        self.cx.requestRedraw();
    }
    fn hideCommandMessage(self: *TerminalViewNode) void {
        if (self.command_message) |label| label.setDisplay(.none);
    }

    pub fn cancelLocalCommand(self: *TerminalViewNode) void {
        self.command_record_retry = false;
        self.setParameterThemePreview(null);
        self.hideCommandMessage();
        self.local_editor.cancel();
        self.closeCommandPalette();
        self.renderLocalInput();
    }

    /// Programmatic entry used by interactive @help rows and Cmd+K commands.
    pub fn adoptCommandText(self: *TerminalViewNode, text: []const u8, execute_immediately: bool) void {
        self.closeCommandPalette();
        self.hideCommandMessage();
        self.local_editor.adopt(self.cx.allocator, text) catch return;
        const parsed = builtin_commands.parse(text);
        if (!execute_immediately and parsed == .invalid and parsed.invalid.reason == .missing_parameter) {
            _ = self.local_editor.insert(self.cx.allocator, " ") catch false;
        } else if (execute_immediately) {
            self.executeLocalCommand();
            return;
        }
        self.focus();
        self.renderLocalInput();
    }

    pub const ExtractedCommand = struct {
        text: []u8,
        lines: usize,
        command: []u8,
        exit_code: ?i32,
        pub fn deinit(self: *ExtractedCommand, allocator: std.mem.Allocator) void {
            allocator.free(self.text);
            allocator.free(self.command);
        }
    };

    /// Extracts the most recent recorded command and/or visible output from the live VT projection.
    pub fn extractLastCommandText(self: *TerminalViewNode, mode: builtin_commands.CopyMode, allocator: std.mem.Allocator) !?ExtractedCommand {
        const surface = self.terminal_surface orelse return null;
        const snapshot = surface.snapshot orelse return null;
        const hint_mod = @import("../ai/command_error_hint.zig");
        const cmds = self.recordingHistory().commands.items;
        const last_cmd_text: []const u8 = if (cmds.len > 0) (cmds[cmds.len - 1].command orelse "") else "";
        const last_exit: ?i32 = if (cmds.len > 0) cmds[cmds.len - 1].exit_code else null;

        const out_slice: []u8 = blk: {
            if (mode == .cmd) break :blk try allocator.dupe(u8, last_cmd_text);
            const preview = try hint_mod.outputPreview(allocator, &snapshot.projection);
            if (preview.len > 0) {
                if (mode == .out) break :blk preview;
                defer allocator.free(preview);
                if (last_cmd_text.len > 0) break :blk try std.fmt.allocPrint(allocator, "$ {s}\n{s}", .{ last_cmd_text, preview });
                break :blk try allocator.dupe(u8, preview);
            }
            allocator.free(preview);
            const full = try hint_mod.projectionText(allocator, &snapshot.projection, 32 * 1024);
            const trimmed = std.mem.trim(u8, full, " \t\r\n");
            if (trimmed.len == 0) {
                allocator.free(full);
                return null;
            }
            if (trimmed.len != full.len) {
                const owned = try allocator.dupe(u8, trimmed);
                allocator.free(full);
                break :blk owned;
            }
            break :blk full;
        };
        errdefer allocator.free(out_slice);
        if (out_slice.len == 0) {
            allocator.free(out_slice);
            return null;
        }
        var lines: usize = 1;
        for (out_slice) |b| if (b == '\n') {
            lines += 1;
        };
        const cmd_copy = try allocator.dupe(u8, last_cmd_text);
        return .{ .text = out_slice, .lines = lines, .command = cmd_copy, .exit_code = last_exit };
    }

    pub fn exportSessionText(self: *TerminalViewNode, format: builtin_commands.ExportFormat, title: []const u8, allocator: std.mem.Allocator) ![]u8 {
        const surface = self.terminal_surface orelse return error.SnapshotUnavailable;
        const snapshot = surface.snapshot orelse return error.SnapshotUnavailable;
        const text = try @import("../ai/command_error_hint.zig").projectionText(allocator, &snapshot.projection, 256 * 1024);
        if (format == .txt) return text;
        defer allocator.free(text);
        if (format == .cast) {
            const cols: u16 = if (self.frame_cols > 0) self.frame_cols else 120;
            const rows: u16 = if (self.frame_rows > 0) self.frame_rows else 36;
            const header_title = if (title.len > 0) title else "ZeroWork";
            const json_title = try std.json.Stringify.valueAlloc(allocator, header_title, .{});
            defer allocator.free(json_title);
            const json_text = try std.json.Stringify.valueAlloc(allocator, text, .{});
            defer allocator.free(json_text);
            return std.fmt.allocPrint(allocator, "{{\"version\":2,\"width\":{d},\"height\":{d},\"title\":{s}}}\n[0.0,\"o\",{s}]\n", .{ cols, rows, json_title, json_text });
        }
        return std.fmt.allocPrint(allocator, "# {s} — 终端会话导出\n\n```text\n{s}\n```\n", .{
            if (title.len > 0) title else "ZeroWork 会话",
            std.mem.trimEnd(u8, text, "\r\n"),
        });
    }

    fn requireBuiltinFileTarget(self: *TerminalViewNode) !void {
        const owner = self.commandRecordOwner() orelse return error.TransferTargetChanged;
        const service = if (self.terminal_surface) |surface| surface.service else try (self.worker orelse return error.TransferTargetChanged).terminalService();
        try @import("../host/terminal_execution.zig").requireConnectedFileTarget(owner, try service.executionSnapshot());
    }

    fn completeBuiltinParameter(self: *TerminalViewNode, reverse: bool) bool {
        if (std.mem.indexOfAny(u8, self.local_editor.text.items, " \t") == null) {
            const supported = for ([_][]const u8{
                "@up",    "@dl",    "@sftp", "@note",  "@copy",  "@new",   "@split",
                "@grp",   "@color", "@sync", "@ts",    "@history", "@notify", "@export",
                "@socks", "@fwd",   "@web",  "@theme", "@shell", "@help",
            }) |name| {
                if (std.mem.eql(u8, name, self.local_editor.text.items)) break true;
            } else false;
            if (!supported) return false;
            _ = self.local_editor.insert(self.cx.allocator, " ") catch return true;
        }
        const path = @import("builtin_completion.zig").State.path(self.local_editor.text.items) orelse return false;
        const end = std.mem.indexOfAny(u8, self.local_editor.text.items, " \t").?;
        const name = self.local_editor.text.items[0..end];
        const text = self.local_editor.text.items;
        const before_closing_quote = self.local_editor.caret + 1 == text.len and (text[self.local_editor.caret] == '"' or text[self.local_editor.caret] == '\'');
        if (self.local_editor.caret != text.len and !before_closing_quote) return true;
        const state = &self.builtin_completion;
        if (state.call != null or state.waiting_cwd) return true;
        if (state.applied) |applied| if (std.mem.eql(u8, applied, self.local_editor.text.items)) {
            // A uniquely completed directory is the next completion root.
            if (!(std.mem.endsWith(u8, path, "/") and !state.prefix_only)) {
                self.applyBuiltinCompletion(reverse, false);
                return true;
            }
        };
        state.deinit(self.cx.allocator);
        state.draft = self.cx.allocator.dupe(u8, self.local_editor.text.items) catch return true;
        if (std.mem.eql(u8, name, "@dl")) {
            if (self.worker == null) return true;
            self.builtin_cwd_requested = false;
            state.waiting_cwd = true;
            state.started_ms = wallClockMs();
            state.reverse = reverse;
            self.pollBuiltinCompletion();
            return true;
        }
        if (std.mem.eql(u8, name, "@up")) {
            state.candidates = @import("builtin_completion.zig").localPaths(self.cx.allocator, self.cx.io, path) catch {
                self.showInlineCommandMessage("无法读取本地目录，请检查路径后重试 Tab。");
                return true;
            };
        } else {
            var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
            defer arena.deinit();
            const choices: []const []const u8 = if (std.mem.eql(u8, name, "@shell")) &.{ "status", "attach" } else if (isToggleParameterCommand(name)) &.{ "on", "off" } else choices: {
                const observer = self.palette_observer orelse return false;
                const callback = observer.parameter_candidates orelse return false;
                break :choices callback(observer.context, name, arena.allocator()) catch return true;
            };
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(self.cx.allocator);
            for (choices) |value| {
                if (!std.mem.startsWith(u8, value, path)) continue;
                bytes.appendSlice(self.cx.allocator, value) catch return true;
                bytes.append(self.cx.allocator, 0) catch return true;
            }
            state.candidates = bytes.toOwnedSlice(self.cx.allocator) catch return true;
        }
        self.applyBuiltinCompletion(reverse, true);
        return true;
    }
    fn applyBuiltinCompletion(self: *TerminalViewNode, reverse: bool, common: bool) void {
        const next = (self.builtin_completion.next(self.cx.allocator, reverse, common) catch null) orelse return;
        defer self.cx.allocator.free(next);
        self.parameter_browsing = true;
        self.local_editor.adopt(self.cx.allocator, next) catch return;
        const path = @import("builtin_completion.zig").State.path(next) orelse "";
        if ((self.builtin_completion.prefix_only or std.mem.endsWith(u8, path, "/")) and next.len > 0 and (next[next.len - 1] == '"' or next[next.len - 1] == '\'')) self.local_editor.caret -= 1;
        self.hideCommandMessage();
        self.renderLocalInput();
    }
    /// Retryable hints stay beside the draft; a target the command can never
    /// reach is a finished attempt, recorded in the terminal stream.
    fn failBuiltinCompletion(self: *TerminalViewNode, err: anyerror) void {
        if (err == error.WorkerBusy) return self.showInlineCommandMessage("远程路径补全等待 SSH 状态超时，请重试 Tab。");
        if (self.terminal_surface == null and self.legacy_document == null) return self.showInlineCommandMessage(builtin_commands.transferFailure(err));
        self.active_command_record = null;
        self.hideCommandMessage();
        self.showCommandMessage(builtin_commands.transferFailure(err));
        self.local_editor.cancel();
        if (self.terminal_surface) |surface| if (self.trusted_lease != 0) self.requestTrusted(.end, "") catch |e| surface.showError(e);
        self.renderLocalInput();
    }
    fn retryBuiltinCompletion(self: *TerminalViewNode, err: anyerror) bool {
        if (err != error.WorkerBusy or wallClockMs() -| self.builtin_completion.started_ms >= 5000) return false;
        self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
        return true;
    }
    fn pollBuiltinCompletion(self: *TerminalViewNode) void {
        const state = &self.builtin_completion;
        if (state.waiting_cwd) {
            if (!self.local_editor.active or !std.mem.eql(u8, state.draft.?, self.local_editor.text.items)) {
                state.deinit(self.cx.allocator);
                return;
            }
            const worker = self.worker orelse return;
            self.requireBuiltinFileTarget() catch |err| {
                if (self.retryBuiltinCompletion(err)) return;
                state.deinit(self.cx.allocator);
                self.failBuiltinCompletion(err);
                return;
            };
            if (!self.builtin_cwd_requested) {
                // A busy target check accepted no cwd probe. Keep the original
                // draft until a later frame can validate and submit it once.
                worker.requestCurrentDirectory() catch |err| {
                    if (self.retryBuiltinCompletion(err)) return;
                    state.deinit(self.cx.allocator);
                    self.showInlineCommandMessage("暂时无法读取远程目录，请重试 Tab。");
                    return;
                };
                self.builtin_cwd_requested = true;
            }
            const path = @import("builtin_completion.zig").State.path(state.draft.?) orelse return;
            state.call = worker.completeRemotePath(path) catch |err| {
                if ((err == error.CurrentDirectoryUnavailable or err == error.WorkerBusy) and wallClockMs() -| state.started_ms < 5000) {
                    self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                    return;
                }
                state.waiting_cwd = false;
                self.showInlineCommandMessage("无法补全远程路径，请在终端空闲时重试 Tab。");
                return;
            };
            state.waiting_cwd = false;
        }
        const call = state.call orelse return;
        if (!state.consumed) {
            const result = call.bridge.poll(call.handle) orelse {
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                return;
            };
            const target_current = target: {
                self.requireBuiltinFileTarget() catch |err| {
                    // poll borrows stable result bytes until closeCall. A
                    // transient lock miss must not retire this original call.
                    if (self.retryBuiltinCompletion(err)) return;
                    self.failBuiltinCompletion(err);
                    break :target false;
                };
                break :target true;
            };
            state.consumed = true;
            if (target_current and self.local_editor.active and std.mem.eql(u8, state.draft.?, self.local_editor.text.items)) {
                if (result.status == .completed and result.exit_code == 0 and !result.truncated) {
                    state.candidates = self.cx.allocator.dupe(u8, result.stdout) catch null;
                    self.applyBuiltinCompletion(state.reverse, true);
                } else self.showInlineCommandMessage("远程路径补全失败，请检查目录权限后重试 Tab。");
            }
        }
        if ((call.bridge.closeCall(call.handle) catch .releasing) == .released) state.call = null else self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
    }

    fn isToggleParameterCommand(name: []const u8) bool {
        for ([_][]const u8{ "@sync", "@ts", "@socks", "@history" }) |command| if (std.mem.eql(u8, name, command)) return true;
        return false;
    }

    fn isPaletteSpaceCommand(query: []const u8) bool {
        for ([_][]const u8{
            "up",    "dl",     "sftp",   "note",  "copy", "new",  "split",
            "grp",   "color",  "sync",   "ts",    "history", "mark", "notify",
            "export", "socks", "fwd",    "web",   "theme",   "shell", "help",
        }) |command| if (std.mem.eql(u8, query, command)) return true;
        return false;
    }

    fn setParameterThemePreview(self: *TerminalViewNode, id: ?[]const u8) void {
        if (id == null and self.parameter_previewed_theme == null) return;
        if (id != null and self.parameter_previewed_theme != null and std.mem.eql(u8, id.?, self.parameter_previewed_theme.?)) return;
        if (self.parameter_previewed_theme) |old| {
            self.cx.allocator.free(old);
            self.parameter_previewed_theme = null;
        }
        if (id) |name| self.parameter_previewed_theme = self.cx.allocator.dupe(u8, name) catch null;
        if (self.palette_observer) |observer| {
            if (observer.preview_theme) |callback| callback(observer.context, self.parameter_previewed_theme);
        }
    }

    fn parameterCommand(self: *TerminalViewNode) ?[]const u8 {
        if (!self.local_editor.active) return null;
        const text = self.local_editor.text.items;
        const end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
        const name = text[0..end];
        if (isToggleParameterCommand(name)) return name;
        for ([_][]const u8{
            "@new",    "@split", "@theme", "@grp", "@shell", "@copy",
            "@note",   "@color", "@notify", "@export", "@fwd", "@web",
            "@help",
        }) |command| if (std.mem.eql(u8, name, command)) return name;
        if ((std.mem.eql(u8, name, "@up") or std.mem.eql(u8, name, "@dl")) and self.builtin_completion.candidates != null) return name;
        return null;
    }

    fn parameterHeaderTitle(name: []const u8) []const u8 {
        if (std.mem.eql(u8, name, "@theme")) return "全局主题";
        if (std.mem.eql(u8, name, "@dl")) return "远端路径补全";
        if (std.mem.eql(u8, name, "@up")) return "本地路径补全";
        if (std.mem.eql(u8, name, "@split")) return "分栏目标";
        if (std.mem.eql(u8, name, "@new")) return "新建会话目标";
        if (std.mem.eql(u8, name, "@socks")) return "SOCKS5 动态转发";
        if (std.mem.eql(u8, name, "@fwd")) return "端口转发";
        if (std.mem.eql(u8, name, "@color")) return "页签色标";
        if (std.mem.eql(u8, name, "@grp")) return "终端组";
        if (std.mem.eql(u8, name, "@copy")) return "复制范围";
        if (std.mem.eql(u8, name, "@note")) return "离线笔记";
        if (std.mem.eql(u8, name, "@notify")) return "耗时提醒阈值";
        if (std.mem.eql(u8, name, "@export")) return "导出格式";
        if (std.mem.eql(u8, name, "@web")) return "内置 Web";
        if (std.mem.eql(u8, name, "@shell")) return "Shell 层级";
        if (std.mem.eql(u8, name, "@help")) return "指令用法";
        return name;
    }

    const ParameterClick = struct {
        view: *TerminalViewNode,
        index: usize,
        fn click(self: *@This()) void {
            self.view.acceptParameter(self.index, true);
        }
    };

    fn parameterPointer(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw orelse return .ignored));
        if (event != .scroll) return .ignored;
        const scroll = self.parameter_scroll orelse return .ignored;
        const wheel = event.scroll;
        const rect = scroll.container.globalRect();
        const inside = wheel.x >= rect.x and wheel.x < rect.x + rect.w and wheel.y >= rect.y and wheel.y < rect.y + rect.h;
        if (!inside) {
            if (scroll.container.behavior.events.on_event_capture) |capture| {
                _ = capture(.{ .scroll = wheel }, scroll.container.behavior.events.capture_context);
            }
            return .stop;
        }
        return .ignored;
    }

    fn formatParameterDraft(a: std.mem.Allocator, cmd: []const u8, value: []const u8) ![]u8 {
        const already_compound = (std.mem.eql(u8, cmd, "@socks") and std.mem.startsWith(u8, value, "on ")) or
            (std.mem.eql(u8, cmd, "@fwd") and std.mem.startsWith(u8, value, "-")) or
            (std.mem.eql(u8, cmd, "@split") and (std.mem.startsWith(u8, value, "v ") or std.mem.startsWith(u8, value, "h ")));
        const needs_quotes = !already_compound and std.mem.indexOfAny(u8, value, " \t") != null;
        if (!needs_quotes) return std.fmt.allocPrint(a, "{s} {s}", .{ cmd, value });
        const delimiter: u8 = if (std.mem.indexOfScalar(u8, value, '"') == null) '"' else '\'';
        if (std.mem.indexOfScalar(u8, value, delimiter) != null) return error.UnsupportedPathQuotes;
        return std.fmt.allocPrint(a, "{s} {c}{s}{c}", .{ cmd, delimiter, value, delimiter });
    }

    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        for (0..haystack.len - needle.len + 1) |i| {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn candidateMatchesFilter(cmd: []const u8, candidate: []const u8, filter: []const u8) bool {
        if (filter.len == 0) return true;
        if (containsIgnoreCase(candidate, filter)) return true;
        if ((std.mem.eql(u8, cmd, "@new") or std.mem.eql(u8, cmd, "@split")) and std.mem.eql(u8, candidate, "本地终端") and filter.len <= "local".len and std.ascii.eqlIgnoreCase("local"[0..filter.len], filter)) return true;
        return false;
    }

    fn acceptParameter(self: *TerminalViewNode, index: usize, from_click: bool) void {
        const name = self.parameterCommand() orelse return;
        if (index >= self.parameter_items.items.len) return;
        const value = self.parameter_items.items[index];
        const next = formatParameterDraft(self.cx.allocator, name, value) catch return;
        defer self.cx.allocator.free(next);
        self.parameter_browsing = true;
        self.parameter_selected = index;
        self.local_editor.adopt(self.cx.allocator, next) catch return;
        self.hideCommandMessage();
        if (std.mem.eql(u8, name, "@theme") and !from_click) {
            self.setParameterThemePreview(value);
        }
        const keep_editing = isToggleParameterCommand(name) or
            std.mem.eql(u8, name, "@up") or std.mem.eql(u8, name, "@dl") or
            (std.mem.eql(u8, name, "@note") and std.mem.eql(u8, value, "save")) or
            (std.mem.eql(u8, name, "@fwd") and std.mem.endsWith(u8, value, " "));
        if (from_click and !keep_editing) {
            self.parameter_browsing = false;
            self.executeLocalCommand();
        } else {
            if (from_click and std.mem.eql(u8, name, "@note") and std.mem.eql(u8, value, "save")) {
                _ = self.local_editor.insert(self.cx.allocator, " ") catch false;
            }
            self.renderLocalInput();
        }
        self.focus();
    }

    fn stepParameterCandidate(self: *TerminalViewNode, up: bool) bool {
        if (self.parameterCommand() == null or self.parameter_items.items.len == 0) return false;
        const count = self.parameter_items.items.len;
        const next_index = if (!self.parameter_browsing)
            (if (up) count - 1 else 0)
        else if (up)
            (self.parameter_selected + count - 1) % count
        else
            (self.parameter_selected + 1) % count;
        self.acceptParameter(next_index, false);
        if (self.parameter_scroll) |scroll| {
            ui.widgets.scrollRectIntoView(scroll.state, scroll.content, @as(f32, @floatFromInt(next_index)) * overlay_styles.param_row_pitch, overlay_styles.param_row_height, .nearest);
        }
        return true;
    }

    fn clearParameterRows(self: *TerminalViewNode) void {
        if (self.parameter_rows_box) |box| {
            for (self.parameter_rows.items) |row| {
                self.cx.detachChild(box, row);
                self.cx.destroyDetached(row);
            }
        }
        self.parameter_rows.clearRetainingCapacity();
        for (self.parameter_items.items) |item| self.cx.allocator.free(item);
        self.parameter_items.clearRetainingCapacity();
        if (self.parameter_scope) |scope| {
            scope.dispose();
            self.parameter_scope = null;
        }
    }

    fn ensureParameterPanel(self: *TerminalViewNode) bool {
        if (self.parameter_panel != null) return true;
        const c = app_theme.current();
        const panel = ui.box(self.cx, overlay_styles.parameterPanel(), .{}) catch return false;
        panel.meta.ownership.meta.test_id = "terminal.parameters";
        @import("floating_input.zig").protect(self.cx, panel);
        panel.behavior.events.capture_context = @ptrCast(self);
        panel.behavior.events.on_event_capture = parameterPointer;

        const header = ui.box(self.cx, overlay_styles.parameterHeader(), .{}) catch return false;
        const h_icon = ui.iconTint(self.cx, ui.icons.command, c.accent, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }) catch return false;
        const h_title = ui.text(self.cx, "", overlay_styles.catalogueTitle()) catch return false;
        h_title.setStyleInline(self.cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0 });
        const h_badge = ui.text(self.cx, "", overlay_styles.catalogueSubtitle()) catch return false;
        h_badge.setStyleInline(self.cx.allocator, .{ .flex_shrink = 0 });
        header.appendChild(self.cx.allocator, h_icon) catch return false;
        header.appendChild(self.cx.allocator, h_title) catch return false;
        header.appendChild(self.cx.allocator, h_badge) catch return false;
        panel.appendChild(self.cx.allocator, header) catch return false;

        const scroll = ui.widgets.ScrollArea(.{ .height = 200, .direction = .vertical }).mount(self.palette_scope, self.cx) catch return false;
        @import("ai_card_scroll.zig").containVertical(scroll);
        scroll.container.setStyleInline(self.cx.allocator, .{ .width = .fill(), .flex_shrink = 0, .min_width = 0, .min_height = 0, .overflow_hidden = true, .composited_group = true });
        scroll.container.meta.ownership.meta.test_id = "terminal.parameters.rows";
        scroll.content.setStyleInline(self.cx.allocator, .{ .width = .fill(), .direction = .column, .gap = overlay_styles.param_row_gap, .padding = .{ .right = 4 }, .flex_shrink = 0, .will_change_transform = false });
        panel.appendChild(self.cx.allocator, scroll.container) catch return false;

        const footer = ui.box(self.cx, overlay_styles.parameterFooter(), .{}) catch return false;
        const hint = ui.text(self.cx, "↑↓ 选择 · ↵ 执行", .{ .font_size = 10, .color = c.fg_2, .selectable = false }) catch return false;
        footer.appendChild(self.cx.allocator, hint) catch return false;
        panel.appendChild(self.cx.allocator, footer) catch return false;

        self.root.appendChild(self.cx.allocator, panel) catch return false;
        self.parameter_panel = panel;
        self.parameter_header_icon = h_icon;
        self.parameter_header_title = h_title;
        self.parameter_header_badge = h_badge;
        self.parameter_scroll = scroll;
        self.parameter_rows_box = scroll.content;
        self.parameter_hint = hint;
        return true;
    }

    fn renderParameterCandidates(self: *TerminalViewNode) void {
        const name = self.parameterCommand() orelse {
            self.parameter_browsing = false;
            self.parameter_render_hash = 0;
            self.setParameterThemePreview(null);
            if (self.parameter_panel) |panel| hideOverlay(panel, &self.parameter_cache);
            return;
        };
        if (!self.ensureParameterPanel()) return;

        const text = self.local_editor.text.items;
        const end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
        const raw_arg = if (end < text.len) std.mem.trim(u8, text[end + 1 ..], " \t") else "";
        const unquoted = std.mem.trim(u8, raw_arg, "\"'");
        if (!self.parameter_browsing) {
            self.parameter_filter.clearRetainingCapacity();
            self.parameter_filter.appendSlice(self.cx.allocator, unquoted) catch {};
        }
        const filter = self.parameter_filter.items;

        var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        const is_path_cmd = std.mem.eql(u8, name, "@up") or std.mem.eql(u8, name, "@dl");
        const raw_choices: []const []const u8 = if (is_path_cmd) blk: {
            var paths: std.ArrayList([]const u8) = .empty;
            if (self.builtin_completion.candidates) |bytes| {
                var tok = std.mem.tokenizeScalar(u8, bytes, 0);
                while (tok.next()) |entry| {
                    if (paths.items.len >= 48) break;
                    paths.append(aa, entry) catch break;
                }
            }
            break :blk paths.items;
        } else if (std.mem.eql(u8, name, "@socks"))
            &.{ "off", "on 1080", "on 7890", "on" }
        else if (isToggleParameterCommand(name))
            &.{ "on", "off" }
        else if (std.mem.eql(u8, name, "@shell"))
            &.{ "status", "attach" }
        else if (std.mem.eql(u8, name, "@copy"))
            &.{ "out", "cmd", "all" }
        else if (std.mem.eql(u8, name, "@note"))
            &.{ "save" }
        else if (std.mem.eql(u8, name, "@notify"))
            &.{ "15", "30", "60", "off" }
        else if (std.mem.eql(u8, name, "@export"))
            &.{ "md", "txt", "cast" }
        else if (std.mem.eql(u8, name, "@fwd"))
            &.{ "ls", "stop", "-D 1080", "-L " }
        else if (std.mem.eql(u8, name, "@color"))
            &.{ "淡紫", "靛蓝", "天蓝", "青色", "绿色", "草绿", "金色", "橙色", "红色", "粉色", "紫色", "灰蓝", "clear" }
        else if (std.mem.eql(u8, name, "@help")) blk: {
            var names: std.ArrayList([]const u8) = .empty;
            for (builtin_commands.catalog) |entry| {
                if (entry.name.len > 1 and !std.mem.eql(u8, entry.name, "@@")) names.append(aa, entry.name[1..]) catch break;
            }
            break :blk names.items;
        } else blk: {
            if (self.palette_observer) |observer| {
                if (observer.parameter_candidates) |callback| {
                    break :blk callback(observer.context, name, aa) catch &.{};
                }
            }
            break :blk if (std.mem.eql(u8, name, "@new") or std.mem.eql(u8, name, "@split")) &.{ "本地终端", "--pick" } else &.{};
        };

        var filtered: std.ArrayList([]const u8) = .empty;
        for (raw_choices) |item| {
            if (candidateMatchesFilter(name, item, filter)) filtered.append(aa, item) catch {};
        }

        const c = app_theme.current();
        const active_theme = if (std.mem.eql(u8, name, "@theme")) blk: {
            if (self.palette_observer) |observer| {
                if (observer.current_theme) |callback| break :blk callback(observer.context);
            }
            break :blk null;
        } else null;
        var status_buf: [64]u8 = undefined;
        const header_badge_text: []const u8 = if (std.mem.eql(u8, name, "@theme"))
            "实时预览"
        else if (std.mem.eql(u8, name, "@dl"))
            "远端路径"
        else if (std.mem.eql(u8, name, "@up"))
            "本地路径"
        else if (self.commandStatusLabel(name, &status_buf)) |s|
            s
        else
            "";

        var hash = std.hash.Wyhash.init(0);
        hash.update(name);
        hash.update(header_badge_text);
        if (active_theme) |t| hash.update(t);
        std.hash.autoHash(&hash, c);
        std.hash.autoHash(&hash, self.parameter_browsing);
        for (filtered.items) |item| {
            hash.update(item);
            hash.update(&.{0});
        }
        var selected_index: ?usize = null;
        for (filtered.items, 0..) |item, i| {
            if (self.parameter_browsing and i == self.parameter_selected) {
                selected_index = i;
                break;
            }
            if (unquoted.len > 0 and std.mem.eql(u8, item, unquoted)) {
                selected_index = i;
                break;
            }
        }
        std.hash.autoHash(&hash, selected_index);
        const stamp = hash.final();

        if (stamp != self.parameter_render_hash) {
            self.parameter_render_hash = stamp;
            self.clearParameterRows();
            self.parameter_scope = self.palette_scope.childScope() catch null;
            const rows_box = self.parameter_rows_box.?;
            const row_scope = self.parameter_scope orelse self.palette_scope;

            if (self.parameter_header_icon) |h_icon| {
                const asset = command_icons.forCommand(name);
                if (asset.icon_id) |icon_id| if (asset.pickRep(14)) |rep| {
                    h_icon.setIcon(.{ .icon_id = icon_id, .rep = rep, .tint = c.accent });
                };
            }
            if (self.parameter_header_title) |h_title| {
                h_title.setTextContent(self.cx.allocator, parameterHeaderTitle(name)) catch {};
                h_title.setTextColor(c.fg_1);
            }
            if (self.parameter_header_badge) |h_badge| {
                h_badge.setTextContent(self.cx.allocator, header_badge_text) catch {};
                h_badge.setTextColor(if (std.mem.startsWith(u8, header_badge_text, "● ")) c.accent_ink else c.fg_3);
            }

            if (filtered.items.len == 0) {
                const empty = ui.text(self.cx, "无匹配候选项", .{ .font_size = 11, .color = c.fg_2, .selectable = false }) catch return;
                empty.setStyleInline(self.cx.allocator, .{ .padding = .{ .left = 6, .top = 6, .bottom = 6 } });
                rows_box.appendChild(self.cx.allocator, empty) catch {};
                self.parameter_rows.append(self.cx.allocator, empty) catch {};
            } else {
                const is_theme = std.mem.eql(u8, name, "@theme");
                const is_host = std.mem.eql(u8, name, "@new") or std.mem.eql(u8, name, "@split");
                const is_color = std.mem.eql(u8, name, "@color");
                for (filtered.items) |item| {
                    const owned = self.cx.allocator.dupe(u8, item) catch continue;
                    self.parameter_items.append(self.cx.allocator, owned) catch {
                        self.cx.allocator.free(owned);
                        continue;
                    };
                    const row_index = self.parameter_items.items.len - 1;
                    const caption: []const u8 = if (std.mem.eql(u8, name, "@socks"))
                        (if (std.mem.eql(u8, item, "off")) "off · 停止当前转发" else if (std.mem.eql(u8, item, "on 1080")) "on 1080 · 常用本地端口" else if (std.mem.eql(u8, item, "on 7890")) "on 7890 · 代理端口" else "on · 自动分配空闲端口")
                    else if (isToggleParameterCommand(name))
                        (if (std.mem.eql(u8, item, "on")) "on · 开启" else "off · 关闭")
                    else if (std.mem.eql(u8, name, "@copy"))
                        (if (std.mem.eql(u8, item, "out")) "out · 复制最近输出" else if (std.mem.eql(u8, item, "cmd")) "cmd · 复制最近命令" else "all · 复制命令与输出")
                    else if (std.mem.eql(u8, name, "@note") and std.mem.eql(u8, item, "save"))
                        "save · 摘录最近输出至笔记"
                    else if (std.mem.eql(u8, name, "@export"))
                        (if (std.mem.eql(u8, item, "md")) "md · Markdown 报告" else if (std.mem.eql(u8, item, "txt")) "txt · 纯文本输出" else "cast · Asciinema 录制")
                    else if (std.mem.eql(u8, name, "@notify"))
                        (if (std.mem.eql(u8, item, "off")) "off · 关闭耗时提醒" else if (std.mem.eql(u8, item, "15")) "15 · 超过 15 秒完成提醒" else if (std.mem.eql(u8, item, "30")) "30 · 超过 30 秒完成提醒" else "60 · 超过 60 秒完成提醒")
                    else if (std.mem.eql(u8, name, "@fwd"))
                        (if (std.mem.eql(u8, item, "ls")) "ls · 打开端口转发详情" else if (std.mem.eql(u8, item, "stop")) "stop · 停止当前会话转发" else if (std.mem.eql(u8, item, "-D 1080")) "-D 1080 · 动态 SOCKS5 转发" else "-L · 本地端口映射")
                    else if (std.mem.eql(u8, name, "@color") and std.mem.eql(u8, item, "clear"))
                        "clear · 清除页签色标"
                    else if (is_host and std.mem.eql(u8, item, "--pick"))
                        "--pick · 打开选择器"
                    else
                        item;

                    const click = row_scope.createState(ParameterClick, .{ .view = self, .index = row_index }) catch continue;
                    const selected = if (selected_index) |s| s == row_index else false;
                    const button = ui.widgets.Button(.{
                        .variant = .ghost,
                        .a11y_label = caption,
                        .base_style = @as(ui.BoxStyle, .{
                            .width = .fill(),
                            .height = .{ .px = overlay_styles.param_row_height },
                            .direction = .row,
                            .align_items = .center,
                            .justify = .start,
                            .gap = 8,
                            .padding = .{ .left = 8, .right = 8 },
                            .border = .{ .radius = 7 },
                            .flex_shrink = 0,
                            .background = if (selected) overlay_styles.rowBackground(true) else ui.Color.TRANSPARENT,
                        }),
                        .hover_style = .{ .background = app_theme.states().hover },
                        .on_click = self.cx.on(ParameterClick, click, ParameterClick.click),
                    }).mount(row_scope, self.cx) catch continue;
                    for (button.children.items) |child| child.setDisplay(.none);

                    if (is_theme) {
                        if (self.palette_observer) |observer| {
                            if (observer.theme_card) |builder| {
                                if (builder(observer.context, self.cx, item)) |card| {
                                    button.appendChild(self.cx.allocator, card) catch {};
                                } else |_| {}
                            }
                        }
                    } else if (is_color) {
                        if (colorPresetHex(item)) |hex| {
                            const dot = ui.box(self.cx, .{
                                .width = .{ .px = 10 },
                                .height = .{ .px = 10 },
                                .background = ui.Color.hex(@truncate(hex)),
                                .border = .{ .radius = 5 },
                                .flex_shrink = 0,
                            }, .{}) catch null;
                            if (dot) |d| button.appendChild(self.cx.allocator, d) catch {};
                        }
                    } else if (is_path_cmd) {
                        const is_dir = std.mem.endsWith(u8, item, "/");
                        const ic = ui.iconTint(self.cx, if (is_dir) ui.icons.folder else ui.icons.file_text, if (is_dir or selected) c.accent_ink else c.fg_2, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }) catch null;
                        if (ic) |node| button.appendChild(self.cx.allocator, node) catch {};
                    } else if (is_host) {
                        const asset = if (std.mem.eql(u8, item, "本地终端")) ui.icons.terminal else if (std.mem.eql(u8, item, "--pick")) ui.icons.search else ui.icons.server;
                        const ic = ui.iconTint(self.cx, asset, if (selected) c.accent_ink else c.fg_2, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }) catch null;
                        if (ic) |node| button.appendChild(self.cx.allocator, node) catch {};
                    }

                    const label_node = ui.text(self.cx, caption, .{
                        .font_size = 11.5,
                        .font_weight = if (selected) 600 else 450,
                        .color = c.fg_1,
                        .use_monospace_font = is_path_cmd,
                        .selectable = false,
                        .text_overflow = .ellipsis,
                    }) catch continue;
                    label_node.setStyleInline(self.cx.allocator, .{ .width = .{ .grow = .{ .min = 0 } }, .min_width = 0 });
                    button.appendChild(self.cx.allocator, label_node) catch {};

                    if (is_theme and active_theme != null and std.ascii.eqlIgnoreCase(active_theme.?, item)) {
                        const cur = ui.box(self.cx, overlay_styles.statePill(true), .{}) catch null;
                        if (cur) |pill_node| {
                            if (ui.text(self.cx, "当前", overlay_styles.statePillText(true))) |t| {
                                pill_node.appendChild(self.cx.allocator, t) catch {};
                            } else |_| {}
                            button.appendChild(self.cx.allocator, pill_node) catch {};
                        }
                    } else if (is_host) {
                        var detail_buf: [96]u8 = undefined;
                        if (self.palette_observer) |observer| if (observer.host_detail) |callback| {
                            if (callback(observer.context, item, &detail_buf)) |sub| {
                                if (ui.text(self.cx, sub, .{ .font_size = 10, .color = c.fg_3, .use_monospace_font = true, .selectable = false, .text_overflow = .ellipsis })) |sub_node| {
                                    sub_node.setStyleInline(self.cx.allocator, .{ .flex_shrink = 0 });
                                    button.appendChild(self.cx.allocator, sub_node) catch {};
                                } else |_| {}
                            }
                        };
                    }

                    self.parameter_rows.append(self.cx.allocator, button) catch continue;
                    rows_box.appendChild(self.cx.allocator, button) catch continue;
                }
            }
            if (self.parameter_hint) |hint| {
                const hint_text = if (std.mem.eql(u8, name, "@theme"))
                    "↑↓ 实时预览 · ↵ 应用主题 · Esc 还原"
                else if (is_path_cmd)
                    "Tab 补全公共前缀 · ↑↓ 选择 · ↵ 确认"
                else if (isToggleParameterCommand(name))
                    "Tab / ↑↓ 切换 · ↵ 执行"
                else
                    "↑↓ / Tab 选择 · 点击或 ↵ 执行";
                hint.setTextContent(self.cx.allocator, hint_text) catch {};
                hint.setTextColor(c.fg_2);
            }
            if (self.parameter_scroll) |scroll| {
                const count = self.parameter_items.items.len;
                scroll.state.content_height = if (count == 0) 28 else @as(f32, @floatFromInt(count)) * overlay_styles.param_row_pitch - overlay_styles.param_row_gap;
                if (selected_index) |s| {
                    self.parameter_selected = s;
                    ui.widgets.scrollRectIntoView(scroll.state, scroll.content, @as(f32, @floatFromInt(s)) * overlay_styles.param_row_pitch, overlay_styles.param_row_height, .nearest);
                } else {
                    self.parameter_selected = 0;
                    ui.widgets.scroll_area.setScrollY(scroll.state, scroll.content, 0);
                }
            }
        }

        const panel = self.parameter_panel.?;
        const bounds = self.root.globalRect();
        const panel_w = @min(overlay_styles.param_width, @max(@as(f32, 180), bounds.w - 16));
        const visible_rows: f32 = @floatFromInt(@min(self.parameter_items.items.len, 6));
        const rows_h: f32 = if (self.parameter_items.items.len == 0) 28 else visible_rows * overlay_styles.param_row_pitch - overlay_styles.param_row_gap;
        const chrome_h: f32 = 20 + 10 + overlay_styles.param_header_height + overlay_styles.param_footer_height;
        const panel_h = rows_h + chrome_h;
        if (self.parameter_scroll) |scroll| {
            if (scroll.state.viewport_height != rows_h) {
                scroll.container.style.height = .{ .px = rows_h };
                scroll.container.markLayoutDirty();
                scroll.state.viewport_height = rows_h;
            }
        }
        const left = std.math.clamp(self.local_input_cache.x, 8, @max(8, bounds.w - panel_w - 8));
        const top = if (self.local_input_cache.y >= panel_h + 6) self.local_input_cache.y - panel_h - 6 else @min(@max(0, bounds.h - panel_h - 4), self.local_input_cache.y + self.cell_height + 6);
        const next: OverlayCache = .{ .placed = true, .x = left, .y = @max(0, top), .w = panel_w, .h = panel_h };
        if (std.meta.eql(self.parameter_cache, next) and std.meta.eql(self.parameter_color, @as(?ui.Color, c.overlay))) return;
        self.parameter_cache = next;
        self.parameter_color = c.overlay;
        panel.setStyleInline(self.cx.allocator, .{
            .inset = .{ .left = .{ .px = left }, .top = .{ .px = next.y } },
            .width = .{ .px = panel_w },
            .height = .{ .px = panel_h },
            .background = @import("search_glass.zig").readableCoat(c.overlay, 220),
            .glass = app_theme.popoverGlass(),
            .border = .{ .width = app_theme.glassRimWidth(), .color = app_theme.glassRim(), .radius = app_theme.radius.popover },
            .shadow = app_theme.floatingPaneShadow(),
        });
        panel.setDisplay(.flex);
    }

    pub fn colorPresetHex(name: []const u8) ?u32 {
        const cp = @import("color_palette.zig");
        const zh = [_][]const u8{ "淡紫", "靛蓝", "天蓝", "青色", "绿色", "草绿", "金色", "橙色", "红色", "粉色", "紫色", "灰蓝" };
        const en = [_][]const u8{ "lavender", "indigo", "sky", "teal", "green", "lime", "gold", "orange", "red", "pink", "purple", "gray" };
        for (zh, en, cp.colors) |z, e, col| {
            if (std.mem.eql(u8, name, z) or std.ascii.eqlIgnoreCase(name, e)) return col;
        }
        if (name.len == 7 and name[0] == '#') {
            return std.fmt.parseInt(u32, name[1..], 16) catch null;
        }
        return null;
    }

    fn localInputAdvance(self: *TerminalViewNode, bytes: []const u8) f32 {
        const text = self.local_input_node.getText() orelse return 0;
        const style = self.local_input_node.resolveInheritedTextStyle();
        const size = style.font_size orelse text.font_size;
        const weight = style.font_weight orelse text.font_weight;
        if (self.cx.text.font_props_measure_fn) |measure| if (self.cx.text.font_resolve_ctx) |context| {
            if (measure(context, bytes, size, weight, text.use_italic_font, text.use_monospace_font, text.font_family, text.use_symbols_font, text.monospace_char_width, text.font_ligatures)) |width| return width;
        };
        const ascii = for (bytes) |byte| {
            if (byte >= 0x80) break false;
        } else true;
        if (ascii and text.monospace_char_width > 0) return @as(f32, @floatFromInt(bytes.len)) * text.monospace_char_width;
        const run = self.cx.text.shapeText(.{ .text = bytes, .font_family = "system", .font_family_id = text.font_family, .font_size = size, .font_weight = weight, .use_monospace = text.use_monospace_font, .use_italic = text.use_italic_font, .font_ligatures = text.font_ligatures }) catch return @as(f32, @floatFromInt(displayCellWidth(bytes))) * self.metrics.cell_width;
        return run.total_advance;
    }

    fn localInputCaretAdvance(self: *TerminalViewNode) f32 {
        if (self.local_editor.active) return self.localInputAdvance(self.local_editor.text.items[0..self.local_editor.caret]);
        if (self.palette.isOpen()) return self.localInputAdvance("@") + self.localInputAdvance(self.palette.query.items);
        return 0;
    }

    fn renderLocalInput(self: *TerminalViewNode) void {
        defer self.renderParameterCandidates();
        if (self.terminal_surface) |surface| surface.setCommandCaret(self.localInputCaretAdvance());
        if (!self.local_editor.active and !self.palette.isOpen()) {
            self.local_ssh_palette = false;
            self.setParameterThemePreview(null);
            // Inline hints belong to the draft; never leave them over output.
            if (self.terminal_surface != null or self.legacy_document != null) self.hideCommandMessage();
            const visible = self.local_input_node.style.display != .none;
            hideOverlay(self.local_input_node, &self.local_input_cache);
            if (visible) {
                self.local_input_node.setDisplay(.none);
                if (!self.completion.state.menu_open) hideOverlay(self.ghost_node, &self.ghost_cache);
                self.cx.requestRedraw();
            }
            return;
        }
        const composition = self.preedit orelse "";
        const display = if (self.local_editor.active)
            std.mem.concat(self.cx.allocator, u8, &.{ self.local_editor.text.items[0..self.local_editor.caret], composition, self.local_editor.text.items[self.local_editor.caret..] }) catch return
        else
            std.mem.concat(self.cx.allocator, u8, &.{ "@", self.palette.query.items, composition }) catch return;
        defer self.cx.allocator.free(display);
        const content_changed = if (self.local_input_node.getText()) |props| !std.mem.eql(u8, props.content, display) else true;
        if (content_changed) self.local_input_node.setTextContent(self.cx.allocator, display) catch return;

        // Multi-span inline syntax coloring & ghost parameter template when editing local commands.
        const c = app_theme.current();
        const analysis = builtin_commands.analyzeInline(display);
        if (self.local_input_node.getText()) |old| {
            var props = old;
            const tokens = analysis.slice();
            if (tokens.len > 0 and composition.len == 0) {
                if (self.cx.allocator.alloc(ui.types.TextSpan, tokens.len)) |spans| {
                    for (tokens, 0..) |tok, i| {
                        spans[i] = switch (tok.kind) {
                            .command => .{ .start = @intCast(tok.start), .end = @intCast(tok.end), .color = c.accent_ink, .font_weight = 700 },
                            .keyword => .{ .start = @intCast(tok.start), .end = @intCast(tok.end), .color = c.accent, .font_weight = 600 },
                            .argument => .{ .start = @intCast(tok.start), .end = @intCast(tok.end), .color = c.fg_1, .font_weight = 400 },
                            .invalid => .{ .start = @intCast(tok.start), .end = @intCast(tok.end), .color = c.danger_ink, .font_weight = 600, .underline = true },
                        };
                    }
                    props.spans = spans;
                    props.spans_owned = true;
                    self.local_input_node.setText(props);
                } else |_| {}
            } else if (props.spans.len > 0) {
                props.spans = &.{};
                props.spans_owned = false;
                self.local_input_node.setText(props);
            }
        }

        const previous = self.local_input_cache;
        const root = self.root.globalRect();
        const x = self.metrics.origin_x - root.x + @as(f32, @floatFromInt(self.frame_cursor.col)) * self.metrics.cell_width;
        const y = self.metrics.origin_y - root.y + self.presentationRowY(self.frame_cursor.row);
        const advance = self.localInputAdvance(display);
        placeOverlay(self.local_input_node, &self.local_input_cache, x, y, advance, self.metrics.cell_height);
        if (self.local_editor.active and composition.len == 0 and analysis.ghost.len > 0) {
            self.ghost_node.setTextContent(self.cx.allocator, analysis.ghost) catch {};
            self.ghost_node.setTextColor(c.fg_3);
            placeOverlay(self.ghost_node, &self.ghost_cache, x + advance, y, self.localInputAdvance(analysis.ghost), self.metrics.cell_height);
        } else if (!self.completion.state.menu_open) {
            hideOverlay(self.ghost_node, &self.ghost_cache);
        }
        if (content_changed or !std.meta.eql(previous, self.local_input_cache)) {
            self.local_input_node.markLayoutDirty();
            self.cx.requestRedraw();
        }
        self.cursor_visible = true;
        self.renderCursorOverlay();
    }

    pub fn refreshTombstone(self: *TerminalViewNode) void {
        self.reconnect_button_visible = self.tombstone.canReconnect();
    }

    /// Begins the UI-side reconnect transition without rebuilding a SessionRuntime.
    /// The caller owns the actual transport reconstruction and must call restore()
    /// only after the new worker is ready.
    pub fn beginReconnect(self: *TerminalViewNode) bool {
        const started = self.tombstone.beginReconnect();
        self.refreshTombstone();
        return started;
    }

    pub fn reconnectLabel(self: *const TerminalViewNode) []const u8 {
        return self.tombstone.reconnectLabel();
    }

    pub fn focus(self: *TerminalViewNode) void {
        self.cx.setFocus(self.root);
    }

    pub fn setCommandInfoVisible(self: *TerminalViewNode, visible: bool) void {
        if (self.command_info_visible == visible) return;
        self.command_info_visible = visible;
        if (self.terminal_surface) |surface| surface.setCommandInfoVisible(visible);
        if (self.history_surface) |surface| {
            surface.setCommandInfoVisible(visible);
            _ = self.refreshHistorySurface();
        }
        self.updateHistoricalCommandHover();
        self.cx.requestRedraw();
    }
    /// Metadata-only recording snapshot, requested while the history card is
    /// open. Bounded by the existing recording budget, never a cast replay.
    pub fn refreshCommandHistory(self: *TerminalViewNode, force: bool) void {
        if (self.archive_read_only) return;
        const now = @import("../platform/realtime.zig").monotonicNs();
        if (!force and now - self.command_history_fetch_ns < 500 * std.time.ns_per_ms) return;
        self.command_history_fetch_ns = now;
        const service = if (self.worker) |worker| worker.terminalService() catch return else if (self.terminal_surface) |surface| surface.service else return;
        var snapshot = service.commandHistorySnapshot(self.cx.allocator) catch |err| {
            if (err == error.WorkerBusy) {
                self.command_history_pending = true;
                return;
            }
            self.command_history_partial = true;
            self.command_history_pending = false;
            return;
        };
        defer snapshot.deinit(self.cx.allocator);
        self.command_history_partial = snapshot.partial or snapshot.failure != null or !snapshot.persistent;
        self.command_history_pending = snapshot.pending;
        self.command_history_revision = snapshot.revision;
        const timeline = self.recordingHistory();
        for (snapshot.records) |record| {
            var command = record.value;
            var frame_index = timeline.frames.items.len -| 1;
            // Saved native coordinates belong to the event's grid, not today's
            // viewport. Only reuse a captured UI witness or current native ref.
            for (timeline.commands.items, timeline.command_frames.items) |old, old_frame| if (old.id == command.id) {
                command.screen_row = old.screen_row;
                command.col = old.col;
                command.input_end_row = old.input_end_row;
                command.input_end_col = old.input_end_col;
                command.output_start_row = old.output_start_row;
                command.output_start_col = old.output_start_col;
                frame_index = old_frame;
                if (command.state == .running and command.elapsed_ms == null) command.elapsed_ms = old.elapsed_ms;
                break;
            };
            if (self.terminal_surface) |surface| if (surface.snapshot) |current| for (current.projection.commands) |native| if (native.id == command.id and native.screen_row != null) {
                command.screen_row = native.screen_row;
                command.col = native.col;
                command.input_end_row = native.input_end_row;
                command.input_end_col = native.input_end_col;
                command.output_start_row = native.output_start_row;
                command.output_start_col = native.output_start_col;
                frame_index = timeline.frames.items.len -| 1;
                if (command.state == .running and command.elapsed_ms == null) command.elapsed_ms = native.elapsed_ms;
                break;
            };
            timeline.recordCommand(command, frame_index) catch {
                self.command_history_partial = true;
                return;
            };
        }
    }
    pub fn commandHistory(self: *TerminalViewNode) []const @import("../vt/snapshot.zig").Command {
        if (self.history_player) |player| return player.commands.items;
        return self.recordingHistory().commands.items;
    }
    pub fn commandElapsed(self: *TerminalViewNode, command: @import("../vt/snapshot.zig").Command) ?u64 {
        if (self.terminal_surface) |surface| if (!self.isHistoryOpen()) return surface.commandElapsed(command);
        return command.elapsed_ms;
    }
    pub fn commandLocationAvailable(self: *TerminalViewNode, id: u64) bool {
        if (self.terminal_surface) |surface| if (!self.isHistoryOpen()) if (surface.snapshot) |snapshot| {
            if (!snapshot.projection.modes.alternate_screen) for (snapshot.projection.commands) |command| if (command.id == id and command.screen_row != null) return true;
        };
        if (self.history_player) |player| return player.commandLocationAvailable(id);
        const timeline = self.recordingHistory();
        const index = timeline.commandFrame(id) orelse return false;
        if (index >= timeline.frames.items.len) return false;
        const document = timeline.frames.items[index].search orelse return false;
        for (timeline.commands.items) |command| if (command.id == id) {
            const row = command.screen_row orelse return false;
            for (document.rows) |line| if (line.screen_row == row) return true;
        };
        return false;
    }
    pub fn locateCommand(self: *TerminalViewNode, id: u64) bool {
        // A pinned reading snapshot may predate a newly recorded execution.
        // Restore its retained live timeline before resolving that real row.
        if (self.history_live != null or (self.history_player_owned and self.history_surface != null)) self.closeHistory();
        if (self.terminal_surface) |surface| if (!self.isHistoryOpen()) if (surface.snapshot) |snapshot| {
            if (!snapshot.projection.modes.alternate_screen) for (snapshot.projection.commands) |command| {
                if (command.id != id) continue;
                const row = command.screen_row orelse break;
                const anchor = surface.service.createAnchor(.{ .space = .screen, .row = row, .col = command.col orelse 0, .source_version = snapshot.projection.version }) catch break;
                defer surface.service.releaseAnchor(anchor) catch {};
                surface.service.scroll(.{ .anchor = anchor }) catch break;
                surface.force_snapshot = true;
                self.cx.requestRedraw();
                return true;
            };
        };
        if (self.history_player) |player| if (self.history_surface) |surface| {
            var found_row: ?u32 = null;
            var found_col: u16 = 0;
            var version: u64 = 0;
            if (surface.snapshot) |snapshot| if (!snapshot.projection.modes.alternate_screen) {
                for (snapshot.projection.commands) |command| if (command.id == id and command.screen_row != null) {
                    found_row = command.screen_row;
                    found_col = command.col orelse 0;
                    version = snapshot.projection.version;
                    break;
                };
            };
            if (found_row == null) {
                const target_event = player.commandEvent(id) orelse return false;
                self.seekHistoryEvent(target_event);
                if (surface.snapshot) |snapshot| if (!snapshot.projection.modes.alternate_screen) {
                    for (snapshot.projection.commands) |command| if (command.id == id and command.screen_row != null) {
                        found_row = command.screen_row;
                        found_col = command.col orelse 0;
                        version = snapshot.projection.version;
                        break;
                    };
                };
            }
            const row = found_row orelse return false;
            const anchor = surface.service.createAnchor(.{ .space = .screen, .row = row, .col = found_col, .source_version = version }) catch return false;
            defer surface.service.releaseAnchor(anchor) catch {};
            surface.service.scroll(.{ .anchor = anchor }) catch return false;
            surface.force_snapshot = true;
            _ = self.refreshHistorySurface();
            self.updateHistoryPosition();
            self.cx.requestRedraw();
            return true;
        };
        const timeline = self.recordingHistory();
        const index = timeline.commandFrame(id) orelse return false;
        var row: ?u32 = null;
        for (timeline.commands.items) |command| if (command.id == id) {
            row = command.screen_row;
            break;
        };
        const screen_row = row orelse return false;
        if (index >= timeline.frames.items.len) return false;
        const document = timeline.frames.items[index].search orelse return false;
        const target = for (document.rows) |line| {
            if (line.screen_row == screen_row) break line;
        } else return false;
        // Resolve the real recorded row witness before opening frozen reading.
        const target_id = target.logical_id;
        const target_text = document.text[target.start..target.end];
        if (!self.openHistory()) return false;
        self.layoutHistoryReading();
        const reading = if (self.history_reading) |*value| value else return false;
        for (reading.anchors.items) |anchor| {
            const entry = self.history.frames.items[anchor.frame_index];
            const witness = entry.search orelse continue;
            if (anchor.row >= witness.rows.len) continue;
            const actual = witness.rows[anchor.row];
            if (!std.meta.eql(actual.logical_id, target_id) or !std.mem.eql(u8, witness.text[actual.start..actual.end], target_text)) continue;
            if (reading.maximum > 0) reading.seek(anchor.y / reading.maximum) else reading.seek(0);
            self.renderHistoryReading() catch return false;
            return true;
        }
        return false;
    }

    /// Binds an existing domain service; process/VT ownership stays outside UI.
    pub fn bindTerminalService(self: *TerminalViewNode, service: terminal_service.Service) !void {
        if (self.terminal_surface) |surface| {
            if (surface.service.binding.eql(service.binding)) return;
            self.unbindTerminalService(surface.owner);
        }
        if (self.legacy_document) |doc| {
            doc.deinit();
            self.cx.allocator.destroy(doc);
            self.legacy_document = null;
        }
        self.active_command_record = null;
        self.command_record_retry = false;
        self.history_command_record = null;
        self.history_command_owner = null;
        const surface = try TerminalSurface.create(self.cx, self.root, service, self.surfaceOptions());
        if (self.history_owner) |previous| {
            if (previous.session_id != surface.owner.session_id) {
                // A new generation of the same terminal can keep its history,
                // but a reused view must not lend commands to another session.
                self.completion_count = 0;
                self.rebuildCompletionRows("") catch {};
                self.completion.clearOwnerData();
            }
        }
        self.history_owner = surface.owner;
        surface.setCommandInfoVisible(self.command_info_visible);
        surface.menu_handler = self.terminal_menu_handler;
        surface.menu_owner = self.worker_menu_owner;
        surface.takeover_handler = self.terminal_takeover_handler;
        surface.shell_observer = .{ .context = self, .accepted = serviceShellAccepted, .paste_stamp = servicePasteStamp };
        surface.enhancement = .{ .context = self, .key = serviceEditKey, .text = serviceEditText, .event = serviceHistoryEvent };
        self.terminal_surface = surface;
        if (self.terminal_theme) |theme| try surface.setThemeWithPalette(theme, self.terminal_p3);
        self.root.setStyle(self.cx.allocator, .padding, ui.Padding{});
        self.rows_box.setDisplay(.none);
        self.cursor_overlay.setDisplay(.none);
        for (self.selection_overlays[0..self.selection_overlay_len]) |node| node.setDisplay(.none);
        if (self.input_highlight_node) |node| node.setDisplay(.none);
        if (self.input_highlight_bar) |node| node.setDisplay(.none);
        surface.install();
        self.cx.requestRedraw();
    }
    fn serviceShellAccepted(raw: *anyopaque, owner: SessionHandle, event: u64, payload: @import("broadcast_event.zig").Payload) void {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
        const surface = self.terminal_surface orelse return;
        if (!owner.eql(surface.owner)) return;
        defer if (self.input_observer) |observer| {
            if (observer.on_service_input) |callback| callback(observer.context, owner, event, payload);
        };
        switch (payload) {
            .bytes, .paste => |bytes| if (bytes.len == 0) return,
            .key => |key| if (key.action == .release or key.key == .page_up or key.key == .page_down) return,
        }
        if (self.error_hint) |hint| {
            const interrupt = payload == .key and payload.key.key == .c and payload.key.modifiers.control and
                !payload.key.modifiers.alt and !payload.key.modifiers.shift and !payload.key.modifiers.super and
                self.cx.focus_manager.getFocused() == self.root and surface.snapshot != null and
                !surface.snapshot.?.read_only and !surface.snapshot.?.projection.modes.alternate_screen;
            hint.model.acceptedInput(owner, interrupt);
        }
        self.observed_input_revision +|= 1;
        defer if (self.trusted_snapshot) |edit| {
            self.history_edit_barrier = .{ .token = edit.token, .revision = edit.revision };
        };
        self.recoverObservedTab();
        if (surface.snapshot == null or surface.snapshot.?.read_only or !completion_input.observable(surface.snapshot.?.projection)) {
            self.observed_tab_version = null;
            self.line.markUnknown();
        } else switch (payload) {
            .bytes, .paste => |bytes| self.observeShellBytes(bytes),
            .key => |key| if (key.action != .release) {
                switch (key.key) {
                    .enter, .numpad_enter => {
                        self.observeShellSubmission();
                        self.line.clearLine();
                        self.observed_input_anchor = null;
                        self.observed_tab_version = null;
                    },
                    .tab => self.observeShellTab(),
                    .backspace => {
                        self.observed_tab_version = null;
                        if (!key.modifiers.alt and !key.modifiers.control) self.line.record(self.cx.allocator, "\x7f") else self.line.markUnknown();
                    },
                    .c, .u => if (key.modifiers.control) {
                        self.line.clearLine();
                        self.observed_input_anchor = null;
                        self.observed_tab_version = null;
                    } else self.line.markUnknown(),
                    .page_up, .page_down => {},
                    else => {
                        self.observed_tab_version = null;
                        self.line.markUnknown();
                    },
                }
            },
        }
    }

    fn observeShellBytes(self: *TerminalViewNode, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.line.atLineStart() and byte >= 0x20 and byte != 0x7f) {
                if (self.terminal_surface.?.snapshot) |snapshot| self.observed_input_anchor = completion_input.anchor(snapshot.projection);
            }
            if (byte == '\r' or byte == '\n') self.observeShellSubmission();
            if (byte == '\t') {
                self.observeShellTab();
                continue;
            }
            // Tab owns the shell's editor. Keep subsequent literal keystrokes
            // as a proposed suffix only; never show or accept them until the
            // exact anchored prefix AND suffix have echoed after that Tab.
            if (self.observed_tab_version != null and byte >= 0x20 and byte != 0x7f and self.line.content.items.len < 4096) {
                self.line.content.append(self.cx.allocator, byte) catch {
                    self.observed_tab_version = null;
                };
                continue;
            }
            self.observed_tab_version = null;
            self.line.record(self.cx.allocator, &.{byte});
            if (self.line.atLineStart()) self.observed_input_anchor = null;
        }
    }

    fn observeShellTab(self: *TerminalViewNode) void {
        if ((!self.line.unknown or self.observed_tab_version != null) and self.line.content.items.len != 0 and self.observed_input_anchor != null) {
            if (self.observed_tab_version == null) self.observed_tab_prefix_len = self.line.content.items.len;
            if (self.terminal_surface.?.snapshot) |snapshot| self.observed_tab_version = snapshot.projection.version;
            // A recovered Tab result is history input, not a request to reopen
            // the application's menu over the shell's own completion UI.
            self.trusted_suppressed = self.completionRevision();
        }
        self.line.markUnknown();
    }

    fn recoverObservedTab(self: *TerminalViewNode) void {
        const version = self.observed_tab_version orelse return;
        const start = self.observed_input_anchor orelse return;
        const surface = self.terminal_surface orelse return;
        const snapshot = surface.snapshot orelse return;
        if (snapshot.read_only or snapshot.projection.version <= version) return;
        const known = self.line.content.items;
        const prefix_len = self.observed_tab_prefix_len;
        if (prefix_len > known.len) {
            self.observed_tab_version = null;
            return;
        }
        const text = (completion_input.completedLine(self.cx.allocator, snapshot.projection, start, known[0..prefix_len], false) catch return) orelse return;
        defer self.cx.allocator.free(text);
        if (text.len < known.len or !std.mem.endsWith(u8, text[prefix_len..], known[prefix_len..])) return;
        self.line.clearLine();
        self.line.record(self.cx.allocator, text);
        self.observed_tab_version = null;
    }

    fn clearObservedSubmission(self: *TerminalViewNode) void {
        if (self.observed_submission) |value| self.cx.allocator.free(value.text);
        self.observed_submission = null;
    }

    fn observeShellSubmission(self: *TerminalViewNode) void {
        self.recoverObservedTab();
        self.collectObservedSubmission();
        self.clearObservedSubmission();
        const surface = self.terminal_surface orelse return;
        const snapshot = surface.snapshot orelse return;
        const text = self.line.content.items;
        // The shell can edit a draft by itself (e.g. history search). Only
        // a fresh editable hook for this owner is allowed to contribute it.
        if (self.currentHistoryEdit()) |edit| {
            if (edit.owner.eql(surface.owner) and edit.editable() and edit.buffer.len != 0 and
                (self.observed_input_anchor == null or std.mem.eql(u8, edit.buffer, text)))
            {
                self.recordCompletionHistory(edit.buffer);
                return;
            }
        }
        if (self.line.unknown) {
            if (self.observed_tab_version != null and self.observed_tab_prefix_len <= text.len) if (self.observed_input_anchor) |start| {
                self.observed_submission = .{ .text = self.cx.allocator.dupe(u8, text) catch return, .anchor = start, .expires_ms = wallClockMs() + 10000, .tab_prefix_len = self.observed_tab_prefix_len };
            };
            return;
        }
        if (text.len == 0) return;
        if (self.observed_input_anchor != null and completion_input.anchoredAtCursor(snapshot.projection, self.observed_input_anchor.?, text)) {
            self.recordCompletionHistory(text);
        } else if (self.observed_input_anchor) |start| {
            // Input may be accepted before its echo arrives. Validate that
            // exact row/column on publication; a password never becomes history.
            self.observed_submission = .{ .text = self.cx.allocator.dupe(u8, text) catch return, .anchor = start, .expires_ms = wallClockMs() + 10000 };
        }
    }

    fn collectObservedSubmission(self: *TerminalViewNode) void {
        const value = self.observed_submission orelse return;
        const surface = self.terminal_surface orelse return;
        const snapshot = surface.snapshot orelse return;
        if (value.tab_prefix_len) |prefix_len| {
            if (!snapshot.read_only) if (completion_input.completedLine(self.cx.allocator, snapshot.projection, value.anchor, value.text[0..prefix_len], true) catch null) |text| {
                defer self.cx.allocator.free(text);
                const tail = std.mem.trimEnd(u8, value.text[prefix_len..], " ");
                if (text.len >= prefix_len + tail.len and std.mem.endsWith(u8, text[prefix_len..], tail)) {
                    self.recordCompletionHistory(text);
                    self.clearObservedSubmission();
                    return;
                }
            };
            if (wallClockMs() >= value.expires_ms or snapshot.read_only) self.clearObservedSubmission();
            return;
        }
        if (!snapshot.read_only and completion_input.observable(snapshot.projection) and completion_input.echoed(snapshot.projection, value.anchor, value.text)) {
            self.recordCompletionHistory(value.text);
            self.clearObservedSubmission();
        } else if (wallClockMs() >= value.expires_ms or snapshot.read_only) self.clearObservedSubmission();
    }
    fn servicePasteStamp(raw: *anyopaque, owner: SessionHandle) u64 {
        const self: *TerminalViewNode = @ptrCast(@alignCast(raw));
        if (self.input_observer) |observer| if (observer.paste_stamp) |callback| return callback(observer.context, owner);
        return 0;
    }
    pub fn unbindTerminalService(self: *TerminalViewNode, expected_owner: SessionHandle) void {
        const surface = self.terminal_surface orelse return;
        if (!surface.owner.eql(expected_owner)) return;
        self.active_command_record = null;
        self.command_record_retry = false;
        self.history_command_record = null;
        self.history_command_owner = null;
        self.clearServiceSearch();
        self.search.setSource("") catch {};
        if (self.search_view) |*view| view.refresh();
        for (self.search_marks.items) |mark| mark.setDisplay(.none);
        if (self.error_hint) |hint| hint.resetFacts();
        self.clearTrustedSnapshot();
        self.trusted_action = null;
        self.trusted_lease = 0;
        self.trusted_execute = false;
        self.local_ssh_palette = false;
        self.trusted_literal_token = 0;
        self.trusted_suppressed = null;
        self.history_edit_barrier = null;
        self.history_hook_busy = false;
        self.history_was_alternate = false;
        self.clearObservedSubmission();
        self.observed_input_anchor = null;
        self.observed_tab_version = null;
        self.observed_input_revision = 0;
        self.completion_refresh_stamp = null;
        self.line.clearLine();
        self.trusted_draft.clearRetainingCapacity();
        self.closeCommandPalette();
        self.completion.dismiss();
        self.terminal_surface = null;
        surface.destroy();
        if (!self.archive_read_only) {
            // Retained ended terminals still accept client-only @ commands.
            // No worker or terminal service is installed by these handlers.
            self.root.behavior.events.key_context = @ptrCast(self);
            self.root.behavior.events.event_context = @ptrCast(self);
            self.root.behavior.events.on_key_down = onWorkerKeyDown;
            self.root.behavior.events.on_event = onWorkerEvent;
            self.root.behavior.events.on_scroll = onWorkerScroll;
            self.root.behavior.interaction.text_input_client = .{ .context = @ptrCast(self), .text_len = textInputLen, .copy_text = textInputCopy, .selection = textInputSelection };
        }
        self.cx.requestRedraw();
    }
    /// The handler receives the clicked service owner and window coordinates;
    /// it never has to infer its execution target from the active tab.
    pub fn setTerminalTakeoverHandler(self: *TerminalViewNode, handler: ?TakeoverHandler) void {
        self.terminal_takeover_handler = handler;
        if (self.terminal_surface) |surface| surface.takeover_handler = handler;
        self.cx.requestRedraw();
    }
    pub fn setTerminalMenuHandler(self: *TerminalViewNode, handler: ?TerminalSurface.MenuHandler) void {
        self.terminal_menu_handler = handler;
        if (self.terminal_surface) |surface| surface.menu_handler = handler;
        if (self.history_surface) |surface| surface.menu_handler = handler;
    }
    /// The SSH host supplies this immutable UI owner; never borrow mutable
    /// worker/transport state or infer the owner from the active tab.
    pub fn setWorkerMenuHandler(self: *TerminalViewNode, owner: SessionHandle, handler: ?TerminalSurface.MenuHandler) void {
        self.worker_menu_owner = if (handler != null) owner else null;
        self.terminal_menu_handler = handler;
        if (self.history_surface) |surface| {
            surface.menu_handler = handler;
            surface.menu_owner = self.worker_menu_owner;
        }
        if (self.terminal_surface) |surface| {
            surface.menu_handler = handler;
            surface.menu_owner = self.worker_menu_owner;
        } else if (handler != null and !self.archive_read_only and self.root.behavior.events.on_event == null) {
            self.root.behavior.events.key_context = @ptrCast(self);
            self.root.behavior.events.event_context = @ptrCast(self);
            self.root.behavior.events.on_key_down = onWorkerKeyDown;
            self.root.behavior.events.on_event = onWorkerEvent;
            self.root.behavior.events.on_scroll = onWorkerScroll;
        }
    }
    pub fn syncMenuOwner(self: *TerminalViewNode, owner: SessionHandle) void {
        if (self.terminal_menu_handler != null) self.worker_menu_owner = owner;
        if (self.terminal_surface) |surface| surface.menu_owner = owner;
    }
    pub fn configureErrorHint(self: *TerminalViewNode, owner: SessionHandle, mode: @import("../config/config.zig").ErrorHintMode, active: bool, closing: bool, handler: ?@import("../ai/command_error_hint.zig").Handler) !void {
        if (self.error_hint == null and handler != null) self.error_hint = try @import("command_error_hint_view.zig").View.create(self.cx, self.root);
        if (self.error_hint) |hint| {
            if (hint.model.smart != (mode == .smart)) hint.resetFacts();
            hint.model.smart = mode == .smart;
            hint.model.foreground = active and self.cx.window_active;
            hint.model.closing = closing;
            hint.configure(owner, mode != .off and !closing, handler);
            if (hint.model.baseline_pending) if (self.worker) |worker| try hint.model.primeSequence(owner, worker.semanticSequence());
        }
    }
    pub fn commandErrorHint(self: *const TerminalViewNode, owner: SessionHandle, command_id: u64) ?@import("../ai/command_error_hint.zig").Hint {
        return if (self.error_hint) |hint| hint.model.current(owner, command_id) else null;
    }
    fn captureHistoryProjection(self: *TerminalViewNode, surface: *TerminalSurface, projection: *const @import("../vt/snapshot.zig").Projection) !void {
        const started = @import("terminal_document.zig").Document.profileNow();
        defer self.profile_history_us += (@import("terminal_document.zig").Document.profileNow() -| started) / 1000;
        const timeline = self.recordingHistory();
        const changed = try timeline.appendProjectionChanged(wallClockMs(), projection);
        self.command_history_partial = self.command_history_partial or projection.commands_truncated;
        for (projection.commands) |command| {
            try timeline.recordCommand(surface.commandEvidence(command), timeline.frames.items.len -| 1);
            if (self.notify_threshold_ms) |threshold| {
                if (command.id > self.notify_baseline_command_id and (command.state == .succeeded or command.state == .failed)) {
                    const elapsed = command.elapsed_ms orelse 0;
                    self.notify_threshold_ms = null;
                    self.notify_baseline_command_id = command.id;
                    if (elapsed >= threshold) {
                        if (self.palette_observer) |observer| {
                            if (observer.on_command_notify) |callback| {
                                callback(observer.context, self, command.command orelse "", @divTrunc(elapsed, 1000), command.exit_code orelse 0);
                            }
                        }
                    }
                }
            }
        }
        if (changed) self.history_search_dirty = true;
        if (!self.history_search_dirty) return;
        if (!surface.composite.composed()) return;
        if (surface.composite.cached) |document| if (!self.recordingHistory().canAttachSearch(document)) return;
        // Throttle full-history search snapshot attachment to <=4 Hz during
        // high-rate streaming, while scheduling a trailing flush so burst tails
        // are never permanently omitted from @log search.
        const now_ms = wallClockMs();
        if (self.history_search_last_capture_ms != 0 and now_ms - self.history_search_last_capture_ms < 250) {
            const remaining_ms = 250 - (now_ms - self.history_search_last_capture_ms);
            self.cx.scheduleRedrawAfterNs(@intCast(@max(remaining_ms, 1) * std.time.ns_per_ms));
            return;
        }
        self.history_search_last_capture_ms = now_ms;
        // Immutable full-history copies can be large. Page ownership avoids
        // leaving evicted copies in malloc's high-water caches.
        const allocator = std.heap.page_allocator;
        var captured = surface.service.searchSnapshot(allocator) catch return;
        if (!captured.owner.eql(surface.owner) or captured.document.source_version != projection.version) {
            captured.deinit(allocator);
            return;
        }
        self.history_search_dirty = false;
        self.recordingHistory().attachSearchWithAllocator(captured.document, allocator);
    }
    pub fn refreshTerminalService(self: *TerminalViewNode, expected_owner: SessionHandle, active: bool) !bool {
        if (self.profile_frame != self.cx.frame_count) {
            self.profile_frame = self.cx.frame_count;
            self.profile_refresh_calls = 0;
            self.profile_refresh_us = 0;
            self.profile_surface_us = 0;
            self.profile_history_us = 0;
        }
        const started = @import("terminal_document.zig").Document.profileNow();
        self.profile_refresh_calls += 1;
        defer self.profile_refresh_us += (@import("terminal_document.zig").Document.profileNow() -| started) / 1000;
        const surface = self.terminal_surface orelse return false;
        if (self.parameter_previewed_theme != null) {
            const focused = self.cx.focus_manager.getFocused();
            if (focused == null or (focused.? != self.root and !focused.?.isDescendantOf(self.root))) {
                self.setParameterThemePreview(null);
            }
        }
        if (self.grid_scale != self.cx.window_scale) self.refreshGridScale();
        surface.configure(self.surfaceOptions());
        const changed = try surface.refresh(expected_owner, active and self.pane_active);
        if (surface.composite.sourceRetryDelayNs()) |delay| self.cx.scheduleRedrawAfterNs(@max(8 * std.time.ns_per_ms, delay));
        self.profile_surface_us += (@import("terminal_document.zig").Document.profileNow() -| started) / 1000;
        if (surface.snapshot) |snapshot| {
            if (!self.isHistoryOpen()) {
                self.frame_cols = snapshot.projection.cols;
                self.frame_rows = snapshot.projection.rows;
                self.frame_cursor = .{ .row = snapshot.projection.cursor.row, .col = snapshot.projection.cursor.col, .visible = snapshot.projection.cursor.visible and !snapshot.read_only };
                self.has_frame = true;
            }
            if (snapshot.projection.version != self.history_projection_version) {
                try self.captureHistoryProjection(surface, &snapshot.projection);
                self.history_projection_version = snapshot.projection.version;
            }
            if (!self.isHistoryOpen()) {
                const canvas = surface.root.globalRect();
                self.metrics.origin_x = canvas.x + surface.contentPadding().left + surface.bodyX();
                self.metrics.origin_y = canvas.y + surface.contentPadding().top;
                self.metrics.cell_width = surface.options.cell_width;
                self.metrics.cell_height = surface.options.row_height;
            } else self.updateMetrics();
            self.updateGridStatus();
            if (self.error_hint) |hint| {
                if (snapshot.eof_seen) hint.resetFacts() else try hint.observe(snapshot.owner, &snapshot.projection);
            }
        }
        self.refreshTrustedEdit();
        self.pollBuiltinCompletion();
        if (self.command_record_retry and self.local_editor.active) {
            switch (builtin_commands.parse(self.local_editor.text.items)) {
                .invalid, .not_command, .upload, .download, .socks => self.executeLocalCommand(),
                else => self.executeLocalCommandChecked(),
            }
        }
        if (self.history_surface != null) {
            _ = self.refreshHistorySurface();
        } else if (self.search_open) {
            if (!self.isHistoryOpen()) self.refreshServiceSearch() catch |err| {
                if (err != error.WorkerBusy and err != error.StaleProjection) applog.warn(.ui, "terminal search: {s}", .{@errorName(err)});
            };
            if (self.search_view) |*view| view.fitPane(self.root.rectFromWorldOrFallback().w);
            try self.refreshSearchMarks();
        }
        return changed;
    }
    pub fn terminalSnapshot(self: *TerminalViewNode, expected_owner: SessionHandle) ?*const terminal_service.TerminalSnapshot {
        const surface = self.terminal_surface orelse return null;
        if (!surface.owner.eql(expected_owner)) return null;
        return if (surface.snapshot) |*snapshot| snapshot else null;
    }

    /// A receipt from this owner-bound displayed projection. Merely reading
    /// a worker counter, selecting a tab, or rebuilding nodes cannot clear it.
    pub fn notificationReadSequence(self: *TerminalViewNode, expected: SessionHandle) ?u64 {
        if (self.isHistoryOpen() or !self.has_frame) return null;
        if (self.terminal_surface) |surface| {
            if (!surface.owner.eql(expected)) return null;
            const snapshot = surface.snapshot orelse return null;
            if (!snapshot.owner.eql(expected) or snapshot.output_sequence == 0) return null;
            const bar = snapshot.projection.scrollback;
            if (bar.viewport_offset +| bar.viewport_rows < bar.total_rows) return null;
            return snapshot.output_sequence;
        }
        const hook = self.frame_hook orelse return null;
        if (self.worker == null or self.worker.? != hook.worker or hook.thread.hasJoined() or hook.thread.isStopping()) return null;
        const published = (hook.worker.notificationPublication(expected) catch return null) orelse return null;
        const displayed = self.status_publication orelse return null;
        if (!published.at_tail or published.output_sequence == 0 or !displayed.owner.eql(expected) or displayed.revision != published.text_generation or hook.seen_generation.* != published.text_generation) return null;
        return published.output_sequence;
    }

    /// Displayed visible-activity generation at the scrollback tail, matching
    /// `NotificationSnapshot.effectiveOutputSequence()`.
    pub fn notificationActivityReadSequence(self: *TerminalViewNode, expected: SessionHandle) ?u64 {
        if (self.isHistoryOpen() or !self.has_frame) return null;
        if (self.terminal_surface) |surface| {
            if (!surface.owner.eql(expected)) return null;
            const snapshot = surface.snapshot orelse return null;
            if (!snapshot.owner.eql(expected) or snapshot.output_sequence == 0) return null;
            const bar = snapshot.projection.scrollback;
            if (bar.viewport_offset +| bar.viewport_rows < bar.total_rows) return null;
            const sequence = snapshot.activity_sequence orelse snapshot.output_sequence;
            return if (sequence == 0) null else sequence;
        }
        const hook = self.frame_hook orelse return null;
        if (self.worker == null or self.worker.? != hook.worker or hook.thread.hasJoined() or hook.thread.isStopping()) return null;
        const published = (hook.worker.notificationPublication(expected) catch return null) orelse return null;
        const displayed = self.status_publication orelse return null;
        if (!published.at_tail or published.output_sequence == 0 or !displayed.owner.eql(expected) or displayed.revision != published.text_generation or hook.seen_generation.* != published.text_generation) return null;
        const sequence = published.activity_sequence orelse published.output_sequence;
        return if (sequence == 0) null else sequence;
    }

    /// Read-only, owner-checked facts from the terminal's actual display
    /// publication. This neither allocates nor reads a socket/PTY/VT engine.
    pub fn statusSnapshot(self: *TerminalViewNode, expected: OperationKey) ?TerminalStatus.Snapshot {
        if (expected.owner != .session or self.isHistoryOpen()) return null;
        if (self.terminal_surface) |surface| {
            if (!surface.owner.eql(expected.owner.session)) return null;
            const value = surface.snapshot orelse return null;
            if (!value.owner.eql(expected.owner.session) or value.read_only or value.eof_seen or value.projection.version == 0) return null;
            const result: TerminalStatus.Snapshot = .{ .owner = value.owner, .revision = value.geometry_revision, .cols = value.projection.cols, .rows = value.projection.rows, .encoding = if (std.unicode.utf8ValidateSlice(value.projection.graphemes)) .utf8 else .unknown };
            return if (result.accepts(expected)) result else null;
        }
        const hook = self.frame_hook orelse return null;
        if (self.worker == null or self.worker.? != hook.worker or hook.thread.hasFailed() or hook.thread.hasJoined() or hook.thread.isStopping() or !hook.worker.isAttached()) return null;
        const state = hook.thread.reconnectSnapshot() orelse return null;
        if (state.key == null or !state.key.?.eql(expected) or (state.phase != .active and state.phase != .ready) or state.failure != null) return null;
        const value = self.status_publication orelse return null;
        if (!value.accepts(expected) or !self.has_frame or value.revision != hook.seen_generation.* or value.cols != self.frame_cols or value.rows != self.frame_rows) return null;
        return value;
    }
    pub fn setTerminalTheme(self: *TerminalViewNode, theme: terminal_service.Theme) !void {
        return self.setTerminalThemeWithPalette(theme, null);
    }

    pub fn setTerminalThemeWithPalette(self: *TerminalViewNode, theme: terminal_service.Theme, p3: ?terminal_surface.DisplayP3Palette) !void {
        if (theme.revision == 0) return error.InvalidTheme;
        if (self.terminal_theme) |previous| {
            if (theme.revision < previous.revision) return error.StaleTheme;
            if (theme.revision == previous.revision and (!std.meta.eql(theme, previous) or !std.meta.eql(p3, self.terminal_p3))) return error.ConflictingTheme;
            // Appearance is reconciled after every layout. An already applied
            // theme must not request another frame and keep an idle shell busy.
            if (std.meta.eql(theme, previous)) {
                // The terminal palette may stay unchanged while application
                // overlays publish a new global theme or material opacity.
                self.refreshOverlayTheme();
                return;
            }
        }
        if (self.terminal_surface) |surface| try surface.setThemeWithPalette(theme, p3);
        if (self.history_surface) |surface| try surface.setThemeWithPalette(theme, p3);
        self.terminal_theme = theme;
        self.terminal_p3 = p3;
        if (self.history_surface != null) {
            _ = self.refreshHistorySurface();
        } else if (self.history.selected != null) {
            self.setThemeColors(packedToColor(theme.foreground), self.idle_border_color, self.focus_border_color);
            const selection = self.selection;
            self.renderHistoryReading() catch |err| {
                self.selection = selection;
                return err;
            };
            self.selection = selection;
            self.renderSelectionOverlays();
            if (self.history.current()) |entry| if (entry.search) |*document| try self.refreshHistorySearchMarks(document);
        }
        self.refreshOverlayTheme();
        self.cx.requestRedraw();
    }
    pub fn pasteTerminalText(self: *TerminalViewNode, expected_owner: SessionHandle, bytes: []const u8) !void {
        const surface = self.terminal_surface orelse return error.NoTerminal;
        if (!surface.owner.eql(expected_owner)) return error.StaleOwner;
        if (serviceEditText(self, bytes)) return;
        try surface.requestPaste(bytes);
    }
    pub fn hasSelection(self: *const TerminalViewNode) bool {
        // An in-flight worker must not turn Cmd-C into a terminal signal or
        // right click into paste. Copy can report the transient busy result.
        if (self.history_surface) |surface| return surface.hasSelection() catch |err| {
            return err == error.WorkerBusy;
        };
        if (self.history.selected != null) return self.selection.normalized() != null;
        if (self.terminal_surface) |surface| return surface.hasSelection() catch |err| {
            return err == error.WorkerBusy;
        };
        return self.selection.normalized() != null;
    }
    pub fn copySelectionText(self: *TerminalViewNode, allocator: std.mem.Allocator) !?[]u8 {
        if (self.history_surface) |surface| return surface.copySelectionText(allocator);
        if (self.history.selected != null) return try self.copyHistorySelection(self.selection.normalized() orelse return null, allocator);
        if (self.terminal_surface) |surface| {
            return surface.copySelectionText(allocator);
        }
        const selection = self.selection.normalized() orelse return null;
        if (self.history.selected != null) return try self.copyHistorySelection(selection, allocator);
        if (self.legacy_document) |doc| if (doc.composed()) {
            const service = doc.service();
            const start = try service.createAnchor(.{ .row = @intCast(selection.start_row), .col = selection.start_col });
            defer service.releaseAnchor(start) catch {};
            const end = try service.createAnchor(.{ .row = @intCast(selection.end_row), .col = selection.end_col +| 1 });
            defer service.releaseAnchor(end) catch {};
            return try service.selectionText(.{ .start = start, .end = end, .rectangle = self.local_state.block_selection }, allocator, 1024 * 1024);
        };
        const worker = self.worker orelse return null;
        return try worker.copySelection(selection, allocator);
    }
    /// Called before the legacy runtime begins releasing its native owner.
    /// Frozen UI history already owns its frames and survives this detachment.
    pub fn releaseCommandDocument(self: *TerminalViewNode) void {
        if (self.worker != null) if (self.terminal_surface) |surface| self.unbindTerminalService(surface.owner);
        if (self.legacy_document) |doc| {
            _ = doc.flushRecording();
            doc.deinit();
            self.cx.allocator.destroy(doc);
            self.legacy_document = null;
        }
        self.active_command_record = null;
        self.command_record_retry = false;
        self.history_command_record = null;
        self.history_command_owner = null;
    }
    pub fn selectionSourceVersion(self: *const TerminalViewNode) u64 {
        if (self.legacy_document) |doc| if (doc.composed() and !doc.alternate) return doc.revision;
        return if (self.worker) |worker| worker.sourceVersion() else 0;
    }
    pub fn captureOwnedSelection(self: *TerminalViewNode, allocator: std.mem.Allocator, owner: SessionHandle, range: @import("../vt/engine.zig").Selection, version: u64) !@import("../host/ai_terminal_selection.zig").Captured {
        if (self.isHistoryOpen()) return error.StaleSelection;
        if (self.legacy_document) |doc| if (doc.composed() and !doc.alternate) {
            if (!doc.owner.eql(owner) or version != doc.revision) return error.StaleSelection;
            const service = doc.service();
            const first = try service.createAnchor(.{ .row = @intCast(range.start_row), .col = range.start_col, .source_version = version });
            defer service.releaseAnchor(first) catch {};
            const last = try service.createAnchor(.{ .row = @intCast(range.end_row), .col = range.end_col +| 1, .source_version = version });
            defer service.releaseAnchor(last) catch {};
            return @import("../host/ai_terminal_selection.zig").capture(allocator, service, owner, .{ .start = first, .end = last, .rectangle = self.local_state.block_selection }, 1024 * 1024);
        };
        return (self.worker orelse return error.NoTerminal).captureAiSelection(allocator, owner, range, version);
    }
    pub fn requestPaste(self: *TerminalViewNode, bytes: []const u8) !void {
        if (self.terminal_surface != null and serviceEditText(self, bytes)) return;
        if (self.terminal_surface) |surface| {
            // Menu/Cmd-V enters here before Surface's own input handler.
            // Keep rejection feedback on that same pane even when the caller
            // also reports the error through the legacy workspace status.
            surface.requestPaste(bytes) catch |err| {
                surface.showError(err);
                return err;
            };
            return;
        }
        if (self.isHistoryOpen() or !self.tombstone.allowsRemoteInput()) return error.ReadOnlyTerminal;
        if (self.worker == null) return error.NoTerminal;
        if (self.paste_confirmation_pending or self.pending_paste != null) return error.PendingPaste;
        if (bytes.len == 0) return;
        const decision = self.paste_policy.inspect(bytes);
        if (decision == .reject) return if (decision.reject == .too_large) error.PasteTooLarge else error.InvalidPaste;
        if (self.local_editor.active or self.palette.isOpen() or (bytes.len > 0 and bytes[0] == '@' and !containsControlByte(bytes) and self.line.atLineStart())) {
            _ = pushText(self, bytes);
            return;
        }
        switch (decision) {
            .safe => try self.pushBytesToWorkerChecked(bytes, .paste),
            .confirm => {
                try self.stashPendingPaste(bytes);
                self.paste_confirmation_pending = true;
                self.cx.requestRedraw();
            },
            .reject => unreachable,
        }
    }
    /// A terminal gesture reads the SDK clipboard and retains this exact view.
    /// It never copies an existing selection or looks up a different active tab.
    pub fn pasteClipboard(self: *TerminalViewNode) !void {
        if (self.isHistoryOpen() or !self.tombstone.allowsRemoteInput()) return error.ReadOnlyTerminal;
        if (self.worker == null and self.terminal_surface == null) return error.NoTerminal;
        const bytes = (try ui.platform_services.clipboardGetTextAllocChecked(self.cx.system_sdk, self.cx.allocator)) orelse return;
        defer self.cx.allocator.free(bytes);
        try self.requestPaste(bytes);
    }
    fn copyWorkerSelection(self: *TerminalViewNode) !void {
        const bytes = (try self.copySelectionText(self.cx.allocator)) orelse return;
        defer self.cx.allocator.free(bytes);
        const copied = bytes.len > 0 and self.copySelectionToClipboard(self.cx, bytes);
        if (@import("../platform/runtime_mode.zig").automation) std.debug.print("TERMINAL_POINTER_COPY {{\"node_id\":{d},\"bytes\":{d},\"sdk_present\":{},\"copied\":{}}}\n", .{ self.root.id, bytes.len, self.cx.system_sdk != null, copied });
        if (bytes.len == 0) return;
        if (!copied) return error.ClipboardUnavailable;
    }
    /// Opt-in native acceptance diagnostics contain geometry and lengths only.
    /// They never include terminal selection or system clipboard contents.
    fn traceWorkerPointer(self: *const TerminalViewNode, phase: []const u8, button: ui.events.MouseButton, x: f32, y: f32) void {
        if (!@import("../platform/runtime_mode.zig").automation) return;
        const point = self.presentationPoint(x, y);
        std.debug.print("TERMINAL_POINTER {{\"node_id\":{d},\"phase\":\"{s}\",\"button\":\"{s}\",\"x\":{d},\"y\":{d},\"row\":{d},\"col\":{d},\"origin_x\":{d},\"origin_y\":{d},\"cell_width\":{d},\"cell_height\":{d},\"dragging\":{},\"collapsed\":{}}}\n", .{ self.root.id, phase, @tagName(button), x, y, point.row, point.col, self.metrics.origin_x, self.metrics.origin_y, self.metrics.cell_width, self.metrics.cell_height, self.selection.dragging, self.selection.isCollapsed() });
    }
    fn clipboardError(self: *TerminalViewNode, err: anyerror) void {
        const message = switch (err) {
            error.ClipboardUnavailable, error.NotSupported => "复制或粘贴失败：剪贴板不可用",
            error.ReadOnlyTerminal => "当前终端只读，不能粘贴",
            error.PendingPaste => "请先确认或取消待发送的粘贴",
            error.PasteTooLarge => "粘贴超过 1 MiB 限制",
            error.InvalidPaste => "粘贴包含无效文本或终端控制序列",
            else => "复制或粘贴失败，请重试",
        };
        if (self.frame_hook) |hook| {
            hook.status.setTextContent(self.cx.allocator, message) catch {};
            hook.status.markRenderDirty();
        }
        applog.warn(.ui, "terminal clipboard: {s}", .{@errorName(err)});
        self.cx.requestRedraw();
    }
    pub fn insertLocalPaths(self: *TerminalViewNode, expected_owner: SessionHandle, paths: []const []const u8) !void {
        const surface = self.terminal_surface orelse return error.NoTerminal;
        if (!surface.owner.eql(expected_owner) or self.cx.focus_manager.getFocused() != self.root) return error.StaleOwner;
        const bytes = try @import("../local/path_input.zig").quotePaths(self.cx.allocator, paths);
        defer self.cx.allocator.free(bytes);
        try surface.requestPaste(bytes);
    }
    fn textBackground(self: *const TerminalViewNode) ui.Color {
        const background = self.root.getBackground();
        return if (background.a == 0) app_theme.current().terminal else background;
    }

    fn surfaceOptions(self: *TerminalViewNode) terminal_surface.Options {
        return .{ .grouped = self.terminal_grouped, .font_size = self.terminal_font_size, .row_height = self.cell_height, .cell_width = self.cell_width, .ascent = self.measured_ascent, .descent = self.measured_descent, .family_id = self.terminal_font_family_id, .family_name = self.terminal_font_family orelse "system", .weight = self.terminal_font_weight, .foreground = self.base_fg, .background = self.textBackground(), .text_rendering = self.text_rendering, .cursor = self.focus_border_color, .timestamps = self.local_state.timestamp_gutter, .highlight = self.highlightEnabled(), .cursor_style = switch (self.cursor_style) {
            .block => .block,
            .bar => .bar,
            .underline => .underline,
        } };
    }

    /// Installs normal selection/search/Escape handling for an archive pane,
    /// with no SSH worker and no text-input client.
    pub fn bindArchived(self: *TerminalViewNode) void {
        self.archive_read_only = true;
        self.tombstone.end("历史归档 · 只读");
        self.root.behavior.events.key_context = @ptrCast(self);
        self.root.behavior.events.event_context = @ptrCast(self);
        self.root.behavior.events.on_key_down = onWorkerKeyDown;
        self.root.behavior.events.on_event = onWorkerEvent;
        self.root.behavior.events.on_scroll = onWorkerScroll;
    }

    pub fn bindWorker(self: *TerminalViewNode, worker: *Presentation) void {
        self.pending_pixel_scroll = 0;
        self.pixel_scroll_refresh = false;
        self.active_command_record = null;
        self.command_record_retry = false;
        self.history_command_record = null;
        self.history_command_owner = null;
        self.worker = worker;
        if (self.legacy_document) |doc| {
            doc.deinit();
            self.cx.allocator.destroy(doc);
            self.legacy_document = null;
        }
        if (worker.documentSource()) |source| {
            if (self.cx.allocator.create(@import("terminal_document.zig").Document)) |doc| {
                doc.* = @import("terminal_document.zig").Document.init(self.cx.allocator, source, source.binding.resource_owner.session);
                self.legacy_document = doc;
            } else |_| {}
        } else |_| {}
        self.status_publication = null;
        self.status_operation = null;
        self.status_publication_cutoff = 0;
        // Connection established: wipe the "正在连接…" banner (and anything
        // else staged on the row pool). The first VT frame arrives within
        // milliseconds and repopulates the rows with real terminal content,
        // so clearing here cannot flash empty.
        for (&self.row_texts) |*text| {
            if (text.len > 0) self.cx.allocator.free(text.*);
            text.* = &[_]u8{};
        }
        for (self.row_nodes) |maybe| {
            if (maybe) |node| {
                node.setTextContent(self.cx.allocator, "") catch {};
                node.markRenderDirty();
            }
        }
        self.cx.requestRedraw();
        self.root.behavior.events.key_context = @ptrCast(self);
        self.root.behavior.events.event_context = @ptrCast(self);
        self.root.behavior.events.on_key_down = onWorkerKeyDown;
        self.root.behavior.events.on_event = onWorkerEvent;
        self.root.behavior.events.on_scroll = onWorkerScroll;
        // Register as a text-input client so the platform IME gate opens and
        // character keystrokes arrive as .text_input events. The terminal is a
        // pass-through surface: empty buffer, empty selection.
        self.root.behavior.interaction.text_input_client = .{
            .context = @ptrCast(self),
            .text_len = textInputLen,
            .copy_text = textInputCopy,
            .selection = textInputSelection,
        };
    }

    fn textInputLen(raw: *anyopaque) usize {
        // The terminal document is the frame text plus any active preedit.
        // The caret sits at its end: this is the mapping IME candidate-window
        // positioning (firstRectForCharacterRange) uses, so it must track the
        // rendered content, not report a stub 0 (which pinned the candidate
        // window to the pane's top-left corner).
        const view: *TerminalViewNode = @ptrCast(@alignCast(raw));
        // Sum of rendered row content + newlines (the IME caret mapping).
        var total: usize = 0;
        for (view.row_texts, 0..) |text, i| {
            if (view.row_nodes[i] == null) break;
            total += text.len;
            if (i + 1 < max_grid_rows and view.row_nodes[i + 1] != null) total += 1;
        }
        if (view.preedit) |p| total += p.len;
        return total;
    }

    fn textInputCopy(_: *anyopaque, _: usize, out: []u8) usize {
        if (out.len > 0) out[0] = 0;
        return 0;
    }

    fn textInputSelection(raw: *anyopaque) ui.types.TextInputSelection {
        const len: u32 = @intCast(textInputLen(raw));
        return .{ .start = len, .end = len, .caret = len };
    }

    fn flushWorkerScroll(self: *TerminalViewNode) void {
        const doc = self.legacy_document orelse return;
        if (self.pending_pixel_scroll != 0) {
            doc.scrollPixels(self.pending_pixel_scroll) catch |err| {
                if (err == error.WorkerBusy or err == error.SnapshotUnavailable or err == error.StaleProjection) {
                    self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                } else self.pending_pixel_scroll = 0;
                return;
            };
            self.pending_pixel_scroll = 0;
            self.pixel_scroll_refresh = true;
        }
        if (self.pixel_scroll_refresh) {
            _ = self.refreshLegacyDocument() catch {
                self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                return;
            };
            self.pixel_scroll_refresh = false;
        }
    }

    fn onWorkerScroll(wheel: ui.events.ScrollEvent, raw: ?*anyopaque) ui.events.EventResult {
        return onWorkerEvent(.{ .scroll = wheel }, raw);
    }

    fn onWorkerEvent(event: ui.events.Event, context: ?*anyopaque) ui.events.EventResult {
        const raw = context orelse return .ignored;
        const view: *TerminalViewNode = @ptrCast(@alignCast(raw));
        switch (event) {
            .key_down, .key_up, .text_input, .ime_preedit, .ime_commit => if (view.cx.focus_manager.getFocused() != view.root) return .ignored,
            else => {},
        }
        switch (event) {
            .text_input => |input| {
                if (view.legacy_document) |doc| doc.follow = true;
                view.suppress_broadcast = view.text_input_modified;
                defer view.suppress_broadcast = false;
                return pushTextFrom(view, input.text, .ordinary);
            },
            .key_up => |key| {
                view.text_input_modified = key.modifiers.ctrl or key.modifiers.alt or key.modifiers.super or key.modifiers.shift;
                return .ignored;
            },
            .ime_preedit => |preedit| {
                if (view.isHistoryOpen() or view.archive_read_only) return .handled;
                view.setPreedit(preedit.text);
                return .handled;
            },
            .ime_commit => |commit| {
                view.clearPreedit();
                view.suppress_broadcast = view.text_input_modified;
                defer view.suppress_broadcast = false;
                return pushTextFrom(view, commit.text, .ordinary);
            },
            .scroll => |wheel| {
                if (view.history.selected != null) {
                    view.scrollHistory(-wheel.dy);
                    return .handled;
                }
                if (view.legacy_document) |doc| if (!doc.alternate) {
                    view.pending_pixel_scroll -= wheel.dy;
                    view.flushWorkerScroll();
                    return .handled;
                };
                return .ignored;
            },
            .mouse_down => |mouse| {
                view.traceWorkerPointer("down", mouse.button, mouse.x, mouse.y);
                if (mouse.button == .right) {
                    if (view.worker == null and view.terminal_surface == null) return .ignored;
                    view.cx.setFocus(view.root);
                    view.pasteClipboard() catch |err| view.clipboardError(err);
                    return .handled;
                }
                if (mouse.button == .middle) {
                    const owner = view.worker_menu_owner orelse return .ignored;
                    const handler = view.terminal_menu_handler orelse return .ignored;
                    handler.request(handler.context, owner, mouse.x, mouse.y);
                    return .handled;
                }
                if (mouse.button != .left) return .ignored;
                // Terminal takes keyboard focus on click so keystrokes route here.
                view.cx.setFocus(view.root);
                view.selection.begin(view.presentationPoint(mouse.x, mouse.y));
                return .handled;
            },
            .mouse_move => |mouse| {
                if (view.selection.dragging) {
                    view.selection.update(view.presentationPoint(mouse.x, mouse.y));
                    return .handled;
                }
                return .ignored;
            },
            .mouse_up => |mouse| {
                view.traceWorkerPointer("up", mouse.button, mouse.x, mouse.y);
                if (mouse.button != .left) return .ignored;
                if (view.selection.dragging) {
                    view.selection.update(view.presentationPoint(mouse.x, mouse.y));
                    view.selection.endDrag();
                    // A click without a drag clears the selection instead of
                    // leaving an invisible zero-width highlight behind.
                    if (view.selection.isCollapsed()) {
                        view.selection.clear();
                    } else view.copyWorkerSelection() catch |err| view.clipboardError(err);
                }
                return .handled;
            },
            else => return .ignored,
        }
    }

    /// Menu/shortcut paste entry: same policy path as text_input (multiline
    /// pastes stage for confirmation instead of bypassing it).
    pub fn pushText(view: *TerminalViewNode, bytes: []const u8) ui.events.EventResult {
        return pushTextFrom(view, bytes, .paste);
    }

    fn pushTextFrom(view: *TerminalViewNode, bytes: []const u8, source: @import("../vt/reconnect_replay.zig").Source) ui.events.EventResult {
        if (view.terminal_surface) |surface| {
            if (serviceEditText(view, bytes)) return .stop;
            surface.requestPaste(bytes) catch |err| surface.showError(err);
            return .stop;
        }
        if (view.history.selected != null) return .handled;
        if (bytes.len == 0) return .handled;
        // While a multiline paste awaits confirmation, keystrokes are modal
        // too — otherwise typed characters interleave with a not-yet-sent blob.
        if (view.paste_confirmation_pending) return .handled;
        if (view.local_editor.active) {
            _ = view.local_editor.insert(view.cx.allocator, bytes) catch false;
            view.hideCommandMessage();
            view.renderLocalInput();
            return .handled;
        }

        // ── @ 命令面板 ──────────────────────────────────────────────
        // 面板打开时：可打印字符进入过滤串（不发送远端）；面板开着 + 空过滤
        // 串 + 单个 '@' 即 @@ 转义 → 发送字面 '@'；含控制字节的输入（多行
        // 粘贴、Esc 等）关闭面板并走下面的正常输入路径。
        if (view.palette.isOpen()) {
            if (containsControlByte(bytes)) {
                view.closeCommandPalette();
            } else switch (view.palette.handleChar(view.cx.allocator, bytes)) {
                .none => return .handled,
                .filtered => {
                    view.refreshCommandPaletteRows();
                    return .handled;
                },
                .escape_at => {
                    // @@ 转义：面板已关，发送字面 '@'（line buffer 随之非空，
                    // 行首触发失效，符合预期）。
                    view.pushBytesToWorker("@");
                    return .handled;
                },
            }
        } else if (bytes.len > 0 and bytes[0] == '@' and !containsControlByte(bytes) and
            view.line.atLineStart() and view.preedit == null and !view.archive_read_only and
            ((view.worker == null) or (view.tombstone.allowsRemoteInput() and
                view.remote_input_context.prompt_editing and !view.remote_input_context.alternate_screen)))
        {
            // 行首 '@'（line buffer 为空，见 LineTracker）：打开面板并吞掉该
            // 字符 —— 它不发送远端，直到采纳/执行/@@ 转义。
            view.hideCommandMessage();
            view.openCommandPalette();
            if (bytes.len > 1) {
                _ = view.palette.handleChar(view.cx.allocator, bytes[1..]);
                view.refreshCommandPaletteRows();
            }
            return .handled;
        }
        // ────────────────────────────────────────────────────────────

        switch (view.paste_policy.inspect(bytes)) {
            .safe => view.pushBytesToWorkerFrom(bytes, source),
            .reject => applog.warn(.ui, "paste rejected by policy ({d} bytes)", .{bytes.len}),
            .confirm => {
                // Multiline paste: hold the payload and ask the user. Enter
                // sends it (pumped in queue-sized chunks), Escape drops it.
                view.stashPendingPaste(bytes) catch |err| {
                    view.clipboardError(err);
                    return .handled;
                };
                view.paste_confirmation_pending = true;
            },
        }
        return .handled;
    }

    fn stashPendingPaste(self: *TerminalViewNode, bytes: []const u8) !void {
        const owned = try self.cx.allocator.dupe(u8, bytes);
        self.clearPendingPaste();
        self.pending_paste = owned;
        self.pending_paste_offset = 0;
        self.pending_paste_broadcast = self.local_state.broadcast and !self.suppress_broadcast;
    }

    pub fn clearPendingPaste(self: *TerminalViewNode) void {
        if (self.pending_paste) |owned| self.cx.allocator.free(owned);
        self.pending_paste = null;
        self.pending_paste_offset = 0;
    }

    fn pushBytesToWorker(self: *TerminalViewNode, bytes: []const u8) void {
        self.pushBytesToWorkerFrom(bytes, .application);
    }

    fn pushBytesToWorkerFrom(self: *TerminalViewNode, bytes: []const u8, source: @import("../vt/reconnect_replay.zig").Source) void {
        self.pushBytesToWorkerChecked(bytes, source) catch |err| applog.warn(.ui, "input push failed ({d} bytes): {s}", .{ bytes.len, @errorName(err) });
    }
    fn pushBytesToWorkerChecked(self: *TerminalViewNode, bytes: []const u8, source: @import("../vt/reconnect_replay.zig").Source) !void {
        const worker = self.worker orelse return error.NoTerminal;
        if (self.isHistoryOpen()) {
            worker.discardBufferedInput();
            return error.ReadOnlyTerminal;
        }
        if (!self.tombstone.allowsRemoteInput() and !(source == .ordinary and worker.allowsBufferedOrdinaryInput())) return error.ReadOnlyTerminal;
        try worker.pushInputFrom(bytes, source);
        if (bytes.len > 0 and (source == .ordinary or source == .paste or source == .broadcast)) self.user_input_revision +|= 1;
        if (self.legacy_document) |doc| if (bytes.len > 0) {
            doc.follow = true;
        };
        // 行首 @ 触发的依据：所有成功发往远端的输入都喂给本地 line-buffer
        // 追踪（可打印字符累积、\r/杀行 ctrl 清空、历史回溯等置 unknown，
        // 见 command_palette.LineTracker）。
        // A routed worker write alone proves neither echo nor submission
        // (password prompts also accept bytes). Without an owner-bound surface
        // track @ placement only; never populate command history from raw keys.
        self.line.record(self.cx.allocator, bytes);
        self.refreshCompletion();
        if (self.local_state.allowsBroadcast(true, worker.reconnectState() == .connected, self.isHistoryOpen() or !self.tombstone.allowsRemoteInput(), self.suppress_broadcast)) {
            if (self.input_observer) |observer| observer.on_input(observer.context, self, bytes);
        }
    }

    /// Recipient writes bypass local command parsing and observers. They may
    /// never buffer into a disconnected session or mutate a read-only replay.
    pub fn receiveBroadcast(self: *TerminalViewNode, bytes: []const u8) !void {
        if (self.isHistoryOpen() or !self.tombstone.allowsRemoteInput()) return error.ReadOnlyTerminal;
        if (self.paste_confirmation_pending or self.pending_paste != null) return error.PendingPaste;
        const worker = self.worker orelse return error.NoTerminal;
        if (worker.reconnectState() != .connected) return error.DisconnectedTerminal;
        try worker.pushInputFrom(bytes, .broadcast);
        if (bytes.len > 0) self.user_input_revision +|= 1;
        self.line.record(self.cx.allocator, bytes);
    }

    /// Drains a confirmed paste in input-queue-sized chunks. Called every frame
    /// so a 1 MiB paste flows as capacity frees instead of failing once.
    fn pumpPendingPaste(self: *TerminalViewNode) void {
        if (self.isHistoryOpen() or self.paste_confirmation_pending) return;
        const pending = self.pending_paste orelse return;
        const worker = self.worker orelse return;
        if (!self.tombstone.allowsRemoteInput()) return;
        if (worker.reconnectState() != .connected) return;
        // Queue capacity can free without remote echo. Keep a bounded retry
        // while bytes remain instead of relying on the lifecycle fallback.
        defer if (self.pending_paste != null) self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        const remaining = pending.len - self.pending_paste_offset;
        if (remaining == 0) {
            self.clearPendingPaste();
            return;
        }
        const free = worker.inputFreeCapacity();
        if (free == 0) return;
        const chunk = @min(free, remaining);
        const start = self.pending_paste_offset;
        worker.pushInputFrom(pending[start .. start + chunk], .paste) catch |err| {
            applog.warn(.ui, "paste chunk push failed: {s}", .{@errorName(err)});
            return;
        };
        // 确认后的粘贴分块不走 pushBytesToWorker，这里同样喂 line-buffer
        // 追踪（多行粘贴里的 \r 会按序清空行状态）。
        self.line.record(self.cx.allocator, pending[start .. start + chunk]);
        if (self.pending_paste_broadcast and self.local_state.broadcast) {
            if (self.input_observer) |observer| observer.on_input(observer.context, self, pending[start .. start + chunk]);
        }
        self.user_input_revision +|= 1;
        self.pending_paste_offset += chunk;
        if (self.pending_paste_offset >= pending.len) self.clearPendingPaste();
    }

    pub fn consumeWorkerText(self: *TerminalViewNode, cx: *ui.Cx, worker: *Presentation, seen_generation: *u64, scratch: []u8) !bool {
        const hook = self.frame_hook;
        const before = if (hook) |value| value.thread.reconnectSnapshot() else null;
        if (before) |state| if (!std.meta.eql(state.key, self.status_operation)) {
            // A reconnect retains the VT and TextSlot. Publications already
            // queued before this key was observed still belong to the old key.
            self.status_publication = null;
            self.status_operation = state.key;
            self.status_publication_cutoff = worker.textSlot().generation.load(.acquire);
            if (self.error_hint) |hint| hint.resetFacts();
        };
        // Replay moves the retained VT to the successor before network IO.
        // A failed attempt never gets the normal ready/attached binding.
        if (self.terminal_surface) |previous| if (self.status_operation) |key| {
            if (key.owner == .session and !previous.owner.eql(key.owner.session)) {
                const owner = key.owner.session;
                if (self.worker != worker or previous.owner.session_id != owner.session_id or
                    previous.owner.generation >= owner.generation) return error.StaleOwner;
                const service = worker.terminalService() catch |err| {
                    if (err != error.WorkerBusy) return err;
                    cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                    return false;
                };
                // The control mailbox can advance just before replay authorization.
                if (!service.binding.resource_owner.eql(.{ .session = owner })) {
                    cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                    return false;
                }
                try self.bindTerminalService(service);
            }
        };
        if (self.terminal_surface) |surface| {
            const changed = try self.refreshTerminalService(surface.owner, self.root.isDisplayedInTree());
            seen_generation.* = surface.slot_generation;
            if (changed) if (worker.notificationPublication(surface.owner)) |publication| {
                if (publication) |value| {
                    if (value.text_generation > self.status_publication_cutoff) self.status_publication = .{ .owner = surface.owner, .operation_key = self.status_operation, .revision = value.text_generation, .cols = self.frame_cols, .rows = self.frame_rows, .encoding = .utf8, .frame_version = text_frame.frame_version };
                }
            } else |_| {};
            return changed;
        }
        const previous_generation = seen_generation.*;
        const changed = try self.consumeText(cx, worker.textSlot(), seen_generation, scratch);
        if (changed and !self.isHistoryOpen()) {
            if (worker.copyProjection(cx.allocator)) |captured| {
                var projection = captured;
                defer projection.deinit(cx.allocator);
                if (self.legacy_document == null or !self.legacy_document.?.composed()) {
                    self.row_timestamps = @splat(null);
                    for (projection.visible_rows) |row| if (row.viewport_y < max_grid_rows and !row.continuation) {
                        self.row_timestamps[row.viewport_y] = row.submitted_wallclock_ms orelse row.received_wallclock_ms;
                    };
                }
                self.remote_input_context.alternate_screen = projection.modes.alternate_screen;
            } else |_| {}
            self.refreshLegacyTimestamps();
        }
        if (changed and seen_generation.* != previous_generation and seen_generation.* > self.status_publication_cutoff and !self.isHistoryOpen()) {
            if (hook) |value| if (value.worker == worker and self.worker == worker) {
                const after = value.thread.reconnectSnapshot() orelse return changed;
                if (before) |state| if (state.key != null and state.key.?.owner == .session and std.meta.eql(state.key, after.key) and (state.phase == .active or state.phase == .ready) and (after.phase == .active or after.phase == .ready) and after.failure == null) {
                    // consumeText already admitted these exact wire bytes.
                    if (text_frame.decode(scratch)) |frame| self.status_publication = .{ .owner = state.key.?.owner.session, .operation_key = state.key, .revision = seen_generation.*, .cols = frame.cols, .rows = frame.rows, .encoding = if (std.unicode.utf8ValidateSlice(frame.text)) .utf8 else .unknown, .frame_version = text_frame.frame_version };
                };
            };
        }
        if (!self.isHistoryOpen()) if (self.error_hint) |hint| if (hint.model.enabled and (hint.model.baseline_pending or worker.semanticSequence() > hint.model.seen_sequence)) {
            const expected = hint.model.owner orelse return changed;
            if (before) |state| if (self.worker != null and self.worker.? == worker and hook.?.worker == worker and !hook.?.thread.isStopping() and state.key != null and state.key.?.owner == .session and state.key.?.owner.session.eql(expected)) {
                var projection = try worker.copyProjection(cx.allocator);
                defer projection.deinit(cx.allocator);
                const after = hook.?.thread.reconnectSnapshot() orelse return changed;
                if (std.meta.eql(state.key, after.key)) {
                    if (after.phase == .ended or after.phase == .waiting or after.phase == .closed or after.phase == .releasing) hint.resetFacts() else try hint.observe(expected, &projection);
                }
            };
        };
        return changed;
    }

    pub fn addWorkerFrameHook(self: *TerminalViewNode, cx: *ui.Cx, worker: *Presentation, thread: *Presentation, status: *ui.Node, seen_generation: *u64, scratch: []u8) !void {
        if (self.frame_hook != null) return error.FrameHookAlreadyMounted;
        const hook = try cx.allocator.create(FrameHook);
        errdefer cx.allocator.destroy(hook);
        hook.* = .{ .view = self, .cx = cx, .worker = worker, .thread = thread, .status = status, .seen_generation = seen_generation, .scratch = scratch };
        try cx.addAfterLayoutHook(hook, FrameHook.run);
        // Deliberately NO scope registration: the hook's lifetime is owned by
        // this view (the tab), and removeFrameHook is its sole destroyer —
        // called by closeTab and by Workspace cleanup. A scope entry made the
        // destruction order depend on scope dispose ordering relative to the
        // tab free, which crashed both ways (freed view in hook cleanup /
        // freed hook via the view token).
        self.frame_hook = hook;
        self.status_operation = if (thread.reconnectSnapshot()) |state| state.key else null;
        self.status_publication = null;
        self.status_publication_cutoff = 0;
    }

    /// Ownership transfers only after successful hook registration. The
    /// borrowed variant above remains valid for stack buffers and fixtures.
    pub fn addOwnedWorkerFrameHook(self: *TerminalViewNode, cx: *ui.Cx, worker: *Presentation, thread: *Presentation, status: *ui.Node, seen_generation: *u64, scratch: []u8) !void {
        try self.addWorkerFrameHook(cx, worker, thread, status, seen_generation, scratch);
        self.frame_hook.?.owns_buffers = true;
    }

    /// Detaches and frees the per-frame hook. The view (tab) owns the hook
    /// memory; safe because the caller keeps the tab alive. Idempotent.
    pub fn removeFrameHook(self: *TerminalViewNode, cx: *ui.Cx) void {
        const hook = self.frame_hook orelse return;
        self.frame_hook = null;
        self.status_publication = null;
        self.status_operation = null;
        cx.removeAfterLayoutHook(hook);
        if (hook.owns_buffers) {
            cx.allocator.free(hook.scratch);
            cx.allocator.destroy(hook.seen_generation);
        }
        cx.allocator.destroy(hook);
    }

    fn scheduleWorkerFallback(self: *TerminalViewNode) void {
        // Native surfaces own their caret, pending recording/search/glyph and
        // input deadlines. Output and lifecycle changes wake through worker
        // publications; an idle native pane needs no extra polling frame.
        // The legacy renderer still relies on this tick for its cursor.
        if (self.terminal_surface == null) self.cx.scheduleRedrawAfterNs(250 * std.time.ns_per_ms);
    }

    const FrameHook = struct {
        view: *TerminalViewNode,
        cx: *ui.Cx,
        worker: *Presentation,
        thread: *Presentation,
        status: *ui.Node,
        failed_shown: bool = false,
        last_frame_error: ?anyerror = null,
        paste_prompt_shown: bool = false,
        last_blink_ms: i64 = 0,
        seen_generation: *u64,
        scratch: []u8,
        owns_buffers: bool = false,
        // Smoothness diagnostics: hook cost + wall-clock gap between
        // consecutive runs, bucketed at 120Hz-vsync granularity. On a 120Hz
        // display, any gap > 8.3ms is a dropped vsync (visible jank that the
        // old >33ms threshold was blind to).
        perf_frames: u32 = 0,
        perf_hook_ns: u64 = 0,
        perf_gaps_9: u32 = 0,
        perf_gaps_17: u32 = 0,
        perf_gaps_25: u32 = 0,
        perf_gaps_34: u32 = 0,
        perf_max_gap: i64 = 0,
        perf_consumes: u32 = 0,
        perf_last_run_ms: i64 = 0,
        perf_last_log_ms: i64 = 0,

        fn consume(self: *FrameHook) bool {
            const changed = self.view.consumeWorkerText(self.cx, self.worker, self.seen_generation, self.scratch) catch |err| {
                // A retained disconnected pane can report the same stale
                // owner on every layout pass. Log once per error episode;
                // keep polling so a reconnected provider can recover.
                if (self.last_frame_error == null or self.last_frame_error.? != err) applog.warn(.ui, "frame consume failed: {s}", .{@errorName(err)});
                self.last_frame_error = err;
                return false;
            };
            self.last_frame_error = null;
            return changed;
        }

        fn run(ctx: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
            const self: *FrameHook = @ptrCast(@alignCast(ctx));
            const view = self.view;
            const t0 = wallClockMs();
            if (view.grid_scale != self.cx.window_scale) view.refreshGridScale();

            // 1. Consume any freshly published frame. Text-side errors only
            //    stall the display for one frame; they must never be confused
            //    with connection failures.
            const consumed = self.consume();
            if (consumed) {
                if (view.notification_observer) |observer| if (observer.on_frame) |callback| callback(observer.context);
            }
            view.refreshShellAttachment();

            // 2. Session state transitions (unchanged policy).
            const connection = self.thread.reconnectSnapshot() orelse return .done;
            if (connection.phase == .ended and !self.failed_shown) {
                view.clearPendingPaste();
                view.paste_confirmation_pending = false;
                view.tombstone.end("远端 Shell 已退出");
                view.refreshTombstone();
                self.status.setTextContent(self.cx.allocator, "终端已退出") catch {};
                self.status.markRenderDirty();
                self.failed_shown = true;
                self.cx.requestRedraw();
            }
            if (view.tombstone.state != .active and self.worker.reconnectState() == .connected and self.worker.isAttached()) {
                view.tombstone.restore();
                self.failed_shown = false;
                view.refreshTombstone();
                // 重连后的远端是全新 shell（空提示行）：本地行缓冲追踪同步
                // 清空，行首 '@' 触发保持有效。
                view.line.clearLine();
                view.observed_input_anchor = null;
                view.observed_tab_version = null;
                view.clearObservedSubmission();
                self.status.setTextContent(self.cx.allocator, view.tombstone.banner()) catch {};
                self.status.markRenderDirty();
                self.cx.requestRedraw();
            }
            if (self.thread.hasFailed() and !self.failed_shown) {
                view.clearPendingPaste();
                view.paste_confirmation_pending = false;
                view.tombstone.end("worker failed");
                view.refreshTombstone();
                self.status.setTextContent(self.cx.allocator, view.tombstone.banner()) catch {};
                self.status.markRenderDirty();
                self.failed_shown = true;
                self.cx.requestRedraw();
            }

            // 3. Multiline-paste confirmation hint on the status line.
            if (view.paste_confirmation_pending != self.paste_prompt_shown) {
                self.paste_prompt_shown = view.paste_confirmation_pending;
                const hint: []const u8 = if (view.paste_confirmation_pending)
                    "多行粘贴待确认：Enter 发送 · Esc 取消"
                else
                    view.tombstone.banner();
                self.status.setTextContent(self.cx.allocator, hint) catch {};
                self.status.markRenderDirty();
                self.cx.requestRedraw();
            }

            // A read-only history view cannot carry unsent keys into a later
            // connection. Paste approvals were already revoked on loss.
            if (view.isHistoryOpen()) self.worker.discardBufferedInput();
            if (view.legacy_document) |doc| {
                view.flushWorkerScroll();
                if (!doc.flushRecording()) view.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
                const palette_changed = doc.setColors(@import("builtin_records_styles.zig").colors());
                const metric_changed = doc.setCellWidth(view.cell_width);
                const height_changed = doc.setRowHeight(view.cell_height);
                if (palette_changed or metric_changed or height_changed) _ = view.refreshLegacyDocument() catch false;
            }
            // 4. Pump a confirmed paste in queue-sized chunks.
            view.pumpPendingPaste();

            // 5. Cursor blink on a wall clock — independent of VT output, so
            //    the cursor keeps blinking on an idle shell. New output snaps
            //    the cursor back on.
            const now_ms = wallClockMs();
            if (consumed) {
                view.cursor_visible = true;
                self.last_blink_ms = now_ms;
            } else if (now_ms - self.last_blink_ms >= blink_interval_ms) {
                self.last_blink_ms = now_ms;
                view.cursor_visible = !view.cursor_visible;
            }

            // 6. Focus border + overlays follow layout every frame; PTY/grid
            //    size tracks the content rect.
            view.updateMetrics();
            if (view.search_open) {
                if (view.search_view) |*search_view| search_view.fitPane(view.root.rectFromWorldOrFallback().w);
                view.refreshSearchMarks() catch {};
            }
            view.syncGridSize();
            view.updateFocusBorder();
            view.renderOverlays();
            // 7. Status-bar grid label (dirty-checked).
            view.updateGridStatus();
            // 8. @ 命令面板：开着时按光标行重锚定（几何脏检查跳过静止帧；
            //    行内容刷新是事件驱动的，不走这里）。
            view.renderCommandPalette();
            view.renderLocalInput();
            view.renderCompletion();

            // Diagnostics: hook cost + inter-run gap histogram at 120Hz
            // granularity. Gaps 9-17ms = 1 dropped 120Hz vsync; 17-25 = 2;
            // 25-34 = 3; >34 = catastrophic. Old >33ms-only counter was
            // blind to all of these on a ProMotion display.
            if (self.perf_last_run_ms != 0) {
                const gap = t0 - self.perf_last_run_ms;
                if (gap > 34) {
                    self.perf_gaps_34 += 1;
                } else if (gap > 25) {
                    self.perf_gaps_25 += 1;
                } else if (gap > 17) {
                    self.perf_gaps_17 += 1;
                } else if (gap > 9) {
                    self.perf_gaps_9 += 1;
                }
                if (gap > self.perf_max_gap) self.perf_max_gap = gap;
            }
            self.perf_last_run_ms = t0;
            if (consumed) self.perf_consumes += 1;
            self.perf_hook_ns +%= @as(u64, @intCast(wallClockMs() - t0)) * std.time.ns_per_ms;
            self.perf_frames += 1;
            if (t0 - self.perf_last_log_ms >= 2000) {
                if (self.perf_last_log_ms != 0) {
                    std.log.debug("[ui-perf] frames={d} consumes={d} hook_us={d} gaps[9/17/25/34+]={d}/{d}/{d}/{d} max={d}ms", .{
                        self.perf_frames,
                        self.perf_consumes,
                        self.perf_hook_ns / @as(u64, self.perf_frames) / 1000,
                        self.perf_gaps_9,
                        self.perf_gaps_17,
                        self.perf_gaps_25,
                        self.perf_gaps_34,
                        self.perf_max_gap,
                    });
                }
                self.perf_frames = 0;
                self.perf_consumes = 0;
                self.perf_hook_ns = 0;
                self.perf_gaps_9 = 0;
                self.perf_gaps_17 = 0;
                self.perf_gaps_25 = 0;
                self.perf_gaps_34 = 0;
                self.perf_max_gap = 0;
                self.perf_last_log_ms = t0;
            }

            view.scheduleWorkerFallback();
            return .done;
        }
    };

    fn onWorkerKeyDown(key: ui.events.KeyCode, modifiers: ui.events.Modifiers, context: ?*anyopaque) ui.events.EventResult {
        const raw = context orelse return .ignored;
        const view: *TerminalViewNode = @ptrCast(@alignCast(raw));
        if (view.cx.focus_manager.getFocused() != view.root) return .ignored;
        if (view.history.selected != null and key == .escape) {
            if (view.search_open) {
                view.closeSearch();
                return .handled;
            }
            view.closeHistory();
            return .handled;
        }
        // History replay is intentionally read-only, but selection and Cmd+C
        // remain available. Handle copy before the no-worker early return.
        if (view.history.selected != null and key == .c and ui.events.primaryModifier(modifiers)) {
            if (view.selection.normalized()) |selection| {
                if (view.copyHistorySelection(selection, view.cx.allocator)) |text| {
                    defer view.cx.allocator.free(text);
                    _ = view.copySelectionToClipboard(view.cx, text);
                } else |err| {
                    applog.warn(.ui, "history copySelection failed: {s}", .{@errorName(err)});
                }
            }
            return .handled;
        }
        if (view.history.selected != null) {
            if (key == .f and ui.events.primaryModifier(modifiers)) {
                view.openSearch();
                return .handled;
            }
            if (key == .home or key == .end or key == .page_up or key == .page_down) {
                if (view.history_reading) |*reading| {
                    switch (key) {
                        .home => reading.seek(0),
                        .end => reading.seek(1),
                        .page_up => reading.scroll(-view.historyViewportHeight()),
                        .page_down => reading.scroll(view.historyViewportHeight()),
                        else => {},
                    }
                    view.renderHistoryReading() catch {};
                }
                return .handled;
            }
        }
        view.text_input_modified = modifiers.ctrl or modifiers.alt or modifiers.super or modifiers.shift;
        view.suppress_broadcast = modifiers.ctrl or modifiers.alt or modifiers.super or modifiers.shift;
        defer view.suppress_broadcast = false;

        // IME composition owns the keyboard: Return commits a candidate and
        // Escape cancels — forwarding those bytes to the remote here would
        // interleave stray \r/\x1b with the committed Chinese text.
        if (view.history.selected != null and key == .escape) {
            view.closeHistory();
            return .handled;
        }
        if (view.history.selected != null) return .handled;
        if (view.preedit != null) return .handled;
        if (view.local_editor.active) {
            _ = view.handleLocalEditorKey(key, modifiers);
            return .handled;
        }

        // Pending multiline paste is modal: Enter confirms, Escape cancels.
        if (view.paste_confirmation_pending) {
            switch (key) {
                .@"return" => view.paste_confirmation_pending = false, // pump starts next frame
                .escape => {
                    view.paste_confirmation_pending = false;
                    view.clearPendingPaste();
                },
                else => {},
            }
            return .handled;
        }

        if (view.handleCompletionKey(key, modifiers)) return .handled;

        // @ 命令面板优先接管导航键（↑↓/→/↵/Esc/Backspace，裸键）；
        // .forward（Tab/←/翻页/修饰组合…）继续走下面的终端正常路径。
        if (view.editPaletteKey(key, modifiers)) return .handled;
        if (view.palette.isOpen()) {
            if (key == .tab) {
                _ = view.palette.handleKey(view.cx.allocator, .adopt);
                view.commitPaletteCommand(false);
                return .handled;
            }
            if (key == .@"return" and view.palette.matchCount() == 0) {
                view.adoptUnknownCommand();
                return .handled;
            }
            const palette_key = paletteKeyFrom(key, modifiers);
            const result = view.palette.handleKey(view.cx.allocator, palette_key);
            if (result != .forward) {
                switch (result) {
                    // 键盘路径不产生 escape_at（@@ 转义来自 text_input）；防御
                    // 性按字面 '@' 发送，与 handleChar 的语义一致。
                    .escape_at => view.pushBytesToWorker("@"),
                    .adopt => view.commitPaletteCommand(false),
                    .execute => view.commitPaletteCommand(true),
                    .close => view.closeCommandPalette(),
                    .none => view.refreshCommandPaletteSelection(),
                    .forward => unreachable,
                }
                return .handled;
            }
        }

        if (view.worker == null) {
            if (key == .f and ui.events.primaryModifier(modifiers)) view.openSearch();
            return .handled;
        }
        const worker = view.worker.?;
        if (key == .c and ui.events.primaryModifier(modifiers)) {
            if (view.selection.normalized()) |selection| {
                if (worker.copySelection(selection, view.cx.allocator)) |text| {
                    defer view.cx.allocator.free(text);
                    _ = view.copySelectionToClipboard(view.cx, text);
                } else |err| {
                    applog.warn(.ui, "copySelection failed: {s}", .{@errorName(err)});
                }
            }
            return .handled;
        }

        if (modifiers.ctrl and !modifiers.super) {
            if (controlByteForKey(key)) |byte| {
                view.pushBytesToWorkerChecked(&.{byte}, .ordinary) catch |err| {
                    applog.warn(.ui, "control key push failed: {s}", .{@errorName(err)});
                    return .handled;
                };
                if (view.error_hint) |hint| if (hint.model.owner) |owner| {
                    hint.model.acceptedInput(owner, byte == 3 and !modifiers.alt and !modifiers.shift and worker.reconnectState() == .connected and !view.remote_input_context.alternate_screen);
                };
                return .handled;
            }
        }

        if (!view.tombstone.allowsRemoteInput() and !worker.allowsBufferedOrdinaryInput()) return .handled;
        // No .space case: space is delivered as text_input, and handling it
        // here too would send it twice.
        const bytes: []const u8 = switch (key) {
            .escape => "\x1b",
            .tab => "\t",
            .@"return" => "\r",
            .delete => "\x7f",
            .forward_delete => "\x1b[3~",
            .home => "\x1b[H",
            .end => "\x1b[F",
            .page_up => "\x1b[5~",
            .page_down => "\x1b[6~",
            .left => "\x1b[D",
            .right => "\x1b[C",
            .up => "\x1b[A",
            .down => "\x1b[B",
            else => return .ignored,
        };
        view.pushBytesToWorkerFrom(bytes, .ordinary);
        return .handled;
    }

    /// Copy already-extracted VT selection text through Zenit native clipboard service.
    /// ZeroWork does not own or bridge AppKit clipboard APIs.
    pub fn copySelectionToClipboard(_: *TerminalViewNode, cx: *ui.Cx, text: []const u8) bool {
        return ui.platform_services.clipboardSetText(cx.system_sdk, text);
    }

    pub const ExportKind = enum { selection, retained_session };

    /// Freeze the text before the window's destination sheet opens.
    pub fn exportText(self: *TerminalViewNode, cx: *ui.Cx, kind: ExportKind) !void {
        const Jobs = @import("session_export_jobs.zig");
        const manager = Jobs.Manager.forCx(cx) orelse return error.WorkspaceUnavailable;
        const text = switch (kind) {
            .selection => (try self.copySelectionText(cx.allocator)) orelse return error.NoSelection,
            .retained_session => if (self.history.current()) |entry| try cx.allocator.dupe(u8, if (entry.search) |document| document.text else text_frame.decode(entry.wire).?.text) else if (self.terminal_surface) |surface| blk: {
                var captured = try surface.service.searchSnapshot(cx.allocator);
                defer captured.deinit(cx.allocator);
                break :blk try cx.allocator.dupe(u8, captured.document.text);
            } else try self.legacySearchText(cx.allocator),
        };
        defer cx.allocator.free(text);
        const owned = try std.heap.c_allocator.dupe(u8, text);
        try manager.selectDestination(.{ .text = owned }, .txt, if (kind == .selection) "terminal-selection.txt" else "terminal-session.txt");
    }

    /// Plain text without frame metadata: connection banner, tombstone notes.
    /// Lands on row 0 of the row pool (frames will overwrite it once data
    /// arrives).
    pub fn setOutput(self: *TerminalViewNode, cx: *ui.Cx, content: []const u8) !void {
        const node = self.ensureRowNode(cx, 0) catch return;
        try node.setTextContent(cx.allocator, content);
        node.markRenderDirty();
        // Sync the dirty-check cache: without this, consumeText's first
        // frame with an empty line 0 matches the stale cache ("") and skips
        // the update — the banner stays on screen after clear.
        if (self.row_texts[0].len > 0) cx.allocator.free(self.row_texts[0]);
        self.row_texts[0] = cx.allocator.dupe(u8, content) catch &[_]u8{};
    }

    fn historyContentPadding(self: *const TerminalViewNode) ui.Padding {
        return if (self.terminal_surface == null or self.history.selected != null) @import("terminal_styles.zig").contentPadding(self.terminal_grouped) else .ZERO;
    }
    fn legacyGutterWidth(self: *const TerminalViewNode) f32 {
        return if ((self.terminal_surface == null or self.history.selected != null) and self.local_state.timestamp_gutter and !self.remote_input_context.alternate_screen) (@import("terminal_styles.zig").timestampWidth(self.cx, self.terminal_font_family_id, self.text_rendering.font_ligatures) + @import("terminal_styles.zig").timestamp_gap) else 0;
    }
    fn refreshLegacyTimestamps(self: *TerminalViewNode) void {
        if (self.terminal_surface != null and self.history.selected == null) return;
        const width = self.legacyGutterWidth();
        // Timestamp refresh must keep the same fractional origin as replay rows.
        self.rows_box.style.padding.top = self.historyContentPadding().top - (if (self.history_reading) |reading| reading.position.pixel else 0);
        self.rows_box.style.padding.bottom = self.historyContentPadding().bottom;
        self.rows_box.style.padding.left = width + self.historyContentPadding().left;
        self.rows_box.style.padding.right = self.historyContentPadding().right;
        self.rows_box.markLayoutDirty();

        for (0..max_grid_rows) |row| {
            const at = self.row_timestamps[row];
            if (width == 0 or at == null or row >= self.frame_rows or std.mem.trim(u8, self.row_texts[row], " \t\r\n").len == 0) {
                if (self.timestamp_nodes[row]) |node| node.setDisplay(.none);
                continue;
            }
            if (self.timestamp_nodes[row] == null) {
                const node = ui.textStyled(self.cx, overlay_styles.timestampText, "") catch continue;
                node.meta.ownership.meta.test_id = "terminal.timestamp";
                node.style.position = .absolute;
                self.rows_box.appendChild(self.cx.allocator, node) catch continue;
                self.timestamp_nodes[row] = node;
            }
            const node = self.timestamp_nodes[row].?;
            var stamp: [8]u8 = undefined;
            const text = @import("terminal_surface_input.zig").localTimestamp(&stamp, at.?) catch continue;
            node.setTextContent(self.cx.allocator, text) catch continue;
            var props = node.getText().?;
            props.font_family = self.terminal_font_family_id;
            props.use_monospace_font = self.terminal_font_family_id == 0;
            props.color = app_theme.current().fg_3;
            props.line_height = self.cell_height / props.font_size;
            self.text_rendering.apply(&props, self.textBackground());
            node.setText(props);
            const timestamp_width = width - @import("terminal_styles.zig").timestamp_gap;
            node.style.width = .{ .px = timestamp_width };
            node.style.height = .{ .px = self.cell_height };
            @import("builtin_records_styles.zig").place(self.cx, node, self.historyContentPadding().left, self.rows_box.style.padding.top + self.presentationRowY(row), timestamp_width, self.cell_height);
            node.setDisplay(.flex);
            node.markLayoutDirty();
        }
        self.cx.requestRedraw();
    }

    /// Recomputes the cell grid origin from the output node's world rect.
    /// Cell size is the MEASURED monospace advance / row pitch — not a
    /// rect-division approximation — so overlay geometry matches glyph
    /// positions exactly.
    fn updateMetrics(self: *TerminalViewNode) void {
        if (self.isHistoryOpen()) if (self.history_surface) |surface| {
            const canvas = surface.root.globalRect();
            self.metrics.origin_x = canvas.x + surface.contentPadding().left + surface.bodyX();
            self.metrics.origin_y = canvas.y + surface.contentPadding().top;
            self.metrics.cell_width = surface.options.cell_width;
            self.metrics.cell_height = surface.options.row_height;
            self.metrics.cols = self.frame_cols;
            return;
        };
        if (!self.isHistoryOpen()) if (self.terminal_surface) |surface| {
            const canvas = surface.root.globalRect();
            self.metrics.origin_x = canvas.x + surface.contentPadding().left + surface.bodyX();
            self.metrics.origin_y = canvas.y + surface.contentPadding().top;
            self.metrics.cell_width = surface.options.cell_width;
            self.metrics.cell_height = surface.options.row_height;
            self.metrics.cols = self.frame_cols;
            return;
        };
        // Native mouse coordinates are window-global. World layout stores a
        // parent-local rect, so accumulate the pane/sidebar/tab offsets once.
        const rect = self.rows_box.globalRect();
        if (rect.w <= 0 or rect.h <= 0) return;
        self.metrics = .{
            .origin_x = rect.x + self.rows_box.style.padding.left,
            .origin_y = rect.y + self.rows_box.style.padding.top,
            .cell_width = self.cell_width,
            .cell_height = self.cell_height,
            .cols = if (self.frame_cols > 0) self.frame_cols else 80,
        };
        if (@import("../platform/runtime_mode.zig").automation and (self.pointer_trace_metrics == null or !std.meta.eql(self.pointer_trace_metrics.?, self.metrics))) {
            self.pointer_trace_metrics = self.metrics;
            std.debug.print("TERMINAL_POINTER_METRICS {{\"node_id\":{d},\"origin_x\":{d},\"origin_y\":{d},\"cell_width\":{d},\"cell_height\":{d},\"cols\":{d}}}\n", .{ self.root.id, self.metrics.origin_x, self.metrics.origin_y, self.metrics.cell_width, self.metrics.cell_height, self.metrics.cols });
        }
    }

    /// Keeps the remote PTY and local VT grid in sync with the on-screen
    /// content area. Called every frame; only acts when the cell-fit dims
    /// actually changed. The first frame immediately grows the 80×24 default.
    fn syncGridSize(self: *TerminalViewNode) void {
        if (self.isHistoryOpen() or self.archive_read_only) return;
        if (self.terminal_surface != null) return;
        const worker = self.worker orelse return;
        if (!self.has_frame) return;
        const rect = self.rows_box.rectFromWorldOrFallback();
        if (rect.w <= 0 or rect.h <= 0) return;
        const target_cols: u16 = @intFromFloat(std.math.clamp(@floor(@max(0, rect.w - self.rows_box.style.padding.left - self.rows_box.style.padding.right) / self.cell_width), 2, 500));
        const target_rows: u16 = @intFromFloat(std.math.clamp(@floor(@max(0, rect.h - self.rows_box.style.padding.top - self.rows_box.style.padding.bottom) / self.cell_height), 2, 300));
        if (target_cols == self.frame_cols and target_rows == self.frame_rows) return;
        if (worker.reconnectState() != .connected) return;
        worker.requestResize(target_cols, target_rows);
    }

    /// Borderless terminal: no focus-border updates (user rejected the
    /// frame; tab highlighting carries the focus signal).
    fn updateFocusBorder(self: *TerminalViewNode) void {
        _ = self;
    }

    fn renderOverlays(self: *TerminalViewNode) void {
        const clip: ?[4]f32 = if (self.history.selected == null and self.legacy_document != null and self.legacy_document.?.pixel_scrolling and !self.legacy_document.?.alternate) blk: {
            const bounds = self.rows_box.globalRect();
            const padding = self.rows_box.style.padding;
            break :blk .{ bounds.x, bounds.y + padding.top, bounds.w, @min(@max(0, bounds.h - padding.top - padding.bottom), @as(f32, @floatFromInt(self.legacy_document.?.height)) * self.cell_height) };
        } else null;
        self.cx.setNodeExternalClipRect(self.cursor_overlay.id, clip);
        self.renderInputLineHighlight();
        self.renderSelectionOverlays();
        for (self.selection_overlays[0..self.selection_overlay_len]) |node| self.cx.setNodeExternalClipRect(node.id, clip);
        self.renderCursorOverlay();
    }

    fn renderCursorOverlay(self: *TerminalViewNode) void {
        if (self.terminal_surface != null) {
            self.cursor_overlay.setDisplay(.none);
            self.cursor_cache.placed = false;
            return;
        }
        const rows: u32 = if (self.frame_rows > 0) self.frame_rows else 24;
        const cols: u32 = if (self.frame_cols > 0) self.frame_cols else 80;
        const cursor = self.frame_cursor;
        if ((!self.has_frame and !self.local_editor.active and !self.palette.isOpen()) or !cursor.visible or cursor.row >= rows or cursor.col > cols) {
            hideOverlay(self.cursor_overlay, &self.cursor_cache);
            return;
        }
        const focused = self.cx.focus_manager.getFocused();
        const has_focus = self.pane_active and self.cx.window_active and focused == self.root;
        const hollow = !has_focus and self.cursor_style == .block;
        const color = app_theme.current().accent;
        self.cursor_overlay.setBackground(if (hollow) ui.Color.TRANSPARENT else color);
        self.cursor_overlay.setBorderColor(color);
        const stroke: f32 = if (hollow) 1 else 0;
        if (self.cursor_overlay.style.border.width != stroke) self.cursor_overlay.setBorderWidth(stroke);
        if (has_focus and !self.cursor_visible) {
            hideOverlay(self.cursor_overlay, &self.cursor_cache);
            return;
        }
        const root_rect = self.root.globalRect();
        var x = self.metrics.origin_x - root_rect.x + @as(f32, @floatFromInt(cursor.col)) * self.metrics.cell_width;
        var y = self.metrics.origin_y - root_rect.y + self.presentationRowY(cursor.row);
        x += self.localInputCaretAdvance();
        // During IME composition the block cursor sits after the preedit run.
        if (self.preedit) |composition| {
            x += self.localInputAdvance(composition);
        }
        var width = self.metrics.cell_width;
        var height = self.metrics.cell_height;
        switch (self.cursor_style) {
            .block => {},
            .bar => width = @min(width, 2),
            .underline => {
                height = @min(height, 2);
                y += self.metrics.cell_height - height;
            },
        }
        placeOverlay(self.cursor_overlay, &self.cursor_cache, x, y, width, height);
    }

    fn renderSelectionOverlays(self: *TerminalViewNode) void {
        const selection = self.selection.normalized() orelse {
            for (self.selection_overlays[0..self.selection_overlay_len], 0..) |node, index| hideOverlay(node, &self.selection_caches[index]);
            return;
        };
        const rows: u32 = if (self.frame_rows > 0) self.frame_rows else 24;
        const cols: u32 = if (self.frame_cols > 0) self.frame_cols else 80;
        const last_row: u32 = @min(@as(u32, @intCast(@min(selection.end_row, @as(u64, rows - 1)))), rows - 1);
        const start_row: u32 = @intCast(@min(selection.start_row, @as(u64, rows - 1)));
        const root_rect = self.root.globalRect();

        var used: usize = 0;
        var row = start_row;
        while (row <= last_row) : (row += 1) {
            const col_start: u32 = if (row == start_row) @min(@as(u32, selection.start_col), cols) else 0;
            const col_end: u32 = if (row == last_row) @min(@as(u32, selection.end_col), cols) else cols;
            if (col_end <= col_start) continue;
            if (used == self.selection_overlays.len) break; // long selections clip visually
            if (used == self.selection_overlay_len) {
                // Service-backed terminals own their selection in Surface.
                // Legacy panes only need nodes for rows actually selected.
                const node = makeOverlay(self.cx, app_theme.current().selection, 1) catch break;
                self.root.appendChild(self.cx.allocator, node) catch {
                    self.cx.destroyDetached(node);
                    break;
                };
                self.selection_overlays[used] = node;
                self.selection_overlay_len += 1;
            }
            const x = self.metrics.origin_x - root_rect.x + self.row_layouts[@min(row, max_grid_rows - 1)].shift_x + @as(f32, @floatFromInt(col_start)) * self.metrics.cell_width;
            const y = self.metrics.origin_y - root_rect.y + self.presentationRowY(row);
            const w = @as(f32, @floatFromInt(col_end - col_start)) * self.metrics.cell_width;
            placeOverlay(self.selection_overlays[used], &self.selection_caches[used], x, y, w, self.metrics.cell_height);
            used += 1;
        }
        for (self.selection_overlays[used..self.selection_overlay_len], used..) |node, index| hideOverlay(node, &self.selection_caches[index]);
    }

    /// Renders the current terminal view: frame baseline (text + spans) with
    /// any active IME preedit appended at the caret, underlined. Always
    /// rebuilt from the baselines — never from the output node — so repeated
    /// composition edits cannot double-append.
    fn setPreedit(self: *TerminalViewNode, text: []const u8) void {
        self.freePreedit(self.cx);
        if (text.len > 0) {
            self.preedit = self.cx.allocator.dupe(u8, text) catch null;
        }
        self.refreshCursorRow();
    }
    fn clearPreedit(self: *TerminalViewNode) void {
        if (self.preedit == null) return;
        self.freePreedit(self.cx);
        self.refreshCursorRow();
    }
    fn freePreedit(self: *TerminalViewNode, cx: *ui.Cx) void {
        if (self.preedit) |owned| cx.allocator.free(owned);
        self.preedit = null;
    }

    /// Rewrites the cursor row node with cached base + preedit. Called when
    /// preedit starts/changes/ends and the row pool already has content.
    fn refreshCursorRow(self: *TerminalViewNode) void {
        if (self.local_editor.active) self.renderLocalInput();
        const cx = self.cx;
        const cursor_row: usize = @intCast(@min(self.frame_cursor.row, max_grid_rows - 1));
        const node = self.row_nodes[cursor_row] orelse return;
        var props = node.getText() orelse return;
        const base = self.row_texts[cursor_row];
        const preedit = if (self.local_editor.active) "" else self.preedit orelse "";
        if (preedit.len > 0) {
            const combined = cx.allocator.alloc(u8, base.len + preedit.len) catch return;
            defer cx.allocator.free(combined);
            @memcpy(combined[0..base.len], base);
            @memcpy(combined[base.len..], preedit);
            props.setContent(cx.allocator, combined) catch return;
            if (props.spans_owned) cx.allocator.free(props.spans);
            var spans: std.ArrayList(ui.types.TextSpan) = .empty;
            defer spans.deinit(cx.allocator);
            spans.append(cx.allocator, .{
                .start = @intCast(base.len),
                .end = @intCast(base.len + preedit.len),
                .underline = true,
            }) catch return;
            props.spans = spans.toOwnedSlice(cx.allocator) catch return;
            props.spans_owned = true;
        } else {
            props.setContent(cx.allocator, base) catch return;
            if (props.spans_owned) cx.allocator.free(props.spans);
            props.spans = &.{};
            props.spans_owned = false;
        }
        node.setText(props);
        node.markRenderDirty();
        cx.requestRedraw();
    }
    /// Releases view-owned frame buffers (tab teardown).
    pub fn releaseBuffers(self: *TerminalViewNode, cx: *ui.Cx) void {
        if (self.history_dragging) cx.releasePointerCapture();
        self.setHistoryHost(null) catch {};
        cx.removeAfterLayoutHook(self);
        if (self.history_live) |*live| live.deinit();
        self.history_live = null;
        if (self.history_reading) |*reading| reading.deinit();
        self.history_reading = null;
        if (self.history_surface) |surface| {
            self.clearServiceSearch();
            self.history_surface = null;
            surface.destroy();
            self.history_surface_width = 0;
            self.history_surface_height = 0;
        }
        if (self.history_player_owned) {
            if (self.history_player) |player| player.destroy();
        }
        self.history_player = null;
        self.history_player_owned = false;
        self.history_hook_registered = false;
        cx.setNodeExternalClipRect(self.rows_box.id, null);
        cx.setNodeExternalClipRect(self.cursor_overlay.id, null);
        for (self.selection_overlays[0..self.selection_overlay_len]) |node| cx.setNodeExternalClipRect(node.id, null);
        if (self.error_hint) |hint| hint.destroy();
        self.error_hint = null;
        if (self.terminal_surface) |surface| self.unbindTerminalService(surface.owner);
        if (self.legacy_document) |doc| {
            doc.deinit();
            cx.allocator.destroy(doc);
            self.legacy_document = null;
        }
        self.clearPreedit();
        if (self.terminal_font_family) |family| cx.allocator.free(family);
        self.terminal_font_family = null;
        for (&self.row_texts, &self.row_span_sets) |*text, *spans| {
            if (text.len > 0) cx.allocator.free(text.*);
            text.* = &[_]u8{};
            if (spans.len > 0) cx.allocator.free(spans.*);
            spans.* = &.{};
        }
        // @ 命令面板：状态机缓冲 + 动态行节点（卡片本体随 tab 节点树销毁）。
        self.palette.close();
        self.palette.deinit(cx.allocator);
        self.trusted_draft.deinit(cx.allocator);
        self.clearTrustedSnapshot();
        self.completion.deinit();
        for (self.completion_rows.items) |node| {
            self.completion_scroll.content.removeChild(node);
            cx.destroyDetached(node);
        }
        self.completion_rows.deinit(cx.allocator);
        self.completion_scope.dispose();
        self.builtin_completion.deinit(cx.allocator);
        self.local_editor.deinit(cx.allocator);
        self.line.deinit(cx.allocator);
        // Detach while the Input's event contexts are still alive: clearing
        // focused search must finish blur before its scope releases them.
        if (self.search_view) |view| {
            if (view.root.parent) |parent| cx.detachChild(parent, view.root);
        }
        if (self.search_scope) |scope| {
            if (!scope.disposed) scope.dispose();
            self.search_scope = null;
        }
        if (self.search_view) |view| {
            cx.destroyDetached(view.root);
            self.search_view = null;
        }
        self.search.deinit();
        self.history.deinit();
        self.history_search_wire.deinit(cx.allocator);
        self.search_marks.deinit(cx.allocator);
        self.setParameterThemePreview(null);
        self.clearParameterRows();
        self.parameter_rows.deinit(cx.allocator);
        self.parameter_items.deinit(cx.allocator);
        self.parameter_filter.deinit(cx.allocator);
        self.clearPaletteRowChildren();
        self.palette_rows.deinit(cx.allocator);
        self.palette_scope.dispose();
    }
    /// Consume an owned UTF-8 frame published by the worker. The frame header
    /// carries the real VT cursor and grid; ANSI styles decode into text
    /// spans so colors/bold render through the theme base style.
    /// Consume an owned UTF-8 frame published by the worker. Ghostty-style
    /// damage tracking: the frame text is split into grid lines and each row
    /// is compared against its cached content — identical rows are skipped
    /// entirely (no setText, no shape, no layout), so the per-update cost is
    /// proportional to actual changes instead of the full viewport.
    pub fn consumeText(
        self: *TerminalViewNode,
        cx: *ui.Cx,
        text_slot: *TextSlot,
        seen_generation: *u64,
        scratch: []u8,
    ) !bool {
        const payload = try text_slot.take(seen_generation.*, scratch) orelse return false;
        seen_generation.* = payload.generation;
        const frame = text_frame.decode(payload.text) orelse {
            applog.warn(.ui, "terminal frame decode failed: {d} bytes", .{payload.text.len});
            return false;
        };
        if (self.legacy_document) |doc| if (doc.composed()) return self.refreshLegacyDocument();
        self.cx.setNodeExternalClipRect(self.rows_box.id, null);
        try self.recordingHistory().append(wallClockMs(), payload.text);
        if (self.history.selected != null) return false;
        return self.renderFrame(cx, frame);
    }

    fn refreshLegacyDocument(self: *TerminalViewNode) !bool {
        const doc = self.legacy_document orelse return false;
        var snapshot = try doc.service().snapshot(self.cx.allocator);
        defer snapshot.deinit(self.cx.allocator);
        const bounds = self.rows_box.globalRect();
        const padding = self.rows_box.style.padding;
        self.cx.setNodeExternalClipRect(self.rows_box.id, if (doc.pixel_scrolling and !doc.alternate) .{ bounds.x, bounds.y + padding.top, bounds.w, @min(@max(0, bounds.h - padding.top - padding.bottom), @as(f32, @floatFromInt(snapshot.projection.rows)) * self.cell_height) } else null);
        if (self.live_scrollbar == null) self.live_scrollbar = try @import("terminal_scrollbar.zig").mount(self.cx, self.root);
        const range = snapshot.projection.scrollback;
        @import("terminal_scrollbar.zig").update(self.cx, self.live_scrollbar.?, range.total_rows, range.viewport_offset, range.viewport_rows, !snapshot.projection.modes.alternate_screen);
        const reuse_source = if (self.recordingHistory().latest()) |last| !self.isHistoryOpen() and last.search != null and last.search.?.source_version == snapshot.projection.version else false;
        if (reuse_source) {
            try self.recordingHistory().replaceLatestProjection(&snapshot.projection);
        } else {
            try self.recordingHistory().appendProjection(wallClockMs(), &snapshot.projection);
            const retain_search = if (doc.cached) |document| self.recordingHistory().canAttachSearch(document) else true;
            if (retain_search) {
                if (doc.service().searchSnapshot(std.heap.page_allocator)) |captured| {
                    self.recordingHistory().attachSearchWithAllocator(captured.document, std.heap.page_allocator);
                } else |_| {}
            }
        }
        if (self.isHistoryOpen()) return false;
        const foreground = ui.Color.hex(snapshot.projection.colors.foreground);
        if (!ui.Color.eql(self.base_fg, foreground)) self.setThemeColors(foreground, self.idle_border_color, self.focus_border_color);
        var live_frame = text_frame.decode(self.recordingHistory().latest().?.wire).?;
        live_frame.rows = @intCast(@min(snapshot.projection.visible_rows.len, max_grid_rows));
        // History frames deliberately omit the cursor. Live presentation must
        // restore its coordinates as well as visibility from the same snapshot.
        live_frame.cursor = .{ .row = snapshot.projection.cursor.row, .col = snapshot.projection.cursor.col, .visible = snapshot.projection.cursor.visible };
        const rendered = try self.renderFrame(self.cx, live_frame);
        self.refreshLegacyTimestamps();
        self.renderLocalInput();
        self.renderOverlays();
        return rendered;
    }
    fn presentationRowY(self: *const TerminalViewNode, row: usize) f32 {
        if (self.history.selected == null) if (self.terminal_surface) |surface| return surface.presentationY(row);
        return @import("terminal_record_geometry.zig").rowY(self.row_layouts[@min(row, max_grid_rows - 1)], row, self.cell_height);
    }
    fn presentationPoint(self: *const TerminalViewNode, x: f32, y: f32) terminal_selection.Point {
        var metrics = self.metrics;
        var row: usize = 0;
        const local_y = y - metrics.origin_y;
        while (row + 1 < self.frame_rows and row + 1 < max_grid_rows) : (row += 1) {
            if (local_y < self.presentationRowY(row) + self.cell_height) break;
            if (local_y < self.presentationRowY(row + 1) - self.row_layouts[row + 1].before * 0.5) break;
        }
        metrics.origin_x += self.row_layouts[row].shift_x;
        const result = metrics.pointAt(x, metrics.origin_y);
        return .{ .row = row, .col = result.col };
    }
    fn updateHistoricalCommandHover(self: *TerminalViewNode) void {
        var hovered: ?u64 = null;
        const bounds = self.rows_box.globalRect();
        if (bounds.contains(self.cx.mouse_x, self.cx.mouse_y)) {
            for (self.history_command_cover, 0..) |id, index| {
                const top = bounds.y + self.rows_box.style.padding.top + self.presentationRowY(index);
                if (id != null and self.cx.mouse_y >= top and self.cx.mouse_y < top + self.cell_height) {
                    hovered = id;
                    break;
                }
            }
        }
        for (self.history_command_info, self.history_command_ids) |node, id| if (node) |label| {
            label.setDisplay(if (self.command_info_visible and id != null and self.selection.anchor == null and (hovered == null or hovered.? != id.?)) .flex else .none);
        };
    }
    fn renderHistoricalCommands(self: *TerminalViewNode, presentation: []const history_replay.Timeline.PresentationRow) !void {
        const vt = @import("../vt/snapshot.zig");
        const annotations = @import("command_annotations.zig");
        const c = app_theme.current();
        for (self.history_command_info) |maybe| if (maybe) |node| node.setDisplay(.none);
        self.history_command_ids = @splat(null);
        self.history_command_cover = @splat(null);
        if (self.history.selected == null and self.terminal_surface != null) return;
        for (self.history.commands.items) |command| {
            const frame_index = self.history.commandFrame(command.id) orelse continue;
            if (frame_index >= self.history.frames.items.len) continue;
            const witness = self.history.frames.items[frame_index].search orelse continue;
            const first = command.screen_row orelse continue;
            var last = command.input_end_row orelse first;
            if (last > first and command.input_end_col != null and command.input_end_col.? == 0) last -= 1;
            // Search documents keep physical screen rows in ascending order.
            // Bound continuation matching to this command's input rows instead
            // of rescanning the complete recording for every visible line.
            var lo: usize = 0;
            var hi = witness.rows.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (witness.rows[mid].screen_row < first) lo = mid + 1 else hi = mid;
            }
            if (lo >= witness.rows.len or witness.rows[lo].screen_row != first) continue;
            const start_id: vt.RowId = witness.rows[lo].id;
            var end = lo + 1;
            while (end < witness.rows.len and witness.rows[end].screen_row <= last) : (end += 1) {}
            const input_rows = witness.rows[lo..end];
            for (presentation) |row| {
                if (row.kind != 0 or row.y < self.history_display_skip) continue;
                const index = row.y - self.history_display_skip;
                if (index >= max_grid_rows or index >= self.frame_rows) continue;
                for (input_rows) |source| if (std.meta.eql(source.id, row.id)) {
                    self.history_command_cover[index] = command.id;
                    break;
                };
                if (!std.meta.eql(row.id, start_id)) continue;
                const y = self.rows_box.style.padding.top + self.presentationRowY(index);
                if (self.history_command_info[index] == null) {
                    const group = try ui.box(self.cx, @import("command_annotation_styles.zig").metadataTag(self.cell_height), .{});
                    group.meta.ownership.meta.test_id = "terminal.command.metadata";
                    const tag = try @import("command_annotation_styles.zig").mountAiTag(self.cx, 0, self.cell_height);
                    const detail = try ui.text(self.cx, "", .{ .font_size = 10.5, .line_height = 14.0 / 10.5, .use_monospace_font = true, .selectable = false });
                    detail.meta.ownership.meta.test_id = "terminal.command.metadata.detail";
                    try group.appendChild(self.cx.allocator, tag);
                    try group.appendChild(self.cx.allocator, detail);
                    try self.rows_box.appendChild(self.cx.allocator, group);
                    self.history_command_info[index] = group;
                }
                const label = self.history_command_info[index].?;
                var elapsed: [40]u8 = undefined;
                var code: [24]u8 = undefined;
                var text: [110]u8 = undefined;
                const code_text = if (command.exit_code) |exit| try std.fmt.bufPrint(&code, "EXIT {d}", .{exit}) else "—";
                const tag = label.children.items[0];
                tag.setDisplay(if (command.ai_execution_id != null) .flex else .none);
                @import("command_annotation_styles.zig").applyAiTag(self.cx, tag, 0, self.cell_height);
                label.setStyleInline(self.cx.allocator, @import("command_annotation_styles.zig").metadataTag(self.cell_height));
                const detail = label.children.items[1];
                try detail.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&text, "{s}  {s}", .{ code_text, try annotations.duration(&elapsed, command.elapsed_ms) }));
                detail.setTextColor(c.fg_2);
                label.setStyleInline(self.cx.allocator, .{ .inset = .{ .right = .{ .px = self.rows_box.style.padding.right }, .top = .{ .px = y + @import("command_annotation_styles.zig").metadataTop(self.cell_height) } } });
                self.history_command_ids[index] = command.id;
            }
        }
        self.updateHistoricalCommandHover();
    }
    fn renderRecordDecorations(self: *TerminalViewNode, presentation: []const history_replay.Timeline.PresentationRow) !void {
        self.rows_box.style.padding.left = self.legacyGutterWidth() + self.historyContentPadding().left;
        self.rows_box.style.padding.right = self.historyContentPadding().right;
        const styles = @import("builtin_records_styles.zig");
        const record_geometry = @import("terminal_record_geometry.zig");
        const baseline_ratio = terminal_surface.computeBaselineRatio(self.cell_height, self.measured_ascent, self.measured_descent, self.grid_scale);
        for (&self.record_qrs) |*qr| qr.hide();
        for (self.record_markers) |maybe| if (maybe) |node| node.setDisplay(.none);
        for (self.record_times) |maybe| if (maybe) |node| node.setDisplay(.none);
        for (self.record_states) |maybe| if (maybe) |node| node.setDisplay(.none);
        for (self.row_nodes) |maybe| if (maybe) |node| {
            node.setBackground(ui.Color.TRANSPARENT);
            node.meta.ownership.meta.test_id = "terminal.row";
        };
        const x = self.rows_box.style.padding.left;
        const right = self.root.rectFromWorldOrFallback().w - self.rows_box.style.padding.right;
        for (self.record_backgrounds) |maybe| if (maybe) |node| node.setDisplay(.none);
        self.row_layouts = @splat(.{});
        var origin: f32 = 0;
        for (presentation) |r| if (self.history.selected != null and r.y == self.history_display_skip) {
            origin = (r.layout.y orelse @as(f32, @floatFromInt(r.y)) * self.cell_height) - r.layout.before;
            break;
        };
        for (presentation) |row| {
            if (row.y < self.history_display_skip) continue;
            const at = row.y - self.history_display_skip;
            if (at >= max_grid_rows or at >= self.frame_rows) continue;
            self.row_timestamps[at] = if (row.kind == 0 or (row.kind == 1 and row.id[1] == 0)) row.timestamp else null;
            const node = self.row_nodes[at] orelse continue;
            var layout = row.layout;
            if (layout.y) |value| {
                layout.y = value - origin;
                layout.article_y -= origin;
            }
            const header = row.kind == 1 and row.id[1] == 0;
            var show_marker = false;
            if (row.kind != 0 and layout.donation_qr == null and self.cell_width > 0) {
                var inset_cells: usize = 0;
                while (inset_cells < self.row_texts[at].len and self.row_texts[at][inset_cells] == ' ') : (inset_cells += 1) {}
                if (inset_cells > 0) {
                    const padding_cells = record_geometry.cellsForInset(record_geometry.padding_inline, self.cell_width);
                    show_marker = header and inset_cells > padding_cells + 1;
                    const desired: f32 = if (row.kind == 1)
                        (if (show_marker) record_geometry.command_inset else record_geometry.padding_inline)
                    else
                        record_geometry.result_inset;
                    layout.shift_x = desired - @as(f32, @floatFromInt(inset_cells)) * self.cell_width;
                }
            }
            self.row_layouts[at] = layout;
            const y = self.rows_box.style.padding.top + self.presentationRowY(at);
            const node_right = if (row.kind != 0 and layout.article_height > 0) record_geometry.contentClipRight(x, right) else right;
            styles.place(self.cx, node, x + layout.shift_x, y, @max(1, node_right - (x + layout.shift_x)), self.cell_height);
            if (layout.donation_qr) |slice| try self.record_qrs[at].update(self.cx, self.rows_box, slice, x + record_geometry.result_inset, y, self.cell_height);
            if (row.kind == 0) continue;
            node.meta.ownership.meta.test_id = if (row.kind == 1) "terminal.command.record" else "terminal.command.output";
            const first_visible = at == 0 or self.row_layouts[at - 1].article_y != layout.article_y or self.row_layouts[at - 1].article_height == 0;
            if (first_visible and layout.article_height > 0) {
                if (self.record_backgrounds[at] == null) {
                    const background = try ui.box(self.cx, .{ .position = .absolute, .border = .{ .radius = 8 }, .hit_behavior = .pass_through }, .{});
                    background.meta.ownership.meta.test_id = "terminal.command.article";
                    try self.rows_box.insertChildBefore(self.cx.allocator, background, if (self.rows_box.children.items.len > 0) self.rows_box.children.items[0] else null);
                    self.record_backgrounds[at] = background;
                }
                const background = self.record_backgrounds[at].?;
                const art_kind: u8 = if (row.state == 2) 3 else row.kind;
                const art = record_geometry.articleSpan(x, right);
                const art_w = @max(1, art.w);
                try styles.styleArticle(self.cx, background, art_kind, art_w, layout.article_height);
                styles.place(self.cx, background, art.x, self.rows_box.style.padding.top + layout.article_y, art_w, layout.article_height);
                background.setDisplay(.flex);
            }
            if (header and row.timestamp != null and record_geometry.showRecordTime(x, right, show_marker, self.cell_width)) {
                if (self.record_times[at] == null) {
                    const clock = try ui.textStyled(self.cx, styles.recordTime, "");
                    clock.meta.ownership.meta.test_id = "terminal.command.time";
                    try self.rows_box.appendChild(self.cx.allocator, clock);
                    self.record_times[at] = clock;
                }
                const clock = self.record_times[at].?;
                var stamp: [19]u8 = undefined;
                const text = try @import("terminal_surface_input.zig").localDateTimestamp(&stamp, row.timestamp.?);
                try clock.setTextContent(self.cx.allocator, text);
                var props = clock.getText().?;
                props.line_height = self.cell_height / props.font_size;
                props.baseline_ratio = baseline_ratio;
                props.color = app_theme.current().fg_3;
                self.text_rendering.apply(&props, self.textBackground());
                clock.setText(props);
                const time_slot = record_geometry.timeSpan(x, right);
                styles.place(self.cx, clock, time_slot.x, y, time_slot.w, self.cell_height);
                clock.setDisplay(.flex);
                const clip_right = record_geometry.headerClipRight(x, right);
                styles.place(self.cx, node, x + layout.shift_x, y, @max(1, clip_right - (x + layout.shift_x)), self.cell_height);
            }
            if (show_marker) {
                if (self.record_markers[at] == null) {
                    const label = try ui.textStyled(self.cx, styles.markerText, "ZeroWork");
                    label.meta.ownership.meta.test_id = "terminal.command.source";
                    try self.rows_box.appendChild(self.cx.allocator, label);
                    self.record_markers[at] = label;
                }
                const label = self.record_markers[at].?;
                label.setStyleInline(self.cx.allocator, styles.markerBox(self.cx.tokens));
                var props = label.getText().?;
                props.color = app_theme.current().accent_ink;
                label.setText(props);
                styles.place(self.cx, label, x + record_geometry.padding_inline, y + styles.markerTop(self.cell_height), styles.marker_width, styles.marker_height);
                label.setDisplay(.flex);
            } else if ((row.kind == 2 or row.kind == 3) and row.id[1] == (1 << 32)) {
                // Settled records get a glanceable result glyph. A pending record
                // already states its phase in text, so a leading "…" would only
                // read as a stray ellipsis in front of that line.
                if (self.record_states[at] == null) {
                    const label = try ui.textStyled(self.cx, styles.resultText, "");
                    label.meta.ownership.meta.test_id = "terminal.command.state";
                    try self.rows_box.appendChild(self.cx.allocator, label);
                    self.record_states[at] = label;
                }
                const label = self.record_states[at].?;
                try label.setTextContent(self.cx.allocator, if (row.kind == 2) "✓" else "!");
                var props = label.getText().?;
                props.color = styles.resultColor(row.kind);
                props.line_height = self.cell_height / props.font_size;
                props.baseline_ratio = baseline_ratio;
                label.setText(props);
                styles.place(self.cx, label, x + record_geometry.padding_inline, y, styles.result_icon_width, self.cell_height);
                label.setDisplay(.flex);
            }
        }
        for (self.row_nodes[0..self.frame_rows], 0..) |maybe, row_index| if (maybe) |node| {
            if (self.row_layouts[row_index].y == null) styles.place(self.cx, node, x, self.rows_box.style.padding.top + self.presentationRowY(row_index), @max(1, self.root.rectFromWorldOrFallback().w - x - self.rows_box.style.padding.right), self.cell_height);
        };
        self.refreshLegacyTimestamps();
        try self.renderHistoricalCommands(presentation);
    }
    fn legacySearchText(self: *TerminalViewNode, allocator: std.mem.Allocator) ![]u8 {
        if (self.legacy_document) |doc| if (doc.composed()) {
            var captured = try doc.service().searchSnapshot(allocator);
            defer captured.deinit(allocator);
            return allocator.dupe(u8, captured.document.text);
        };
        return (self.worker orelse return error.NoTerminal).searchText(allocator);
    }
    fn renderFrame(self: *TerminalViewNode, cx: *ui.Cx, frame: text_frame.Frame) !bool {
        self.history_display_skip = 0;
        if (self.history.selected == null or self.cell_height <= 0) return self.renderFrameContent(cx, frame);
        const box_height = self.rows_box.rectFromWorldOrFallback().h;
        const height = if (box_height > 0) box_height else self.root.rectFromWorldOrFallback().h;
        const padding = self.rows_box.style.padding.top + self.rows_box.style.padding.bottom;
        if (height <= padding + self.cell_height) return self.renderFrameContent(cx, frame);
        const available: u16 = @intFromFloat(@floor((height - padding) / self.cell_height));
        var skip: u16 = frame.rows -| available;
        if (self.history.current()) |entry| if (entry.presentation.len > 0 and self.history_search_top == null) {
            var used: f32 = 0;
            skip = frame.rows;
            while (skip > 0) {
                const i = skip - 1;
                const layout = if (i < entry.presentation.len) entry.presentation[i].layout else @import("terminal_record_geometry.zig").Layout{};
                const extent = layout.before + self.cell_height + layout.after;
                if (used + extent > height - padding and skip < frame.rows) break;
                used += extent;
                skip -= 1;
            }
        };
        if (skip == 0) return self.renderFrameContent(cx, frame);
        var offset: usize = 0;
        for (0..skip) |_| {
            const end = std.mem.indexOfScalarPos(u8, frame.text, offset, '\n') orelse return self.renderFrameContent(cx, frame);
            offset = end + 1;
        }
        var styles: std.ArrayList(text_frame.WireSpan) = .empty;
        defer styles.deinit(cx.allocator);
        for (frame.spans) |span| if (span.end > offset) {
            var next = span;
            next.start = @intCast(@max(offset, span.start) - offset);
            next.end = @intCast(span.end - offset);
            try styles.append(cx.allocator, next);
        };
        var visible = frame;
        visible.text = frame.text[offset..];
        visible.spans = styles.items;
        visible.rows = frame.rows - skip;
        visible.cursor.row -|= skip;
        self.history_display_skip = skip;
        return self.renderFrameContent(cx, visible);
    }
    fn renderFrameContent(self: *TerminalViewNode, cx: *ui.Cx, frame: text_frame.Frame) !bool {
        self.frame_cursor = frame.cursor;
        if (self.history.selected != null) self.frame_cursor.visible = false;
        self.frame_cols = frame.cols;
        self.frame_rows = frame.rows;
        self.has_frame = true;
        if (self.search_open and self.history.selected == null) {
            if (self.worker != null) {
                if (self.legacySearchText(cx.allocator)) |all| {
                    defer cx.allocator.free(all);
                    self.search.setSource(all) catch {};
                    if (self.search_view) |*view| view.refresh();
                    self.refreshSearchMarks() catch {};
                } else |_| {}
            }
        }

        const preedit_text = self.preedit orelse "";
        const cursor_row: usize = @intCast(@min(frame.cursor.row, max_grid_rows - 1));

        var line_iter = std.mem.splitScalar(u8, frame.text, '\n');
        var row: usize = 0;
        var line_start: u32 = 0;
        while (line_iter.next()) |line| : (row += 1) {
            if (row >= max_grid_rows) break;
            const line_len: u32 = @intCast(line.len);
            const line_end = line_start + line_len;
            const has_preedit = preedit_text.len > 0 and row == cursor_row;
            var style_hash = std.hash.Wyhash.init(0);
            for (frame.spans) |span| {
                const start = @max(span.start, line_start);
                const end = @min(span.end, line_end);
                if (end <= start) continue;
                std.hash.autoHash(&style_hash, start - line_start);
                std.hash.autoHash(&style_hash, end - line_start);
                std.hash.autoHash(&style_hash, span.color);
                std.hash.autoHash(&style_hash, span.bg);
                std.hash.autoHash(&style_hash, span.flags);
            }
            const row_style_hash = style_hash.final();

            // Damage check: identical content + no preedit change = skip
            // the WRITE — but the placeholder node must still exist. A null
            // node here (first consume of an EMPTY grid line: cache "" ==
            // line "") previously skipped creation entirely, so the column
            // layout compacted subsequent rows upward and desynced visual
            // positions from VT row numbers (cursor drawn a row below the
            // prompt). The empty node costs one fixed-height box.
            if (!has_preedit and self.row_style_hashes[row] == row_style_hash and std.mem.eql(u8, self.row_texts[row], line)) {
                _ = try self.ensureRowNode(cx, row);
                if (self.row_nodes[row]) |node| {
                    if (node.style.display == .none) node.setDisplay(.flex);
                }
                line_start = line_end + 1;
                continue;
            }

            const node = try self.ensureRowNode(cx, row);
            var props = node.getText() orelse return false;

            if (has_preedit) {
                // Cursor row: base line + underlined preedit.
                const combined = try cx.allocator.alloc(u8, line.len + preedit_text.len);
                defer cx.allocator.free(combined);
                @memcpy(combined[0..line.len], line);
                @memcpy(combined[line.len..], preedit_text);
                try props.setContent(cx.allocator, combined);
            } else {
                try props.setContent(cx.allocator, line);
            }

            // Per-row spans: filter frame spans to this line's byte range and
            // rebase offsets, then add CJK padding via buildUiSpans.
            if (props.spans_owned) cx.allocator.free(props.spans);
            props.spans = self.buildRowSpans(cx, frame.spans, line_start, line_end, line, has_preedit, line_len) catch &.{};
            props.spans_owned = true;

            node.setText(props);
            node.markRenderDirty();
            if (node.style.display == .none) node.setDisplay(.flex);

            self.row_style_hashes[row] = row_style_hash;
            // Cache the BASE content (preedit excluded) for the next diff.
            if (self.row_texts[row].len > 0) cx.allocator.free(self.row_texts[row]);
            self.row_texts[row] = cx.allocator.dupe(u8, line) catch &[_]u8{};

            line_start = line_end + 1; // skip '\n'
        }

        // Hide rows beyond the grid height (PTY resize shrunk it).
        for (row..max_grid_rows) |i| {
            if (self.row_nodes[i]) |node| {
                if (node.style.display != .none) node.setDisplay(.none);
            }
        }
        if (self.history_reading_presentation) |presentation| {
            try self.renderRecordDecorations(presentation);
        } else if (self.history.current()) |entry| {
            if (self.history_search_top) |top| {
                if (entry.search) |document| {
                    var mapped: [max_grid_rows]history_replay.Timeline.PresentationRow = undefined;
                    var count: usize = 0;
                    for (document.rows[@min(top, document.rows.len)..]) |mapped_row| {
                        if (count >= @min(frame.rows, max_grid_rows)) break;
                        mapped[count] = .{ .layout = mapped_row.presentation, .y = @intCast(count), .id = mapped_row.id, .kind = mapped_row.application_kind, .state = mapped_row.application_state, .timestamp = mapped_row.timestamp_ms };
                        count += 1;
                    }
                    try self.renderRecordDecorations(mapped[0..count]);
                } else try self.renderRecordDecorations(entry.presentation);
            } else try self.renderRecordDecorations(entry.presentation);
        } else if (self.legacy_document != null and self.legacy_document.?.composed() and self.history.latest() != null) {
            try self.renderRecordDecorations(self.history.latest().?.presentation);
        } else try self.renderRecordDecorations(&.{});
        cx.requestRedraw();
        return true;
    }

    /// Builds the span array for one grid row: frame spans intersecting the
    /// row's byte range are rebased to row-local offsets, wide chars get
    /// padding segments, and an active preedit adds an underline run.
    fn buildRowSpans(
        self: *TerminalViewNode,
        cx: *ui.Cx,
        wire: []const text_frame.WireSpan,
        line_start: u32,
        line_end: u32,
        line: []const u8,
        has_preedit: bool,
        base_len: u32,
    ) ![]ui.types.TextSpan {
        // 1. Collect wire spans clipped to this line, rebased to row-local.
        var local: std.ArrayList(text_frame.WireSpan) = .empty;
        defer local.deinit(cx.allocator);
        for (wire) |span| {
            const s = @max(span.start, line_start);
            const e = @min(span.end, line_end);
            if (e > s) {
                try local.append(cx.allocator, .{
                    .start = s - line_start,
                    .end = e - line_start,
                    .color = span.color,
                    .bg = span.bg,
                    .flags = span.flags,
                });
            }
        }
        // 2. Convert to UI spans with CJK padding on the row-local text.
        const spans = try buildUiSpans(cx.allocator, local.items, line, self.cell_width, self.terminal_font_size);
        for (spans) |*span| if (span.font_weight != null) {
            span.font_weight = boldWeight(self.terminal_font_weight);
        };
        if (!has_preedit) return spans;
        // 3. Append the preedit underline run.
        var with_preedit: std.ArrayList(ui.types.TextSpan) = .empty;
        errdefer with_preedit.deinit(cx.allocator);
        try with_preedit.appendSlice(cx.allocator, spans);
        cx.allocator.free(spans);
        try with_preedit.append(cx.allocator, .{
            .start = base_len,
            .end = @intCast(line.len),
            .underline = true,
        });
        return with_preedit.toOwnedSlice(cx.allocator);
    }
};

test {
    _ = @import("builtin_completion.zig");
    _ = @import("terminal_surface_tests.zig");
}

fn packedToColor(packed_rgba: u32) ui.Color {
    return .{
        .r = @truncate(packed_rgba >> 24),
        .g = @truncate(packed_rgba >> 16),
        .b = @truncate(packed_rgba >> 8),
        .a = @truncate(packed_rgba),
    };
}

/// Wire spans → Zenit TextSpans. Packed 0xRRGGBBAA; "default" sentinels map
/// to null (inherit the theme base style). Offsets clamp to the text length.
///
/// CJK width alignment: the VT grid stores a wide char as 2 cells, but the
/// CJK glyph renders through the fallback font at ~font_size advance — short
/// of the 2-cell width. Without correction everything after a CJK char shifts
/// left while the cursor (positioned in VT columns) stays put: the pre-fix
/// "cursor misplaced after Chinese input". Each wide codepoint becomes its
/// own segment carrying inline_box_padding_right = 2×cell − font_size,
/// restoring per-cell advance semantics. Segments split at wire-span edges
/// and wide-char edges so spans never overlap.
fn buildUiSpans(allocator: std.mem.Allocator, wire: []const text_frame.WireSpan, text: []const u8, cell_width: f32, font_size: f32) ![]ui.types.TextSpan {
    const pad = @max(0, cell_width * 2 - font_size);
    var spans: std.ArrayList(ui.types.TextSpan) = .empty;
    errdefer spans.deinit(allocator);
    const limit: u32 = @intCast(text.len);

    var wire_index: usize = 0;
    var pos: u32 = 0;
    while (pos < limit) {
        // Segment end candidates: current wire-span boundary, then the next
        // codepoint boundary (a wide char gets its own segment).
        var seg_end: u32 = limit;
        if (wire_index < wire.len) {
            const w_start = @min(wire[wire_index].start, limit);
            if (pos < w_start) {
                seg_end = w_start;
            } else {
                seg_end = @min(wire[wire_index].end, limit);
            }
        }
        const cp_len: u32 = @intCast(std.unicode.utf8ByteSequenceLength(text[pos]) catch 1);
        const next_cp: u32 = @min(limit, pos + cp_len);
        if (next_cp < seg_end) seg_end = next_cp;

        const is_wide = blk: {
            if (pos + cp_len > text.len) break :blk false;
            const cp = std.unicode.utf8Decode(text[pos .. pos + cp_len]) catch break :blk false;
            break :blk isWideCodepoint(cp);
        };

        var span = ui.types.TextSpan{ .start = pos, .end = seg_end };
        var styled = false;
        if (wire_index < wire.len and wire[wire_index].start <= pos and pos < wire[wire_index].end) {
            const w = wire[wire_index];
            if (w.color != 0) {
                span.color = packedToColor(w.color);
                styled = true;
            }
            if (w.bg != 0) {
                span.bg_color = packedToColor(w.bg);
                styled = true;
            }
            if (w.bold()) {
                span.font_weight = 700;
                styled = true;
            }
            if (w.italic()) {
                span.use_italic_font = true;
                styled = true;
            }
            if (w.underline()) {
                span.underline = true;
                styled = true;
            }
        }
        if (is_wide and pad > 0) {
            span.inline_box_padding_right = pad;
            styled = true;
        }
        if (styled and spans.items.len < 512) {
            try spans.append(allocator, span);
        }
        pos = seg_end;
        while (wire_index < wire.len and wire[wire_index].end <= pos) wire_index += 1;
    }
    return spans.toOwnedSlice(allocator);
}

fn placeOverlay(node: *ui.Node, cache: *OverlayCache, x: f32, y: f32, w: f32, h: f32) void {
    // Dirty check: idle frames hit this with identical geometry 60×/s; the
    // writes below invalidate render caches, so skip when unchanged.
    if (cache.placed and
        @abs(cache.x - x) < 0.01 and @abs(cache.y - y) < 0.01 and
        @abs(cache.w - w) < 0.01 and @abs(cache.h - h) < 0.01) return;
    const resized = !cache.placed or cache.w != w or cache.h != h;
    cache.* = .{ .placed = true, .x = x, .y = y, .w = w, .h = h };
    // Absolute-positioned with inset 0: translate is the cheapest way to move
    // it and needs no layout pass (same pattern as the devtools overlay).
    node.setDisplay(.flex);
    node.setTranslateX(x);
    node.style.translate_y = y;
    node.style.width = .{ .px = @max(w, 1) };
    node.style.height = .{ .px = @max(h, 1) };
    // Translation only changes composition; a new size must also update the
    // retained layout rect, otherwise an upward popup can cover its caret line.
    if (resized) node.markLayoutDirty();
    node.markCompositePropDirty();
    node.markRenderDirty();
}

fn hideOverlay(node: *ui.Node, cache: *OverlayCache) void {
    if (!cache.placed) return; // already hidden
    cache.placed = false;
    node.setDisplay(.none);
}

/// Ctrl+letter → C0 control byte (letter & 0x1F). macOS never routes these
/// through text_input, so key_down is their only delivery path.
fn controlByteForKey(key: ui.events.KeyCode) ?u8 {
    return switch (key) {
        .a => 0x01,
        .b => 0x02,
        .c => 0x03,
        .d => 0x04,
        .e => 0x05,
        .f => 0x06,
        .g => 0x07,
        .h => 0x08,
        .i => 0x09,
        .j => 0x0a,
        .k => 0x0b,
        .l => 0x0c,
        .m => 0x0d,
        .n => 0x0e,
        .o => 0x0f,
        .p => 0x10,
        .q => 0x11,
        .r => 0x12,
        .s => 0x13,
        .t => 0x14,
        .u => 0x15,
        .v => 0x16,
        .w => 0x17,
        .x => 0x18,
        .y => 0x19,
        .z => 0x1a,
        else => null,
    };
}

/// text_input 里是否夹带控制字节（回车/Esc/ctrl）：夹带 → 面板模式终止，
/// 输入走正常终端路径（多行粘贴、带控制符的剪贴板内容等）。
fn containsControlByte(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

/// ui.events.KeyCode → 面板键（裸方向/回车/Esc/退格）。带修饰键的组合
/// （⌘/⌃/⌥/⇧）一律 .other → .forward，保持终端语义（复制、跳词等）。
fn paletteKeyFrom(key: ui.events.KeyCode, modifiers: ui.events.Modifiers) command_palette.Key {
    if (modifiers.shift or modifiers.ctrl or modifiers.alt or modifiers.super) return .other;
    return switch (key) {
        .up => .up,
        .down => .down,
        .right => .adopt,
        .@"return" => .execute,
        .escape => .escape,
        .delete => .backspace,
        else => .other,
    };
}

/// Terminal display width of a UTF-8 string in cells: CJK/fullwidth
/// codepoints occupy 2 columns, everything else 1. Used for preedit caret
/// positioning (pinyin candidates are often already Chinese).
fn displayCellWidth(text: []const u8) usize {
    var width: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[index]) catch {
            index += 1;
            width += 1;
            continue;
        };
        if (index + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[index .. index + len]) catch {
            index += len;
            width += 1;
            continue;
        };
        width += if (isWideCodepoint(cp)) 2 else 1;
        index += len;
    }
    return width;
}

fn isWideCodepoint(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or // Hangul Jamo
        (cp >= 0x2E80 and cp <= 0x9FFF) or // CJK radicals .. CJK
        (cp >= 0xAC00 and cp <= 0xD7AF) or // Hangul syllables
        (cp >= 0xF900 and cp <= 0xFAFF) or // CJK compat ideographs
        (cp >= 0xFE30 and cp <= 0xFE4F) or // CJK compat forms
        (cp >= 0xFF00 and cp <= 0xFF60) or // fullwidth forms
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x20000 and cp <= 0x2FFFD) or // CJK ext
        (cp >= 0x30000 and cp <= 0x3FFFD);
}

/// Formats a selection from a retained text frame using terminal cell
/// coordinates. Frame text is row-delimited UTF-8; this keeps copy semantics
/// consistent for archived/read-only tabs without requiring a worker engine.
fn extractFrameSelection(frame: text_frame.Frame, selection: @import("../vt/engine.zig").Selection, allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const start_row = @min(selection.start_row, @as(u64, frame.rows) -| 1);
    const end_row = @min(selection.end_row, @as(u64, frame.rows) -| 1);
    var it = std.mem.splitScalar(u8, frame.text, '\n');
    var row: u64 = 0;
    while (it.next()) |line| : (row += 1) {
        if (row < start_row) continue;
        if (row > end_row) break;
        const first: u16 = if (row == start_row) @min(selection.start_col, frame.cols) else 0;
        const last: u16 = if (row == end_row) @min(selection.end_col, frame.cols) else frame.cols;
        var col: u16 = 0;
        var index: usize = 0;
        var line_out_start = out.items.len;
        while (index < line.len and col < last) {
            const byte_len = std.unicode.utf8ByteSequenceLength(line[index]) catch 1;
            const end = @min(index + byte_len, line.len);
            const cp = std.unicode.utf8Decode(line[index..end]) catch @as(u21, line[index]);
            const width: u16 = if (isWideCodepoint(cp)) @as(u16, 2) else @as(u16, 1);
            if (col + width > first and col < last) try out.appendSlice(allocator, line[index..end]);
            col +|= width;
            index = end;
        }
        // Match terminal copy behavior: trim padding spaces at each row.
        while (out.items.len > line_out_start and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
        if (row != end_row) try out.append(allocator, '\n');
        _ = &line_out_start;
    }
    return out.toOwnedSlice(allocator);
}

test "terminal tombstone reconnect transition hides reconnect action" {
    // Keep this contract test independent of Zenit allocation: the state owner is
    // the tombstone, while the node simply mirrors its visibility decision.
    var tombstone: @import("session_tombstone.zig").Tombstone = .{};
    tombstone.end("worker failed");
    try std.testing.expect(tombstone.canReconnect());
    try std.testing.expect(tombstone.beginReconnect());
    try std.testing.expect(!tombstone.canReconnect());
    try std.testing.expectEqualStrings("正在重连…", tombstone.reconnectLabel());
}

test "control byte mapping covers Ctrl+C as SIGINT and Ctrl+U as line kill" {
    try std.testing.expectEqual(@as(?u8, 0x03), controlByteForKey(.c));
    try std.testing.expectEqual(@as(?u8, 0x15), controlByteForKey(.u));
    try std.testing.expectEqual(@as(?u8, 0x1a), controlByteForKey(.z));
    try std.testing.expectEqual(@as(?u8, null), controlByteForKey(.up));
    try std.testing.expectEqual(@as(?u8, null), controlByteForKey(.@"return"));
}

test "archived frame selection extracts UTF-8 rows by terminal cells" {
    const frame: text_frame.Frame = .{ .cursor = .{}, .cols = 12, .rows = 2, .text = "ab你\nsecond   ", .spans = &.{} };
    const copied = try extractFrameSelection(frame, .{ .start_row = 0, .start_col = 1, .end_row = 1, .end_col = 5 }, std.testing.allocator);
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("b你\nsecon", copied);
}

const terminal_text =
    "ZeroWork terminal\n\n" ++
    "  Connected  ⬡  Direct\n" ++
    "  r97n0  ·  root  ·  xterm-256color\n\n" ++
    "  $ printf zerowork-session-ready\n" ++
    "  zerowork-session-ready\n\n" ++
    "  Session is ready. Type a command to begin.";

test "terminal search scope cleanup clears its borrowed pointer before parent workspace teardown" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
    var scope_live = true;
    defer if (scope_live) scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.attachSearch(scope);
    view.openSearch();
    try std.testing.expect(view.search_scope != null);
    try std.testing.expect(view.search_view.?.root.parent == view.root);
    scope.dispose();
    scope_live = false;
    try std.testing.expect(view.search_scope == null);
    try std.testing.expect(view.search_view.?.root.parent == null);
    try std.testing.expect(cx.focus_manager.getFocused() == null);
    // The deferred releaseBuffers runs after the child scope has been freed,
    // matching Workspace's parent-scope cleanup order.
}

test "Figma command catalogue mounts exact card rows and viewport" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1000, 700);
    const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.attachSearch(scope);
    _ = cx.render();
    view.updateMetrics();
    view.openCommandPalette();
    for (0..4) |_| {
        cx.frame_count += 1;
        cx.frame_time_ms += 16;
        _ = cx.render();
    }
    const card = view.palette_panel.globalRect();
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_width, card.w, 0.01);
    const expected_h = overlay_styles.catalogue_chrome_height + overlay_styles.catalogue_viewport_height;
    try std.testing.expectApproxEqAbs(expected_h, card.h, 0.01);
    try std.testing.expectEqual(app_theme.radius.popover, view.palette_panel.style.border.radius);
    const header = view.palette_panel.children.items[0].globalRect();
    const header_icon = view.palette_panel.children.items[0].children.items[0];
    try std.testing.expectEqual(app_theme.current().accent, if (header_icon.getIcon()) |value| value.tint else header_icon.getImage().?.tint);
    try std.testing.expectApproxEqAbs(card.x + 12, header.x, 0.01);
    try std.testing.expectApproxEqAbs(card.y + 12, header.y, 0.01);
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_header_height, header.h, 0.01);
    const viewport = view.palette_scroll.container.globalRect();
    try std.testing.expectApproxEqAbs(card.x + 12, viewport.x, 0.01);
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_width - 24, viewport.w, 0.01);
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_viewport_height, viewport.h, 0.01);
    const entries = @import("command_catalog.zig").entries;
    try std.testing.expectEqual(entries.len, view.palette_rows.items.len);
    const first = view.palette_rows.items[0].globalRect();
    const second = view.palette_rows.items[1].globalRect();
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_row_height, first.h, 0.01);
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_row_pitch, second.y - first.y, 0.01);
    const footer = view.palette_panel.children.items[2].globalRect();
    try std.testing.expectApproxEqAbs(overlay_styles.catalogue_footer_height, footer.h, 0.01);
    const count = view.palette_count_text;
    const count_props = count.getText().?;
    var count_buffer: [64]u8 = undefined;
    const expected_count = try std.fmt.bufPrint(&count_buffer, "共{d}项", .{entries.len});
    try std.testing.expectEqualStrings(expected_count, count_props.content);
    try std.testing.expectEqual(@as(f32, 0), count.style.flex_shrink);
    const count_width = cx.text.measureTextWidth(count_props.content, count_props.font_size, count_props.font_weight, false);
    try std.testing.expect(count.globalRect().w + 0.01 >= count_width);
    try std.testing.expect(count.globalRect().x + count.globalRect().w <= footer.x + footer.w);
    // A tiny fit/paint rounding difference must not replace this short count
    // with ellipsis. Inspect the emitted rendering content, not just props.
    count.setStyleInline(cx.allocator, .{ .width = .{ .px = @max(1, count_width - 1) } });
    cx.advanceFrameClock();
    _ = cx.render();
    var rendered_full_count = false;
    for (cx.display_list.items.items) |item| switch (item) {
        .text_run => |run| if (std.mem.eql(u8, run.content, expected_count)) {
            rendered_full_count = true;
        },
        else => {},
    };
    try std.testing.expect(rendered_full_count);
    try std.testing.expectEqual(ui.types.TextOverflow.clip, count.getText().?.text_overflow);
    try std.testing.expectEqual(ui.types.Overflow.visible, count.style.overflow);
    count.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} } });
    cx.advanceFrameClock();
    _ = cx.render();
    const row = view.palette_rows.items[0];
    const icon = row.children.items[0].globalRect();
    const name = row.children.items[1].globalRect();
    const signature = row.children.items[2].globalRect();
    const description = row.children.items[3].globalRect();
    try std.testing.expectApproxEqAbs(first.x + 8, icon.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 14), icon.w, 0.01);
    try std.testing.expectApproxEqAbs(first.x + 28, name.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 64), name.w, 0.01);
    try std.testing.expect(signature.x >= name.x + name.w);
    try std.testing.expect(description.x >= signature.x + signature.w);
    // Row gap clicks do not select a neighboring command. Clicking row 1 (@dl)
    // adopts it locally with trailing space for argument editing.
    cx.handleMouseDown(first.x + 10, first.y + overlay_styles.catalogue_row_height + 0.5, .{});
    cx.handleMouseUp(first.x + 10, first.y + overlay_styles.catalogue_row_height + 0.5);
    try std.testing.expect(view.palette.isOpen());
    cx.handleMouseDown(second.x + 10, second.y + 15, .{});
    cx.handleMouseUp(second.x + 10, second.y + 15);
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expect(view.local_editor.active);
    try std.testing.expectEqualStrings("@dl ", view.local_editor.text.items);
}

test "command popup resize updates actual bounds before moving above caret" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    _ = cx.render();
    var cache: OverlayCache = .{};
    placeOverlay(view.palette_panel, &cache, 20, 20, 430, 276);
    _ = cx.render();
    // Keep the retained card visible while filtering/repositioning. Its row
    // viewport has an independent layout boundary, so it cannot resize the card.
    const anchor: f32 = 350;
    const placement = popupPlacement(8, 442, anchor, 20, 106);
    placeOverlay(view.palette_panel, &cache, 20, placement.y, 430, placement.height);
    _ = cx.render();
    const card = view.palette_panel.globalRect();
    try std.testing.expectApproxEqAbs(placement.height, card.h, 0.01);
    try std.testing.expect(card.y + card.h <= anchor - 4);
    // Widening/height growth follows the same layout path.
    placeOverlay(view.palette_panel, &cache, 20, 20, 500, 276);
    _ = cx.render();
    try std.testing.expectApproxEqAbs(@as(f32, 500), view.palette_panel.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 276), view.palette_panel.globalRect().h, 0.01);
}

test "command card keeps all matches scrollable and fits short pane" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(320, 220);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    _ = cx.render();
    view.updateMetrics();
    view.palette.open();
    view.refreshCommandPaletteRows();
    view.renderCommandPalette();
    _ = cx.render();
    try std.testing.expectEqual(view.palette.matchCount(), view.palette_rows.items.len);
    try std.testing.expect(view.palette_scroll.state.maxScrollY() > 0);
    const card = view.palette_panel.globalRect();
    // Narrow panes clamp the design card to the available content width;
    // normal panes retain the 430px reference width.
    try std.testing.expect(card.w > 0 and card.w <= palette_width);
    const content = view.rows_box.globalRect();
    try std.testing.expect(card.x >= content.x - 0.5);
    try std.testing.expect(card.y >= content.y - 0.5);
    try std.testing.expect(card.x + card.w <= content.x + content.w + 0.5);
    try std.testing.expect(card.y + card.h <= content.y + content.h + 0.5);
    view.palette.selected = view.palette.matchCount() - 1;
    view.refreshCommandPaletteSelection();
    try std.testing.expect(view.palette_scroll.state.scroll_y > 0);
    _ = view.palette.handleKey(cx.allocator, .escape);
    view.renderCommandPalette();
    try std.testing.expect(!view.palette_cache.placed);
}

test "command card pointer wheel scrolls retained candidates without terminal fallthrough" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    const scope = try ui.Scope.init(cx.allocator, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.attachSearch(scope);
    const Sink = struct {
        count: usize = 0,
        fn scroll(_: ui.events.ScrollEvent, raw: ?*anyopaque) ui.events.EventResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.count += 1;
            return .stop;
        }
    };
    var sink: Sink = .{};
    view.root.behavior.events.event_context = &sink;
    view.root.behavior.events.on_scroll = Sink.scroll;
    _ = cx.render();
    view.updateMetrics();
    view.openCommandPalette();
    for (0..4) |_| {
        cx.advanceFrameClock();
        _ = cx.render();
    }
    const viewport = view.palette_scroll.container.globalRect();
    const x = viewport.x + 30;
    const y = viewport.y + viewport.h / 2;
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = -80 });
    cx.advanceFrameClock();
    _ = cx.render();
    try std.testing.expect(view.palette_scroll.state.scroll_y > 0);
    const offset = view.palette_scroll.state.scroll_y;
    view.renderCommandPalette();
    try std.testing.expectEqual(offset, view.palette_scroll.state.scroll_y);
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = -100000 });
    cx.advanceFrameClock();
    _ = cx.render();
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = -20 });
    try std.testing.expectEqual(@as(usize, 0), sink.count);
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = 100000 });
    cx.advanceFrameClock();
    _ = cx.render();
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = -60, .phase = .began });
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = -60, .phase = .changed });
    cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = 0, .phase = .ended });
    cx.advanceFrameClock();
    _ = cx.render();
    try std.testing.expect(view.palette_scroll.state.scroll_y > 0);
    try std.testing.expectEqual(@as(usize, 0), sink.count);
    // Click a visible row after scrolling: hit mapping includes the scroll offset.
    const first_index: usize = @intFromFloat(@ceil(view.palette_scroll.state.scroll_y / overlay_styles.catalogue_row_pitch));
    const row = view.palette_rows.items[first_index].globalRect();
    const expected = view.palette.matchAt(first_index).name;
    cx.handleMouseDown(row.x + 8, row.y + row.h / 2, .{});
    cx.handleMouseUp(row.x + 8, row.y + row.h / 2);
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expect(std.mem.startsWith(u8, view.local_editor.text.items, expected));
}

test "terminal overlay global command paint follows hidden and visible publication without replacing rows" {
    const theme = @import("app_theme.zig");
    const old_name = theme.currentName();
    const old_material = theme.materialVisible();
    defer {
        theme.select(old_name);
        _ = theme.setMaterialVisible(old_material);
    }
    theme.select(.dark);
    _ = theme.setMaterialVisible(false);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    _ = cx.render();
    view.updateMetrics();
    view.openCommandPalette();
    view.palette.selected = view.palette.matchCount() - 1;
    view.refreshCommandPaletteSelection();
    const selected = view.palette.selected;
    const row = view.palette_rows.items[selected];
    const first = view.palette_rows.items[0];
    const row_id = row.id;
    const scroll_y = view.palette_scroll.state.scroll_y;
    cx.setFocus(view.root);
    const focus = cx.focus_manager.getFocused();
    // These are retained nodes, including the closed palette's current rows.
    view.palette_panel.setDisplay(.none);
    theme.select(.light);
    view.setThemeColors(theme.current().fg_1, theme.current().border, theme.current().accent);
    const header_icon = view.palette_panel.children.items[0].children.items[0];
    try std.testing.expectEqual(theme.current().accent, if (header_icon.getIcon()) |value| value.tint else header_icon.getImage().?.tint);
    if (row.children.items.len >= 4) {
        try std.testing.expectEqual(theme.current().fg_3, row.children.items[2].getText().?.color);
        try std.testing.expectEqual(theme.current().fg_1, row.children.items[3].getText().?.color);
    } else {
        try std.testing.expectEqual(theme.current().fg_1, row.children.items[2].getText().?.color);
    }
    try std.testing.expectEqual(theme.current().accent_ink, row.children.items[1].getText().?.color);
    try std.testing.expectEqual(theme.current().fg_2, view.palette_count_text.getText().?.color);
    try std.testing.expectEqual(overlay_styles.panelPaint().background.?, view.palette_panel.getBackground());
    try std.testing.expectEqual(ui.Color.TRANSPARENT, first.getBackground());
    try std.testing.expectEqual(overlay_styles.rowBackground(true), row.getBackground());
    try std.testing.expect(view.palette_panel.style.display == .none);
    view.renderCommandPalette();
    const geometry = view.palette_cache;
    theme.select(.sauber);
    _ = theme.setMaterialVisible(true);
    view.setThemeColors(theme.current().fg_1, theme.current().border, theme.current().accent);
    try std.testing.expectEqual(theme.current().accent, if (header_icon.getIcon()) |value| value.tint else header_icon.getImage().?.tint);
    try std.testing.expectEqual(overlay_styles.panelPaint().background.?, view.palette_panel.getBackground());
    try std.testing.expectEqual(theme.current().accent_ink, row.children.items[1].getText().?.color);
    try std.testing.expectEqual(overlay_styles.rowBackground(true), row.getBackground());
    try std.testing.expectEqual(row_id, view.palette_rows.items[selected].id);
    try std.testing.expectEqual(selected, view.palette.selected);
    try std.testing.expectEqual(scroll_y, view.palette_scroll.state.scroll_y);
    try std.testing.expectEqual(focus, cx.focus_manager.getFocused());
    try std.testing.expectEqualDeep(geometry, view.palette_cache);
    // The lightweight keyboard selection path must not reintroduce white.
    view.palette.selected = 0;
    view.refreshCommandPaletteSelection();
    try std.testing.expectEqual(ui.Color.TRANSPARENT, row.getBackground());
    try std.testing.expectEqual(overlay_styles.rowBackground(true), first.getBackground());
}

/// Shared headless VT fixture extended only with a trusted-editor provider.
const TrustedCompletionFixture = struct {
    base: @import("terminal_surface_tests.zig").FakeTransport = undefined,
    vtable: terminal_service.Service.VTable = undefined,
    buffer: []const u8 = "git st",
    revision: u64 = 1,
    busy: bool = false,
    requests: usize = 0,
    request_kind: terminal_service.trusted_edit.Kind = .replace,
    replacement: [256]u8 = undefined,
    replacement_len: usize = 0,
    lease: u64 = 0,
    fn init(self: *@This(), view: *TerminalViewNode) !void {
        try self.base.init(12, 50);
        const service = self.base.service();
        self.vtable = service.vtable.*;
        self.vtable.trusted_snapshot = snapshot;
        self.vtable.trusted_request = request;
        try view.bindTerminalService(.{ .binding = service.binding, .context = &self.base, .vtable = &self.vtable });
        view.cx.setFocus(view.root);
        _ = try view.refreshTerminalService(@import("terminal_surface_tests.zig").owner, true);
    }
    fn get(raw: *anyopaque) *@This() {
        const base: *@import("terminal_surface_tests.zig").FakeTransport = @ptrCast(@alignCast(raw));
        return @fieldParentPtr("base", base);
    }
    fn snapshot(raw: *anyopaque, _: @import("../host/session_host.zig").ServiceHandle, allocator: std.mem.Allocator) !?terminal_service.trusted_edit.Snapshot {
        const self = get(raw);
        if (self.busy) return error.WorkerBusy;
        return try (terminal_service.trusted_edit.Snapshot{ .owner = @import("terminal_surface_tests.zig").owner, .token = 1, .revision = self.revision, .buffer = @constCast(self.buffer), .cursor = try std.unicode.utf8CountCodepoints(self.buffer), .mark = 0, .region = 0, .keymap = @constCast("emacs"), .context = @constCast("start"), .prebuffer = @constCast(""), .lease = self.lease }).clone(allocator);
    }
    fn acknowledge(self: *@This(), view: *TerminalViewNode) !void {
        self.revision += 1;
        switch (self.request_kind) {
            .begin => self.lease = view.trusted_operation,
            .end => self.lease = 0,
            .replace => {
                self.buffer = self.replacement[0..self.replacement_len];
                self.lease = 0;
            },
        }
        const surface = view.terminal_surface.?;
        surface.trusted_pending = null;
        surface.trusted_outcome = .{ .operation = view.trusted_operation, .applied = true, .revision = self.revision, .lease = self.lease };
        _ = try view.refreshTerminalService(@import("terminal_surface_tests.zig").owner, true);
    }
    fn request(raw: *anyopaque, _: @import("../host/session_host.zig").ServiceHandle, value: terminal_service.trusted_edit.Request) !void {
        const self = get(raw);
        if (value.token != 1 or value.revision != self.revision) return error.StaleEdit;
        self.requests += 1;
        self.request_kind = value.kind;
        self.replacement_len = value.replacement.len;
        @memcpy(self.replacement[0..value.replacement.len], value.replacement);
    }
};

test "terminal completion follows saved and updated shortcuts without retaining the old binding" {
    const keys = @import("../config/keybindings.zig");
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var provider: TrustedCompletionFixture = .{};
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    var map: keys.Map = .{};
    view.keymap = &map;
    try map.set(.completion, .{ .key = .p, .shift = true });
    view.recordCompletionHistory("git status");
    view.line.record(cx.allocator, "git st");
    try std.testing.expect(!view.handleCompletionKey(.i, .{ .super = true }));
    try std.testing.expect(view.handleCompletionKey(.p, .{ .super = true, .shift = true }));
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expectEqual(@as(usize, 1), view.completion_count);
    try std.testing.expect(view.handleCompletionKey(.escape, .{}));
    try map.set(.completion, .{ .key = .semicolon });
    try std.testing.expect(!view.handleCompletionKey(.p, .{ .super = true, .shift = true }));
    try std.testing.expect(view.handleCompletionKey(.semicolon, .{ .super = true }));
}

test "terminal overlay global completion and replay repaint preserve retained input and geometry" {
    const theme = @import("app_theme.zig");
    const old_name = theme.currentName();
    const old_material = theme.materialVisible();
    defer {
        theme.select(old_name);
        _ = theme.setMaterialVisible(old_material);
    }
    theme.select(.dark);
    _ = theme.setMaterialVisible(false);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.mountHistoryBar();
    _ = cx.render();
    view.updateMetrics();
    var provider: TrustedCompletionFixture = .{};
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    view.recordCompletionHistory("git status");
    view.recordCompletionHistory("git stash");
    try view.addCompletionPath("git stash /srv/observed");
    view.line.record(cx.allocator, "git st");
    try std.testing.expect(view.handleCompletionKey(.i, .{ .super = true }));
    try std.testing.expectEqual(@as(usize, 2), view.completion_count);
    const row = view.completion_rows.items[0];
    const row_id = row.id;
    const label = row.children.items[0];
    const span_start = label.getText().?.spans[0].start;
    const span_end = label.getText().?.spans[0].end;
    const completion_epoch = view.root.ownedTreeStructureRevision();
    const second_row = view.completion_rows.items[1].id;
    try std.testing.expect(view.handleCompletionKey(.down, .{}));
    try std.testing.expectEqual(row_id, view.completion_rows.items[0].id);
    try std.testing.expectEqual(second_row, view.completion_rows.items[1].id);
    try std.testing.expectEqual(completion_epoch, view.root.ownedTreeStructureRevision());
    try std.testing.expect(view.handleCompletionKey(.up, .{}));
    const menu_geometry = view.completion_cache;
    const history_id = view.history_bar.?.id;
    const HistoryNodes = struct {
        fn byTestId(node: *ui.Node, id: []const u8) ?*ui.Node {
            if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
            for (node.children.items) |child| if (byTestId(child, id)) |found| return found;
            return null;
        }
        fn text(node: *ui.Node) ?*ui.Node {
            if (node.getText() != null) return node;
            for (node.children.items) |child| if (text(child)) |found| return found;
            return null;
        }
    };
    const history_title_group = HistoryNodes.byTestId(view.history_bar.?, "terminal.history.title").?;
    const history_title = HistoryNodes.text(history_title_group).?;
    const history_icon = history_title_group.children.items[0];
    const history_title_id = history_title.id;
    view.history_bar.?.setDisplay(.flex);
    view.history_fill.?.style.width = .{ .percent = 37 };
    view.history_dragging = true;
    view.completion_scroll.state.scroll_y = 11;
    cx.setFocus(view.root);
    const focus = cx.focus_manager.getFocused();
    // Local terminal publication uses setTerminalTheme, even when its VT
    // revision is unchanged for a background/material-only publication.
    const terminal_theme: terminal_service.Theme = .{ .revision = 1, .foreground = 0xffffffff, .background = 0x000000ff, .cursor = 0xffffffff, .selection = 0x6366f124, .ansi = @splat(0x000000ff) };
    for ([_]theme.Name{ .light, .sauber, .dark }) |name| {
        theme.select(name);
        _ = theme.setMaterialVisible(name == .sauber);
        try view.setTerminalTheme(terminal_theme);
        try std.testing.expectEqual(overlay_styles.panelPaint().background.?, view.completion_panel.getBackground());
        try std.testing.expectEqual(theme.current().fg_1, label.getText().?.color);
        try std.testing.expectEqual(theme.current().accent_ink, label.getText().?.spans[0].color.?);
        try std.testing.expectEqual(overlay_styles.rowBackground(true), row.getBackground());
        try std.testing.expectEqual(theme.current().surface_1, view.history_bar.?.getBackground());
        // The visible groove moved to the inner rail so the track box can keep
        // its full pointer height; the thumb follows the same theme repaint.
        try std.testing.expectEqual(theme.current().well, view.history_rail.?.getBackground());
        try std.testing.expectEqual(theme.current().accent, view.history_fill.?.getBackground());
        try std.testing.expectEqual(@import("terminal_styles.zig").historyThumbFill(), view.history_thumb.?.getBackground());
        try std.testing.expectEqual(theme.current().accent, history_icon.getIcon().?.tint);
        try std.testing.expectEqual(theme.current().fg_2, history_title.getText().?.color);
        try std.testing.expectEqual(theme.current().fg_2, view.history_help.?.getText().?.color);
        try std.testing.expectEqual(history_title_id, HistoryNodes.text(HistoryNodes.byTestId(view.history_bar.?, "terminal.history.title").?).?.id);
        for (view.completion_rows.items, 0..) |candidate_row, i| {
            const badge = candidate_row.children.items[1];
            const expected = switch (view.completion_matches[i].candidate.source) {
                .history => theme.current().ok_ink,
                .path => theme.current().accent_ink,
                .builtin => theme.current().fg_2,
            };
            try std.testing.expectEqual(expected, badge.children.items[0].getText().?.color);
        }
        try std.testing.expectEqual(row_id, view.completion_rows.items[0].id);
        try std.testing.expectEqual(span_start, label.getText().?.spans[0].start);
        try std.testing.expectEqual(span_end, label.getText().?.spans[0].end);
        try std.testing.expectEqual(history_id, view.history_bar.?.id);
        try std.testing.expectEqual(@as(f32, 37), view.history_fill.?.style.width.percent);
        try std.testing.expect(view.history_dragging);
        try std.testing.expectEqual(@as(f32, 11), view.completion_scroll.state.scroll_y);
        try std.testing.expectEqual(focus, cx.focus_manager.getFocused());
        try std.testing.expectEqualDeep(menu_geometry, view.completion_cache);
        try std.testing.expectEqualStrings("git st", view.line.content.items);
        try std.testing.expect(view.completion.state.menu_open);
    }
}

test "trusted completion routes Enter unchanged, replaces only on Right, and suppresses same revision" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var provider: TrustedCompletionFixture = .{};
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    view.recordCompletionHistory("git status");
    view.recordCompletionHistory("git stash");
    view.refreshCompletion();
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expect(!view.handleCompletionKey(.@"return", .{}));
    try std.testing.expectEqual(@as(usize, 0), provider.requests);
    try std.testing.expect(view.handleCompletionKey(.escape, .{}));
    view.refreshCompletion();
    try std.testing.expect(!view.completion.state.menu_open);
    try std.testing.expect(view.handleCompletionKey(.i, .{ .super = true }));
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expect(!view.handleCompletionKey(.tab, .{ .shift = true }));
    try std.testing.expect(!view.completion.state.menu_open);
    try std.testing.expect(view.handleCompletionKey(.i, .{ .super = true }));
    try std.testing.expect(view.handleCompletionKey(.down, .{}));
    try std.testing.expect(view.handleCompletionKey(.right, .{}));
    try std.testing.expectEqual(@as(usize, 1), provider.requests);
    try std.testing.expectEqual(terminal_service.trusted_edit.Kind.replace, provider.request_kind);
    try std.testing.expect(std.mem.indexOfScalar(u8, provider.replacement[0..provider.replacement_len], '\r') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, provider.replacement[0..provider.replacement_len], 0x7f) == null);
    try std.testing.expectEqualStrings("", provider.base.written.items);
}

test "trusted completion palette echoes draft and caret before adoption" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var provider: TrustedCompletionFixture = .{ .buffer = "" };
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "@"));
    try provider.acknowledge(&view);
    try std.testing.expect(view.palette.isOpen());
    try std.testing.expectEqualStrings("@", view.local_input_node.getText().?.content);
    try std.testing.expect(view.local_input_cache.placed);
    try std.testing.expectEqual(view.localInputAdvance("@"), view.terminal_surface.?.command_caret_advance);
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "ts"));
    try std.testing.expectEqualStrings("@ts", view.local_input_node.getText().?.content);
    try std.testing.expectEqual(view.localInputAdvance("@ts"), view.terminal_surface.?.command_caret_advance);
    try std.testing.expect(TerminalViewNode.serviceEditKey(&view, .delete, .{}));
    view.renderCommandPalette();
    try std.testing.expectEqualStrings("@t", view.local_input_node.getText().?.content);
    try std.testing.expect(TerminalViewNode.serviceEditKey(&view, .escape, .{}));
    try std.testing.expect(!view.local_input_cache.placed);
    try std.testing.expectEqual(@as(f32, 0), view.terminal_surface.?.command_caret_advance);
    try std.testing.expectEqualStrings("", provider.base.written.items);
}

test "trusted completion Begin ack owns app draft and double at replaces without Enter" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var provider: TrustedCompletionFixture = .{ .buffer = "" };
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "@"));
    try std.testing.expectEqual(terminal_service.trusted_edit.Kind.begin, provider.request_kind);
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expect(TerminalViewNode.serviceEditKey(&view, .@"return", .{}));
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "@"));
    try provider.acknowledge(&view);
    try std.testing.expect(view.trusted_lease != 0);
    try std.testing.expectEqual(terminal_service.trusted_edit.Kind.replace, provider.request_kind);
    try std.testing.expectEqualStrings("@", provider.replacement[0..provider.replacement_len]);
    try provider.acknowledge(&view);
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expectEqual(@as(u64, 0), view.trusted_lease);
    try std.testing.expectEqualStrings("", provider.base.written.items);
    // The literal branch remains a shell draft for the rest of this prompt.
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
}

test "trusted completion app action waits for End ack and stale lease cannot execute" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var provider: TrustedCompletionFixture = .{ .buffer = "" };
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "@"));
    try provider.acknowledge(&view);
    view.closeCommandPalette();
    try view.local_editor.adopt(cx.allocator, "@ts on");
    const old = view.local_state.timestamp_gutter;
    view.executeLocalCommand();
    try std.testing.expectEqual(terminal_service.trusted_edit.Kind.end, provider.request_kind);
    try std.testing.expectEqual(old, view.local_state.timestamp_gutter);
    try provider.acknowledge(&view);
    try std.testing.expectEqual(!old, view.local_state.timestamp_gutter);
    try std.testing.expectEqualStrings("", provider.base.written.items);
    try view.local_editor.adopt(cx.allocator, "@ts on");
    view.executeLocalCommand();
    try std.testing.expectEqual(!old, view.local_state.timestamp_gutter);
}

test "trusted completion local draft renderer sleeps until text or visibility changes" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.local_editor.adopt(cx.allocator, "@ts on");
    view.renderLocalInput();
    for (0..4) |_| {
        if (!cx.wantsFrame()) break;
        cx.advanceFrameClock();
        _ = cx.render();
    }
    // Parameter candidates anchor after the first real root layout.
    view.renderLocalInput();
    for (0..4) |_| {
        if (!cx.wantsFrame()) break;
        cx.advanceFrameClock();
        _ = cx.render();
    }
    try std.testing.expect(!cx.wantsFrame());
    view.renderLocalInput();
    try std.testing.expect(!cx.wantsFrame());
    _ = try view.local_editor.insert(cx.allocator, " ");
    view.renderLocalInput();
    try std.testing.expect(cx.wantsFrame());
    cx.advanceFrameClock();
    _ = cx.render();
    view.local_editor.cancel();
    view.renderLocalInput();
    for (0..4) |_| {
        if (!cx.wantsFrame()) break;
        cx.advanceFrameClock();
        _ = cx.render();
    }
    try std.testing.expect(!cx.wantsFrame());
    view.renderLocalInput();
    try std.testing.expect(!cx.wantsFrame());
    try std.testing.expect(!view.local_input_cache.placed);
}

test "unbound terminal completion never consumes or replaces native input" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    view.line.record(cx.allocator, "git st");
    view.recordCompletionHistory("git status");
    view.refreshCompletion();
    try std.testing.expect(!view.completion.state.menu_open);
    try std.testing.expect(!view.handleCompletionKey(.right, .{}));
    try std.testing.expect(!view.handleCompletionKey(.i, .{ .super = true }));
    try std.testing.expectEqualStrings("git st", view.line.content.items);
}

test "observed completion keeps a reconnect's owner history but never unverified worker bytes or another session's history" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 80);
    defer transport.deinit();
    var worker: ClipboardTestWorker = .{};
    try worker.init();
    defer worker.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    view.bindWorker(worker.presentation());
    const before = view.completion.candidates.items.len;
    try view.pushBytesToWorkerChecked("private\r", .ordinary);
    try std.testing.expectEqual(before, view.completion.candidates.items.len);

    var service = transport.service();
    try view.bindTerminalService(service);
    view.recordCompletionHistory("source-only history");
    const reconnected = try fixture.owner.nextGeneration();
    service.binding.origin_session = reconnected;
    service.binding.resource_owner = .{ .session = reconnected };
    try view.bindTerminalService(service);
    try std.testing.expectEqual(before + 1, view.completion.candidates.items.len);
    const other: SessionHandle = .{ .session_id = @fromBackingInt(9901) };
    service.binding.origin_session = other;
    service.binding.resource_owner = .{ .session = other };
    try view.bindTerminalService(service);
    try std.testing.expectEqual(before, view.completion.candidates.items.len);
}

test "observed completion records nested shell input after delayed echo and automatically appends a prefix" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 80);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    const base_count = view.completion.candidates.items.len;
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    try transport.controller.feedOutput(fixture.owner, 1, "root@container# ", 100);
    _ = try view.refreshTerminalService(fixture.owner, true);
    const command = "find . -name __pycache__";
    cx.handleTextInput(command);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqualStrings(command ++ "\r", transport.written.items);
    try std.testing.expectEqual(base_count, view.completion.candidates.items.len);
    try transport.controller.feedOutput(fixture.owner, 2, command ++ "\r\n./src/__pycache__\r\nroot@container# ", 200);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(base_count + 1, view.completion.candidates.items.len);
    try std.testing.expectEqualStrings(command, view.completion.candidates.items[base_count].text);
    try std.testing.expect(view.trusted_snapshot == null);
    cx.handleTextInput("find");
    try transport.controller.feedOutput(fixture.owner, 3, "find", 300);
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expectEqual(@as(usize, 1), view.completion_count);
    try std.testing.expectEqualStrings(command, view.completion_matches[0].candidate.text);
    cx.handleKeyDown(.escape, .{});
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open);
    cx.handleKeyDown(.i, .{ .super = true });
    try std.testing.expect(view.completion.state.menu_open);
    cx.handleKeyDown(.right, .{});
    try std.testing.expectEqualStrings(command ++ "\r" ++ command, transport.written.items);
    try std.testing.expect(!view.completion.state.menu_open);
    // The appended suffix is ordinary input, never an Enter or a DEL rewrite.
    try std.testing.expect(view.terminal_surface.?.trusted_pending == null);
    try transport.controller.feedOutput(fixture.owner, 4, " . -name __pycache__", 400);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqual(@as(u32, 2), view.completion.candidates.items[base_count].frequency);
    try std.testing.expectEqual(base_count + 1, view.completion.candidates.items.len);
}

test "observed completion reopens after a no-op Tab with continuing input ahead of remote echo" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    const middle = " benchmark --suite=baseline,throughput,latency --metrics=duration,bandwidth --repetitions=4 --report=reports/production/baseline";
    const command = "clusbench run" ++ middle ++ " --nodes POD7 --summary";
    view.recordCompletionHistory(command);
    try transport.controller.feedOutput(fixture.owner, 1, "POD7$ ", 100);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("clus");
    try transport.controller.feedOutput(fixture.owner, 2, "clus", 200);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    // Ignore the still-visible choice, type normally, and let SSH echo later.
    cx.handleTextInput("bench");
    try transport.controller.feedOutput(fixture.owner, 3, "bench", 300);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    cx.handleKeyDown(.tab, .{});
    cx.handleTextInput(" run");
    cx.handleTextInput(middle);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open);
    try transport.controller.feedOutput(fixture.owner, 4, " run", 400);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open);
    try transport.controller.feedOutput(fixture.owner, 5, middle, 500);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expectEqualStrings(command, view.completion_matches[0].candidate.text);
    try std.testing.expect(view.terminal_surface.?.snapshot.?.projection.cursor.row > 0); // genuinely soft-wrapped input
    // Repeated output/screen publications must not trigger another row build.
    const row_id = view.completion_rows.items[0].id;
    try transport.controller.feedOutput(fixture.owner, 6, "\x1b[0m", 600);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(row_id, view.completion_rows.items[0].id);
    cx.handleKeyDown(.escape, .{});
    TerminalViewNode.serviceShellAccepted(&view, fixture.owner, 99, .{ .key = .{ .key = .escape, .action = .release } });
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open);
    cx.handleTextInput(" --nodes");
    try transport.controller.feedOutput(fixture.owner, 7, " --nodes", 700);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    cx.handleKeyDown(.right, .{});
    try std.testing.expectEqualStrings("clusbench\t run" ++ middle ++ " --nodes POD7 --summary", transport.written.items);
}

test "observed completion follows nested SSH text past stale or busy hooks and returning from a TUI" {
    const fixture = @import("terminal_surface_tests.zig");
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var provider: TrustedCompletionFixture = .{ .buffer = "outer" };
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(fixture.owner);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    view.recordCompletionHistory("outer-only argument");
    view.recordCompletionHistory("clusbench --nodes POD7");
    cx.handleTextInput("ssh POD7");
    try provider.base.controller.feedOutput(fixture.owner, 1, "ssh POD7", 100);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleKeyDown(.@"return", .{});
    try provider.base.controller.feedOutput(fixture.owner, 2, "\r\nPOD7$ \x1b[?2004h\x1b[?1h", 200);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("clusbench");
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open); // no confirmed remote echo
    // Even a distinct late revision from the outer shell cannot override a
    // contrary input + echo on the active terminal.
    provider.revision += 1;
    try provider.base.controller.feedOutput(fixture.owner, 3, "clusbench", 300);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expectEqualStrings("clusbench --nodes POD7", view.completion_matches[0].candidate.text);
    cx.handleKeyDown(.escape, .{});
    provider.busy = true;
    cx.handleTextInput(" --");
    try provider.base.controller.feedOutput(fixture.owner, 4, " --", 400);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    cx.handleKeyDown(.right, .{});
    try std.testing.expectEqualStrings("ssh POD7\rclusbench --nodes POD7", provider.base.written.items);
    try std.testing.expectEqual(@as(usize, 0), provider.requests); // no rewrite through an outer shell's hook
    const before = view.completion.candidates.items.len;
    try provider.base.controller.feedOutput(fixture.owner, 5, "\x1b[?1049h", 500);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("secret editor text");
    cx.handleKeyDown(.@"return", .{});
    try provider.base.controller.feedOutput(fixture.owner, 6, "\x1b[?1049l\r\nPOD7$ ", 600);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("clus");
    try provider.base.controller.feedOutput(fixture.owner, 7, "clus", 700);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open); // very first input after returning to the shell
    cx.handleKeyDown(.c, .{ .ctrl = true });
    try provider.base.controller.feedOutput(fixture.owner, 8, "\r\nPassword: ", 800);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("secret not echoed");
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open);
    cx.handleKeyDown(.@"return", .{});
    try provider.base.controller.feedOutput(fixture.owner, 9, "\r\nPOD7$ ", 900);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(before, view.completion.candidates.items.len);
    cx.handleTextInput("clus");
    try provider.base.controller.feedOutput(fixture.owner, 10, "clus", 1000);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
}

test "observed completion records the echoed Tab result and automatically suggests cat bench.log" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 80);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    try transport.controller.feedOutput(fixture.owner, 1, "root# ", 100);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("cat ben");
    try transport.controller.feedOutput(fixture.owner, 2, "cat ben", 200);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleKeyDown(.tab, .{});
    try std.testing.expect(view.line.unknown);
    const base_count = view.completion.candidates.items.len;
    try transport.controller.feedOutput(fixture.owner, 3, "ch.log ", 300);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqualStrings("cat bench.log ", view.line.content.items);
    try std.testing.expect(!view.line.unknown);
    try std.testing.expect(!view.completion.state.menu_open);
    try std.testing.expectEqual(base_count, view.completion.candidates.items.len);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqualStrings("cat ben\t\r", transport.written.items);
    try std.testing.expectEqual(base_count + 1, view.completion.candidates.items.len);
    try std.testing.expectEqualStrings("cat bench.log", view.completion.candidates.items[base_count].text);
    try transport.controller.feedOutput(fixture.owner, 4, "\r\nlog output\r\nroot# ", 400);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("cat");
    try transport.controller.feedOutput(fixture.owner, 5, "cat", 500);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    try std.testing.expectEqual(@as(usize, 1), view.completion_count);
    try std.testing.expectEqualStrings("cat bench.log", view.completion_matches[0].candidate.text);
    cx.handleKeyDown(.right, .{});
    try std.testing.expectEqualStrings("cat ben\t\rcat bench.log", transport.written.items);
}

test "observed completion waits for a submitted Tab echo and excludes hidden and cancelled drafts" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    try transport.controller.feedOutput(fixture.owner, 1, "root# ", 100);
    _ = try view.refreshTerminalService(fixture.owner, true);
    const base_count = view.completion.candidates.items.len;
    cx.handleTextInput("cat ben");
    cx.handleKeyDown(.tab, .{});
    // The original prefix can arrive before the Tab response. It must not
    // become a known command merely because the projection version changed.
    try transport.controller.feedOutput(fixture.owner, 2, "cat ben", 200);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.line.unknown);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqual(base_count, view.completion.candidates.items.len);
    try transport.controller.feedOutput(fixture.owner, 3, "ch.log \r\nlog output\r\nroot# ", 300);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(base_count + 1, view.completion.candidates.items.len);
    try std.testing.expectEqualStrings("cat bench.log", view.completion.candidates.items[base_count].text);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(@as(u32, 1), view.completion.candidates.items[base_count].frequency);

    cx.handleTextInput("hidden-value");
    cx.handleKeyDown(.tab, .{});
    cx.handleKeyDown(.@"return", .{});
    try transport.controller.feedOutput(fixture.owner, 4, "\r\nroot# ", 400);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(base_count + 1, view.completion.candidates.items.len);
    cx.handleTextInput("cat cancel");
    cx.handleKeyDown(.tab, .{});
    cx.handleKeyDown(.c, .{ .ctrl = true });
    try transport.controller.feedOutput(fixture.owner, 5, "cat cancelled.log\r\nroot# ", 500);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqual(base_count + 1, view.completion.candidates.items.len);
}

test "observed completion preserves Enter and Tab and excludes hidden input and alternate screen" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 80);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    const base_count = view.completion.candidates.items.len;
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, true);
    try transport.controller.feedOutput(fixture.owner, 1, "Password: ", 100);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("hidden-value");
    cx.handleKeyDown(.@"return", .{});
    try transport.controller.feedOutput(fixture.owner, 2, "\r\nroot# ", 200);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqual(base_count, view.completion.candidates.items.len);
    view.recordCompletionHistory("find . -name __pycache__");
    cx.handleTextInput("find");
    try transport.controller.feedOutput(fixture.owner, 3, "find", 300);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(std.mem.endsWith(u8, transport.written.items, "find\r"));
    try std.testing.expectEqualStrings("find", view.completion.candidates.items[base_count + 1].text);
    try transport.controller.feedOutput(fixture.owner, 4, "\r\nroot# ", 400);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("find");
    try transport.controller.feedOutput(fixture.owner, 5, "find", 500);
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.completion.state.menu_open);
    cx.handleKeyDown(.tab, .{});
    try std.testing.expect(std.mem.endsWith(u8, transport.written.items, "find\t"));
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.completion.state.menu_open);
    try std.testing.expect(view.line.unknown);
    cx.handleKeyDown(.c, .{ .ctrl = true });
    try transport.controller.feedOutput(fixture.owner, 6, "\x1b[?1049h", 600);
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("find other");
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(!view.completion.state.menu_open);
    try std.testing.expectEqual(base_count + 2, view.completion.candidates.items.len);
}

test "observed completion never treats an unrelated matching row as live input" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 80);
    defer transport.deinit();
    try transport.controller.feedOutput(fixture.owner, 1, "$ ", 100);
    var first = try transport.service().snapshot(std.testing.allocator);
    defer first.deinit(std.testing.allocator);
    const start = completion_input.anchor(first.projection).?;
    try transport.controller.feedOutput(fixture.owner, 2, "same\r\nPassword: same", 200);
    var next = try transport.service().snapshot(std.testing.allocator);
    defer next.deinit(std.testing.allocator);
    try std.testing.expect(completion_input.echoed(next.projection, start, "same"));
    try std.testing.expect(completion_input.atCursor(next.projection, "same"));
    try std.testing.expect(!completion_input.anchoredAtCursor(next.projection, start, "same"));
}

test "observed completion echo handles Unicode soft wraps and rejects a cursor inside the line" {
    const a = std.testing.allocator;
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 12);
    defer transport.deinit();
    try transport.controller.feedOutput(fixture.owner, 1, "old\r\nold\r\nold\r\nold\r\nold\r\nold\r\nold\r\nold\r\nold\r\nold\r\nroot# ", 100);
    var before = try transport.service().snapshot(std.testing.allocator);
    defer before.deinit(std.testing.allocator);
    const start = completion_input.anchor(before.projection).?;
    const command = "echo 中文é👩‍💻目录";
    try transport.controller.feedOutput(fixture.owner, 2, command, 200);
    var after = try transport.service().snapshot(std.testing.allocator);
    defer after.deinit(std.testing.allocator);
    try std.testing.expect(completion_input.echoed(after.projection, start, command));
    try std.testing.expect(after.projection.scrollback.viewport_offset > 0);
    try std.testing.expect(completion_input.atCursor(after.projection, command));
    const completed = (try completion_input.completedLine(a, after.projection, start, "echo 中", false)).?;
    defer a.free(completed);
    try std.testing.expectEqualStrings(command, completed);
    var scrolled = after.projection;
    scrolled.scrollback.viewport_offset -= 1;
    try std.testing.expect(!completion_input.atCursor(scrolled, command));
    try transport.controller.feedOutput(fixture.owner, 3, "\x1b[D", 300);
    var moved = try transport.service().snapshot(std.testing.allocator);
    defer moved.deinit(std.testing.allocator);
    try std.testing.expect(!completion_input.atCursor(moved.projection, command));
}

fn boldWeight(base: u16) u16 {
    return if (base < 400) 400 else if (base < 500) 500 else if (base < 700) 700 else 900;
}

test "terminal SGR bold advances the configured base weight" {
    try std.testing.expectEqual(@as(u16, 400), boldWeight(300));
    try std.testing.expectEqual(@as(u16, 500), boldWeight(400));
    try std.testing.expectEqual(@as(u16, 700), boldWeight(500));
    try std.testing.expectEqual(@as(u16, 900), boldWeight(700));
}

test "terminal typography owns family and keeps new rows and SGR spans in sync" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    _ = try view.ensureRowNode(cx, 0);
    var family = [_]u8{ 'M', 'e', 'n', 'l', 'o' };
    try view.setTypographyFamily(18, 1.5, 300, &family, 7);
    @memset(&family, 'x');
    try std.testing.expectEqualStrings("Menlo", view.terminal_font_family.?);
    const created = try view.ensureRowNode(cx, 1);
    try std.testing.expectEqual(@as(u16, 7), created.getText().?.font_family);
    try std.testing.expectEqual(@as(u16, 300), created.getText().?.font_weight);
    try std.testing.expectEqual(@as(u16, 300), view.row_nodes[0].?.getText().?.font_weight);
    const wire = [_]text_frame.WireSpan{.{ .start = 0, .end = 1, .color = 0, .bg = 0, .flags = 1 }};
    const spans = try view.buildRowSpans(cx, &wire, 0, 1, "a", false, 1);
    defer cx.allocator.free(spans);
    try std.testing.expectEqual(@as(?u16, 400), spans[0].font_weight);
}

test "terminal text rendering settings update retained and new nodes at Retina scale" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.window_scale = 2;
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    const row = try view.ensureRowNode(cx, 0);
    const label = try ui.text(cx, "UI", .{});
    try view.root.appendChild(cx.allocator, label);
    try std.testing.expect(!row.getText().?.font_smoothing);
    try std.testing.expect(row.getText().?.linear_correction);
    try std.testing.expect(label.getText().?.font_smoothing);
    try std.testing.expect(!label.getText().?.linear_correction);
    try std.testing.expectEqual(@as(?bool, null), label.getText().?.font_ligatures);
    try std.testing.expectEqual(@as(?bool, true), row.getText().?.font_ligatures);
    try std.testing.expectEqual(@as(f32, 17), view.cell_height);
    view.setTypography(13, 1.5, 400);
    try std.testing.expectEqual(@as(f32, 19.5), view.cell_height);
    const measured = view.measured_cell_width;
    view.setLetterSpacing(0.75);
    try std.testing.expectEqual(@round((measured + 0.75) * 2) / 2, view.cell_width);
    try std.testing.expectEqual(view.cell_width, row.getText().?.monospace_char_width);

    view.setTextRendering(.{ .font_smoothing = true, .text_linear_correction = false, .font_ligatures = false });
    const new_row = try view.ensureRowNode(cx, 1);
    for ([_]*ui.Node{ row, new_row, view.local_input_node, view.ghost_node }) |node| {
        const props = node.getText().?;
        try std.testing.expect(props.font_smoothing);
        try std.testing.expect(!props.linear_correction);
        try std.testing.expectEqual(@as(?bool, false), props.font_ligatures);
        try std.testing.expectEqual(view.textBackground(), props.bg_hint_rgba.?);
    }
    cx.window_scale = 1;
    view.refreshGridScale();
    try std.testing.expectEqual(@as(f32, 20), view.cell_height);
    try std.testing.expectEqual(@as(f32, 20), row.style.height.px);
    try std.testing.expectEqual(@round(measured + 0.75), view.cell_width);
}

test "terminal cursor settings change overlay geometry and highlight is conditional" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(500, 300);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    _ = cx.render();
    view.updateMetrics();
    view.has_frame = true;
    view.frame_rows = 10;
    view.frame_cols = 40;
    view.frame_cursor = .{ .row = 1, .col = 2, .visible = true };
    view.setCursorStyle(.bar);
    try std.testing.expectEqual(@as(f32, 2), view.cursor_overlay.style.width.px);
    view.setCursorStyle(.underline);
    try std.testing.expectEqual(@as(f32, 2), view.cursor_overlay.style.height.px);
    try view.setInputLineHighlight(true);
    try std.testing.expect(view.input_highlight_node.?.style.display != .none);
    try std.testing.expect(view.input_highlight_bar.?.style.display == .none);
    view.setCursorStyle(.block);
    view.setPaneActivity(false, false);
    try std.testing.expect(view.input_highlight_node.?.style.display == .none);
    try std.testing.expectEqual(@as(f32, 1), view.cursor_overlay.style.border.width);
    view.setPaneActivity(false, true);
    try std.testing.expect(view.input_highlight_node.?.style.display != .none);
    view.overlay_colors = null;
    view.refreshOverlayTheme();
    try std.testing.expectEqual(ui.Color.TRANSPARENT, view.cursor_overlay.getBackground());
    try std.testing.expectEqual(@as(f32, 1), view.cursor_overlay.style.border.width);
    try std.testing.expectEqual(@import("terminal_styles.zig").inputHighlight(cx.tokens), view.input_highlight_node.?.getBackground());
    try view.setInputLineHighlight(false);
    view.setPaneActivity(true, false);
    try std.testing.expect(view.input_highlight_node.?.style.display == .none);
    try view.setInputLineHighlight(true);
    view.remote_input_context.alternate_screen = true;
    view.renderInputLineHighlight();
    try std.testing.expect(view.input_highlight_node.?.style.display == .none);
}

test "SSH middle click uses the installed owner and never writes terminal input" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 600);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    // Only bindWorker's UI handler installation and the input queue are used.
    // No socket, VT or IO worker is started or read by this test.
    var worker: @import("../vt/ssh_worker.zig").SshWorker = undefined;
    worker.execution = null;
    worker.execution_mutex = .unlocked;
    worker.execution_recording = null;
    worker.execution_control = null;
    worker.execution_deployment = null;
    worker.input = try @import("../vt/input_queue.zig").InputQueue.init(allocator, 128);
    defer worker.input.deinit(allocator);
    worker.replay = try @import("../vt/reconnect_replay.zig").Replay.init(allocator, 128);
    defer worker.replay.deinit();
    var native_runtime: @import("session_runtime.zig").SessionRuntime = undefined;
    native_runtime.torn_down = false;
    native_runtime.worker = &worker;
    var presentation = @import("../plugins/ssh/runtime_binding.zig").borrow(&native_runtime);
    view.bindWorker(&presentation);
    const Sink = struct {
        calls: usize = 0,
        owner: ?SessionHandle = null,
        x: f32 = 0,
        y: f32 = 0,
        fn request(raw: ?*anyopaque, owner: SessionHandle, x: f32, y: f32) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.owner = owner;
            self.x = x;
            self.y = y;
        }
    };
    var sink: Sink = .{};
    const owner: SessionHandle = .{ .session_id = @fromBackingInt(901), .generation = 7 };
    view.setWorkerMenuHandler(owner, .{ .context = &sink, .request = Sink.request });
    _ = cx.render();
    const rect = view.root.globalRect();
    const x = rect.x + 120;
    const y = rect.y + 80;
    cx.handleMouseDownEx(x, y, .middle, .{});
    cx.handleMouseUpEx(x, y, .middle, .{});
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
    try std.testing.expectEqual(owner, sink.owner.?);
    try std.testing.expectEqual(x, sink.x);
    try std.testing.expectEqual(y, sink.y);
    try std.testing.expectEqual(@as(usize, 0), worker.input.pending());
    try std.testing.expect(!view.selection.dragging);
    view.setWorkerMenuHandler(owner, null);
    cx.handleMouseDownEx(x, y, .middle, .{});
    cx.handleMouseUpEx(x, y, .middle, .{});
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
}

// Exercise the actual SSH VT and UI input queue without starting a socket or
// worker thread. Only the resources touched by these handlers are initialized.
const ClipboardTestWorker = struct {
    worker: @import("../vt/ssh_worker.zig").SshWorker = undefined,
    native_runtime: @import("session_runtime.zig").SessionRuntime = undefined,
    presentation_storage: Presentation = undefined,
    fn presentation(self: *@This()) *Presentation {
        self.native_runtime.torn_down = false;
        self.native_runtime.worker = &self.worker;
        self.presentation_storage = @import("../plugins/ssh/runtime_binding.zig").borrow(&self.native_runtime);
        return &self.presentation_storage;
    }
    fn init(self: *@This()) !void {
        self.worker.execution = null;
        self.worker.execution_mutex = .unlocked;
        self.worker.execution_recording = null;
        self.worker.execution_control = null;
        self.worker.execution_deployment = null;
        self.worker.input = try @import("../vt/input_queue.zig").InputQueue.init(std.testing.allocator, 16);
        errdefer self.worker.input.deinit(std.testing.allocator);
        self.worker.replay = try @import("../vt/reconnect_replay.zig").Replay.init(std.testing.allocator, 8192);
        errdefer self.worker.replay.deinit();
        self.worker.replay.configure(null, true, true);
        self.worker.reconnect = try @import("../vt/reconnect.zig").Machine.init(1, &.{1});
        self.worker.vt = try @import("../vt/ghostty_adapter.zig").Adapter.init(std.testing.allocator, 3, 32);
    }
    fn deinit(self: *@This()) void {
        self.worker.vt.destroy();
        self.worker.replay.deinit();
        self.worker.input.deinit(std.testing.allocator);
    }
};
const ClipboardTestSdk = @typeInfo(@typeInfo(@FieldType(ui.Cx, "system_sdk")).optional.child).pointer.child;
const ClipboardTestVTable = @typeInfo(@FieldType(ClipboardTestSdk, "vtable")).pointer.child;
const ClipboardTestPump = @typeInfo(@FieldType(ClipboardTestVTable, "pump_events")).pointer.child;
const ClipboardTestBackend = struct {
    text: []const u8 = "PASTE",
    copied: [128]u8 = undefined,
    copied_len: usize = 0,
    reads: usize = 0,
    writes: usize = 0,
    fail_set: bool = false,
    fn deinit(_: *anyopaque, _: std.mem.Allocator) void {}
    fn pump(_: *anyopaque, _: @typeInfo(ClipboardTestPump).@"fn".param_types[1].?, _: u32) @typeInfo(ClipboardTestPump).@"fn".return_type.? {
        return .{ .should_continue = true };
    }
    fn set(raw: *anyopaque, value: []const u8) error{BufferTooSmall}!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.fail_set or value.len > self.copied.len) return error.BufferTooSmall;
        @memcpy(self.copied[0..value.len], value);
        self.copied_len = value.len;
        self.text = self.copied[0..value.len];
        self.writes += 1;
    }
    fn get(raw: *anyopaque, out: []u8) error{BufferTooSmall}![]const u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (out.len < self.text.len) return error.BufferTooSmall;
        @memcpy(out[0..self.text.len], self.text);
        self.reads += 1;
        return out[0..self.text.len];
    }
    fn len(raw: *anyopaque) error{}!usize {
        return @as(*@This(), @ptrCast(@alignCast(raw))).text.len;
    }
    const vtable: ClipboardTestVTable = .{ .name = "ssh-clipboard-test", .deinit = deinit, .pump_events = pump, .clipboard = .{ .set_text = set, .get_text = get, .get_text_len = len } };
};

test "SSH clipboard public drag release copies once and right click pastes despite selection" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.worker.vt.feed("abcdef");
    var clipboard: ClipboardTestBackend = .{};
    var sdk = ClipboardTestSdk.init(a, &clipboard, &ClipboardTestBackend.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setSystemSdk(&sdk);
    cx.setViewport(600, 180);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    view.bindWorker(fixture.presentation());
    try view.setOutput(cx, "abcdef");
    _ = cx.render();
    view.updateMetrics();
    const x = view.metrics.origin_x + view.metrics.cell_width * 0.1;
    const y = view.metrics.origin_y + view.metrics.cell_height * 0.5;
    // Ghostty selection endpoints include the final cell.
    const end_x = x + 2 * view.metrics.cell_width;
    cx.handleMouseDownEx(x, y, .left, .{});
    cx.handleMouseMoveEx(end_x, y, .{});
    cx.handleMouseUpEx(end_x, y, .left, .{});
    try std.testing.expectEqualStrings("abc", clipboard.text);
    try std.testing.expectEqual(@as(usize, 1), clipboard.writes);
    try std.testing.expect(view.hasSelection() and !view.selection.dragging);
    cx.handleMouseUpEx(end_x, y, .left, .{});
    cx.handleMouseMoveEx(end_x + view.metrics.cell_width, y, .{});
    try std.testing.expectEqual(@as(usize, 1), clipboard.writes);
    clipboard.text = "EXACT_PASTE";
    cx.handleMouseDownEx(x, y, .right, .{});
    cx.handleMouseUpEx(x, y, .right, .{});
    var queued: [32]u8 = undefined;
    try std.testing.expectEqualStrings("EXACT_PASTE", fixture.worker.input.drain(&queued));
    try std.testing.expectEqual(@as(usize, 1), clipboard.reads);
    try std.testing.expectEqual(@as(usize, 1), clipboard.writes);
    try std.testing.expectEqualStrings("EXACT_PASTE", clipboard.text);
    cx.handleMouseDownEx(x, y, .left, .{});
    cx.handleMouseUpEx(x, y, .left, .{});
    try std.testing.expect(!view.hasSelection());
    try std.testing.expectEqual(@as(usize, 1), clipboard.writes);
    try std.testing.expectEqualStrings("EXACT_PASTE", clipboard.text);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
}

test "terminal selection overlays allocate only selected rows and reuse them" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 200);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    _ = cx.render();
    try std.testing.expectEqual(@as(usize, 0), view.selection_overlay_len);
    view.frame_rows = 3;
    view.frame_cols = 20;
    view.selection.begin(.{ .row = 0, .col = 1 });
    view.selection.update(.{ .row = 1, .col = 3 });
    view.renderOverlays();
    try std.testing.expectEqual(@as(usize, 2), view.selection_overlay_len);
    const first = view.selection_overlays[0];
    view.selection.clear();
    view.renderOverlays();
    try std.testing.expect(first.style.display == .none);
    view.selection.begin(.{ .row = 0, .col = 1 });
    view.selection.update(.{ .row = 0, .col = 3 });
    view.renderOverlays();
    try std.testing.expectEqual(@as(usize, 2), view.selection_overlay_len);
    try std.testing.expect(first == view.selection_overlays[0]);
    try std.testing.expect(first.style.display == .flex);
    try std.testing.expect(view.selection_overlays[1].style.display == .none);
}

test "SSH clipboard nested pane maps native window coordinates to its actual VT cells" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.worker.vt.feed("abcdef");
    var clipboard: ClipboardTestBackend = .{};
    var sdk = ClipboardTestSdk.init(a, &clipboard, &ClipboardTestBackend.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setSystemSdk(&sdk);
    cx.setViewport(1440, 900);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .padding = .{ .left = 238, .top = 66 } }, .{});
    cx.root = root;
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    try root.appendChild(a, view.root);
    view.bindWorker(fixture.presentation());
    try view.setOutput(cx, "abcdef");
    _ = cx.render();
    view.updateMetrics();
    const content = view.rows_box.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 238), content.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 66), content.y, 0.01);
    try std.testing.expectApproxEqAbs(content.x + 11, view.metrics.origin_x, 0.01);
    try std.testing.expectApproxEqAbs(content.y + 4, view.metrics.origin_y, 0.01);
    const x = view.metrics.origin_x + view.cell_width * 0.25;
    const y = view.metrics.origin_y + view.cell_height * 0.5;
    const end = x + view.cell_width * 2;
    cx.handleMouseDownEx(x, y, .left, .{});
    cx.handleMouseMoveEx(end, y, .{});
    cx.handleMouseUpEx(end, y, .left, .{});
    try std.testing.expectEqualStrings("abc", clipboard.text);
    try std.testing.expectEqual(@as(usize, 1), clipboard.writes);
    const selected = view.selection.normalized().?;
    try std.testing.expectEqual(@as(u64, 0), selected.start_row);
    try std.testing.expectEqual(@as(u16, 0), selected.start_col);
    try std.testing.expectEqual(@as(u16, 2), selected.end_col);
    view.has_frame = true;
    view.frame_cols = 32;
    view.frame_rows = 3;
    view.frame_cursor = .{ .row = 0, .col = 2, .visible = true };
    view.renderSelectionOverlays();
    view.renderCursorOverlay();
    _ = cx.render();
    const highlight = view.selection_overlays[0].globalRect();
    const cursor = view.cursor_overlay.globalRect();
    try std.testing.expectApproxEqAbs(view.metrics.origin_x, highlight.x, 0.01);
    try std.testing.expectApproxEqAbs(view.metrics.origin_y, highlight.y, 0.01);
    try std.testing.expectApproxEqAbs(view.metrics.origin_x + 2 * view.cell_width, cursor.x, 0.01);
    try std.testing.expectApproxEqAbs(view.metrics.origin_y, cursor.y, 0.01);
}

test "SSH clipboard multiline uses existing Enter Esc gate and bounded queue" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    var clipboard: ClipboardTestBackend = .{ .text = "first\nsecond\nthird" };
    var sdk = ClipboardTestSdk.init(a, &clipboard, &ClipboardTestBackend.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setSystemSdk(&sdk);
    cx.setViewport(600, 180);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    defer view.clearPendingPaste();
    cx.root = view.root;
    view.bindWorker(fixture.presentation());
    _ = cx.render();
    cx.handleMouseDownEx(40, 40, .right, .{});
    cx.handleMouseUpEx(40, 40, .right, .{});
    try std.testing.expect(view.paste_confirmation_pending);
    try std.testing.expectEqualStrings(clipboard.text, view.pending_paste.?);
    view.pumpPendingPaste();
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
    try std.testing.expectError(error.PendingPaste, view.requestPaste("other"));
    cx.handleKeyDown(.escape, .{});
    cx.handleKeyUp(.escape, .{});
    try std.testing.expect(!view.paste_confirmation_pending and view.pending_paste == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
    cx.handleMouseDownEx(40, 40, .right, .{});
    cx.handleMouseUpEx(40, 40, .right, .{});
    cx.handleKeyDown(.@"return", .{});
    cx.handleKeyUp(.@"return", .{});
    try std.testing.expect(!view.paste_confirmation_pending);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
    view.pumpPendingPaste();
    var queued: [32]u8 = undefined;
    try std.testing.expect(cx.nextWakeDelayNs().? <= 8 * std.time.ns_per_ms);
    // A full queue and silent remote still owe an autonomous retry.
    cx.next_redraw_scheduled_at = null;
    cx.next_redraw_delay_ns = null;
    view.pumpPendingPaste();
    try std.testing.expect(cx.nextWakeDelayNs().? <= 8 * std.time.ns_per_ms);
    const first = fixture.worker.input.drain(&queued);
    try std.testing.expectEqualStrings(clipboard.text[0..16], first);
    view.pumpPendingPaste();
    try std.testing.expectEqualStrings(clipboard.text[16..], fixture.worker.input.drain(&queued));
    try std.testing.expect(view.pending_paste == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
}

test "SSH clipboard rejects invalid oversized full queue and read only without false success" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    var clipboard: ClipboardTestBackend = .{};
    var sdk = ClipboardTestSdk.init(a, &clipboard, &ClipboardTestBackend.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setSystemSdk(&sdk);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    view.bindWorker(fixture.presentation());
    try std.testing.expectError(error.InvalidPaste, view.requestPaste("bad\xff"));
    try std.testing.expectError(error.InvalidPaste, view.requestPaste("line\n\x1b[200~bad"));
    const oversized = try a.alloc(u8, 1024 * 1024 + 1);
    defer a.free(oversized);
    @memset(oversized, 'a');
    try std.testing.expectError(error.PasteTooLarge, view.requestPaste(oversized));
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
    try fixture.worker.input.push("0123456789abcdef");
    try std.testing.expectError(error.Full, view.requestPaste("PASTE"));
    var queued: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0123456789abcdef", fixture.worker.input.drain(&queued));
    view.history.selected = 0;
    try std.testing.expectError(error.ReadOnlyTerminal, view.pasteClipboard());
    view.history.selected = null;
    view.tombstone.end("closed");
    try std.testing.expectError(error.ReadOnlyTerminal, view.pasteClipboard());
    try std.testing.expectEqual(@as(usize, 0), clipboard.reads);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
}

test "SSH clipboard drag copies real unicode and archived frame while paste stays read only" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    const unicode = "A界e\u{301}Z";
    _ = try fixture.worker.vt.feed(unicode);
    var clipboard: ClipboardTestBackend = .{};
    var sdk = ClipboardTestSdk.init(a, &clipboard, &ClipboardTestBackend.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setSystemSdk(&sdk);
    cx.setViewport(600, 180);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    view.bindWorker(fixture.presentation());
    try view.setOutput(cx, unicode);
    _ = cx.render();
    view.updateMetrics();
    const x = view.metrics.origin_x + view.metrics.cell_width * 0.1;
    const y = view.metrics.origin_y + view.metrics.cell_height * 0.5;
    cx.handleMouseDownEx(x, y, .left, .{});
    cx.handleMouseMoveEx(x + 3 * view.metrics.cell_width, y, .{});
    cx.handleMouseUpEx(x + 3 * view.metrics.cell_width, y, .left, .{});
    try std.testing.expectEqualStrings("A界e\u{301}", clipboard.text);
    clipboard.fail_set = true;
    try std.testing.expectError(error.ClipboardUnavailable, view.copyWorkerSelection());
    try std.testing.expectEqual(@as(usize, 1), clipboard.writes);
    clipboard.fail_set = false;
    const archived = "ARCHIVED";
    var wire: [text_frame.header_bytes + archived.len]u8 = undefined;
    text_frame.encodeHeader(wire[0..text_frame.header_bytes], .{}, 32, 1, 0, archived.len);
    @memcpy(wire[text_frame.header_bytes..], archived);
    try view.history.append(1, &wire);
    try std.testing.expect(view.history.open());
    view.bindArchived();
    cx.handleMouseDownEx(x, y, .left, .{});
    cx.handleMouseMoveEx(x + 4 * view.metrics.cell_width, y, .{});
    cx.handleMouseUpEx(x + 4 * view.metrics.cell_width, y, .left, .{});
    try std.testing.expectEqualStrings("ARCH", clipboard.text);
    try std.testing.expectEqual(@as(usize, 2), clipboard.writes);
    try std.testing.expectError(error.ReadOnlyTerminal, view.pasteClipboard());
    try std.testing.expectEqual(@as(usize, 0), clipboard.reads);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
}

test "sync commands reach workspace approval after trusted End and never toggle local broadcast" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var provider: TrustedCompletionFixture = .{ .buffer = "" };
    try provider.init(&view);
    defer provider.base.deinit();
    defer view.unbindTerminalService(provider.base.service().binding.origin_session.?);
    const Observer = struct {
        calls: usize = 0,
        last_on: bool = false,
        fn command(raw: ?*anyopaque, text: []const u8, executed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!executed) return;
            switch (builtin_commands.parse(text)) {
                .sync => |enabled| {
                    self.calls += 1;
                    self.last_on = enabled;
                },
                else => {},
            }
        }
    };
    var observer: Observer = .{};
    view.palette_observer = .{ .context = &observer, .on_command = Observer.command };
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "@"));
    try provider.acknowledge(&view);
    view.closeCommandPalette();
    try view.local_editor.adopt(cx.allocator, "@sync on");
    view.executeLocalCommand();
    try std.testing.expectEqual(terminal_service.trusted_edit.Kind.end, provider.request_kind);
    try std.testing.expectEqual(@as(usize, 0), observer.calls);
    try provider.acknowledge(&view);
    try std.testing.expectEqual(@as(usize, 1), observer.calls);
    try std.testing.expect(observer.last_on);
    try std.testing.expect(!view.local_state.broadcast);
    try view.local_editor.adopt(cx.allocator, "@sync off");
    view.executeLocalCommandChecked();
    try std.testing.expectEqual(@as(usize, 2), observer.calls);
    try std.testing.expect(!observer.last_on);
    try std.testing.expect(!view.local_state.broadcast);
    try std.testing.expectEqualStrings("", provider.base.written.items);
}

test "terminal prepared font preserves fixed columns across colored SGR runs" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 300);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.setTypographyFamily(14, 1.5, 400, "Menlo", 7);
    view.cell_width = 9;
    const row = try view.ensureRowNode(cx, 0);
    try row.setTextContent(cx.allocator, "first-directory    second-directory    tail");
    var props = row.getText().?;
    props.spans = &.{
        .{ .start = 0, .end = 15, .color = ui.Color.hex(0x76a5cc), .font_weight = 700 },
        .{ .start = 19, .end = 35, .color = ui.Color.hex(0x76a5cc), .font_weight = 700 },
        .{ .start = 39, .end = 43, .color = ui.Color.WHITE },
    };
    row.setText(props);
    cx.layout();
    _ = cx.render();
    var found: usize = 0;
    var origin_x: ?f32 = null;
    for (cx.display_list.items.items) |item| switch (item) {
        .text_run => |run| if (run.header.node_id == row.id) {
            try std.testing.expectEqual(@as(f32, 9), run.monospace_char_width);
            if (origin_x == null) origin_x = run.x;
            try std.testing.expectApproxEqAbs(origin_x.? + @as(f32, @floatFromInt(run.blob_byte_start)) * 9, run.x, 0.01);
            found += 1;
        },
        else => {},
    };
    try std.testing.expect(found >= 3);
}

test "builtin command SSH surface dispatches typed @up with application cursor keys at a shell prompt" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    var worker: ClipboardTestWorker = .{};
    try worker.init();
    defer worker.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    view.bindWorker(worker.presentation());
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    const Observer = struct {
        uploads: usize = 0,
        fn command(raw: ?*anyopaque, text: []const u8, executed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (executed and std.mem.eql(u8, text, "@up")) self.uploads += 1;
        }
    };
    var observer: Observer = .{};
    view.palette_observer = .{ .context = &observer, .on_command = Observer.command };
    for ([_][]const u8{
        "$ \x1b[?1h\x1b[?2004h",
        "\x1b[?2004l\r\n\x1b]133;A\x07$ \x1b]133;B\x07",
    }, 1..) |prompt, count| {
        _ = try transport.vt.feed(prompt);
        _ = try view.refreshTerminalService(fixture.owner, true);
        cx.handleTextInput("@");
        try std.testing.expect(view.palette.isOpen());
        cx.handleTextInput("u");
        cx.handleTextInput("p");
        cx.handleKeyDown(.@"return", .{});
        try std.testing.expectEqual(count, observer.uploads);
        try std.testing.expectEqualStrings("", transport.written.items);
    }
}

test "builtin command SSH surface works without prompt markers and preserves shell input gates" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    var worker: ClipboardTestWorker = .{};
    try worker.init();
    defer worker.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    view.bindWorker(worker.presentation());
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    _ = try transport.vt.feed("[root@localhost ~]# ");
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!view.terminal_surface.?.snapshot.?.projection.at_prompt);
    cx.handleTextInput("@");
    try std.testing.expect(view.palette.isOpen());
    try std.testing.expectEqualStrings("@", view.local_input_node.getText().?.content);
    try std.testing.expect(view.local_input_cache.placed);
    cx.handleTextInput("t");
    cx.handleTextInput("s");
    try std.testing.expectEqualStrings("@ts", view.local_input_node.getText().?.content);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expect(!view.palette_cache.placed);
    try std.testing.expect(view.palette_panel.style.display == .none);
    try std.testing.expect(view.local_state.timestamp_gutter);
    try std.testing.expect(!view.local_input_cache.placed);
    cx.handleTextInput("@ts off");
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(!view.local_state.timestamp_gutter);
    try std.testing.expectEqualStrings("", transport.written.items);

    cx.handleTextInput("echo ");
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    try std.testing.expect(!view.palette.isOpen());
    view.line.clearLine();
    view.line.markUnknown();
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    view.line.clearLine();
    for ([_]struct { enter: []const u8, leave: []const u8 }{
        .{ .enter = "\x1b[?1049h", .leave = "\x1b[?1049l" },
        .{ .enter = "\x1b[?1h", .leave = "\x1b[?1l" },
        .{ .enter = "\x1b[?1000h", .leave = "\x1b[?1000l" },
    }) |mode| {
        _ = try transport.vt.feed(mode.enter);
        _ = try view.refreshTerminalService(fixture.owner, true);
        try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
        try std.testing.expect(!view.palette.isOpen());
        _ = try transport.vt.feed(mode.leave);
    }
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(TerminalViewNode.serviceEditText(&view, "@"));
    try std.testing.expect(view.palette.isOpen());
    view.closeCommandPalette();
    view.terminal_surface.?.snapshot.?.read_only = true;
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    try std.testing.expectEqualStrings("echo ", transport.written.items);
}

test "builtin command local PTY routes only foreground SSH shell input without an editor lease" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    transport.execution = .{ .owner = fixture.owner, .foreground_ssh = true };
    _ = try transport.vt.feed("Password: ");
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    try std.testing.expect(view.openExplicitCommandPalette());
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(!view.local_ssh_palette);
    _ = try transport.vt.feed("\r\nnode% \x1b[?1h\x1b[?2004h");
    _ = try view.refreshTerminalService(fixture.owner, true);
    transport.execution.?.foreground_ssh = false;
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    transport.execution.?.foreground_ssh = true;
    transport.execution.?.owner.generation += 1;
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    transport.execution.?.owner = fixture.owner;
    cx.handleTextInput("@");
    try std.testing.expect(view.palette.isOpen() and view.palette.local_session);
    cx.handleTextInput("ts on");
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(view.local_state.timestamp_gutter);
    cx.handleTextInput("@");
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expectEqualStrings("", transport.written.items);
    cx.handleTextInput("@");
    cx.handleTextInput("@");
    try std.testing.expect(!view.palette.isOpen());
    cx.handleTextInput("name");
    cx.handleTextInput("@");
    try std.testing.expect(!view.palette.isOpen());
    cx.handleTextInput("example");
    try std.testing.expectEqualStrings("@name@example", transport.written.items);
    cx.handleKeyDown(.@"return", .{});
    cx.handleTextInput("@@literal");
    try std.testing.expectEqualStrings("@name@example\r@literal", transport.written.items);
}

test "builtin command explicit palette opens in an unintegrated nested SSH without sending input" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    var worker: ClipboardTestWorker = .{};
    try worker.init();
    defer worker.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    view.bindWorker(worker.presentation());
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    _ = try transport.vt.feed("root@second-node:~# ");
    _ = try view.refreshTerminalService(fixture.owner, true);
    view.setRemoteInputContext(.{ .prompt_editing = false });
    view.line.markUnknown();
    // Uncertain text input still belongs to the foreground application.
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expect(view.openExplicitCommandPalette());
    try std.testing.expect(view.palette.isOpen());
    cx.handleTextInput("new --pick");
    try std.testing.expectEqualStrings("new --pick", view.palette.query.items);
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(!view.palette.isOpen());
    try std.testing.expectEqualStrings("", transport.written.items);
    // Explicit entry does not interrupt composition or a read-only surface.
    view.terminal_surface.?.setPreedit("候");
    try std.testing.expect(!view.openExplicitCommandPalette());
    view.terminal_surface.?.setPreedit("");
    view.terminal_surface.?.snapshot.?.read_only = true;
    try std.testing.expect(!view.openExplicitCommandPalette());
}

test "builtin command download completion retains busy target checks and the original call until recovery or timeout" {
    const fixture = @import("terminal_surface_tests.zig");
    const exec = @import("../ai/execbridge.zig");
    const Probe = struct {
        base: fixture.FakeTransport = undefined,
        guard_busy: bool = true,
        cwd_requests: usize = 0,
        path_requests: usize = 0,
        closes: usize = 0,
        aborts: usize = 0,
        fn snapshot(raw: *anyopaque, _: @import("../host/session_host.zig").ServiceHandle) !terminal_service.execution.Snapshot {
            const base: *fixture.FakeTransport = @ptrCast(@alignCast(raw));
            const self: *@This() = @fieldParentPtr("base", base);
            if (self.guard_busy) return error.WorkerBusy;
            return self.base.execution.?;
        }
        fn cwd(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.cwd_requests += 1;
        }
        fn complete(raw: *anyopaque, _: []const u8) !@import("builtin_completion.zig").Call {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.path_requests += 1;
            self.guard_busy = true;
            return self.call();
        }
        fn call(self: *@This()) @import("builtin_completion.zig").Call {
            return .{ .bridge = .{ .ctx = self, .exec_fn = start, .abort_fn = abort, .poll_fn = poll, .close_fn = close, .close_call_fn = closeCall }, .handle = .{ .ptr = self } };
        }
        fn start(raw: *anyopaque, _: []const u8, _: exec.ExecOpts) !exec.ExecHandle {
            return .{ .ptr = raw };
        }
        fn poll(_: exec.ExecHandle) ?exec.ExecResult {
            return .{ .stdout = "/tmp/file.txt\x00", .stderr = "", .exit_code = 0, .elapsed_ms = 0 };
        }
        fn abort(handle: exec.ExecHandle) void {
            const self: *@This() = @ptrCast(@alignCast(handle.ptr));
            self.aborts += 1;
        }
        fn close(_: *anyopaque) void {}
        fn closeCall(handle: exec.ExecHandle) !@import("../host/operation.zig").Cleanup {
            const self: *@This() = @ptrCast(@alignCast(handle.ptr));
            self.closes += 1;
            return .released;
        }
    };
    var probe: Probe = .{};
    try probe.base.init(12, 80);
    defer probe.base.deinit();
    probe.base.execution = .{ .owner = fixture.owner };
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var service = probe.base.service();
    var service_table = service.vtable.*;
    service_table.execution_snapshot = Probe.snapshot;
    service.vtable = &service_table;
    try view.bindTerminalService(service);
    var runtime_table: Presentation.VTable = undefined;
    runtime_table.requestCurrentDirectory = Probe.cwd;
    runtime_table.completeRemotePath = Probe.complete;
    var runtime: Presentation = .{ .context = &probe, .vtable = &runtime_table };
    view.worker = &runtime;
    defer view.worker = null;
    try view.local_editor.adopt(cx.allocator, "@dl /tmp/");
    try std.testing.expect(view.completeBuiltinParameter(false));
    try std.testing.expect(view.builtin_completion.waiting_cwd);
    try std.testing.expectEqualStrings("@dl /tmp/", view.builtin_completion.draft.?);
    try std.testing.expectEqual(@as(usize, 0), probe.cwd_requests);
    view.pollBuiltinCompletion();
    try std.testing.expect(view.builtin_completion.waiting_cwd);
    try std.testing.expectEqual(@as(usize, 0), probe.path_requests);
    probe.guard_busy = false;
    view.pollBuiltinCompletion();
    // The accepted call's completed result stays borrowed while the final
    // target check is busy; no duplicate cwd/exec and no premature close.
    try std.testing.expectEqual(@as(usize, 1), probe.cwd_requests);
    try std.testing.expectEqual(@as(usize, 1), probe.path_requests);
    try std.testing.expect(view.builtin_completion.call != null);
    try std.testing.expect(!view.builtin_completion.consumed);
    view.pollBuiltinCompletion();
    try std.testing.expectEqual(@as(usize, 0), probe.closes);
    probe.guard_busy = false;
    view.pollBuiltinCompletion();
    try std.testing.expectEqualStrings("@dl \"/tmp/file.txt\"", view.local_editor.text.items);
    try std.testing.expectEqual(@as(usize, 1), probe.cwd_requests);
    try std.testing.expectEqual(@as(usize, 1), probe.path_requests);
    try std.testing.expectEqual(@as(usize, 1), probe.closes);
    try std.testing.expect(view.builtin_completion.call == null);
    view.builtin_completion.deinit(cx.allocator);
    try view.local_editor.adopt(cx.allocator, "@dl /tmp/");
    view.builtin_completion.draft = try cx.allocator.dupe(u8, view.local_editor.text.items);
    view.builtin_completion.waiting_cwd = true;
    view.builtin_completion.started_ms = wallClockMs() - 5001;
    probe.guard_busy = true;
    view.pollBuiltinCompletion();
    try std.testing.expect(!view.builtin_completion.waiting_cwd);
    try std.testing.expect(view.builtin_completion.draft == null);
    // A final-check timeout releases the same original finished call without
    // applying candidates or reissuing the remote operation.
    view.builtin_completion.draft = try cx.allocator.dupe(u8, view.local_editor.text.items);
    view.builtin_completion.call = probe.call();
    view.builtin_completion.started_ms = wallClockMs() - 5001;
    view.pollBuiltinCompletion();
    try std.testing.expect(view.builtin_completion.call == null);
    try std.testing.expectEqualStrings("@dl /tmp/", view.local_editor.text.items);
    try std.testing.expectEqual(@as(usize, 2), probe.closes);
    try std.testing.expectEqual(@as(usize, 0), probe.aborts);
}

test "builtin command nested SSH download completion never queries the connected parent" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    var worker: ClipboardTestWorker = .{};
    try worker.init();
    defer worker.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    view.bindWorker(worker.presentation());
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    transport.execution = .{ .owner = fixture.owner, .shell = .{ .depth = 1 } };
    try view.local_editor.adopt(cx.allocator, "@dl /srv/");
    try std.testing.expect(TerminalViewNode.serviceEditKey(&view, .tab, .{}));
    try std.testing.expect(!view.builtin_completion.waiting_cwd);
    try std.testing.expect(view.builtin_completion.call == null);
    // The unreachable target is a finished attempt in the terminal stream,
    // not a floating hint left over later output.
    const records = view.terminal_surface.?.composite.records.items;
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqual(@import("terminal_document.zig").State.failure, records[0].state);
    try std.testing.expectEqualStrings("@dl /srv/", records[0].command);
    try std.testing.expect(std.mem.indexOf(u8, records[0].output, "@new") != null);
    try std.testing.expect(!view.local_editor.active);
    try std.testing.expect(view.command_message_text == null or view.command_message_text.?.style.display == .none);
    // A switch while waiting for cwd also invalidates the pending completion.
    try view.local_editor.adopt(cx.allocator, "@dl /srv/");
    view.builtin_completion.draft = try cx.allocator.dupe(u8, view.local_editor.text.items);
    view.builtin_completion.waiting_cwd = true;
    view.pollBuiltinCompletion();
    try std.testing.expect(!view.builtin_completion.waiting_cwd);
    try std.testing.expect(view.builtin_completion.call == null);
    try std.testing.expectEqualStrings("", transport.written.items);
    try std.testing.expectEqual(@as(usize, 0), worker.worker.input.pending());
}

test "builtin command SSH surface recovers a redrawn empty prompt before repeated upload" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(12, 80);
    defer transport.deinit();
    var worker: ClipboardTestWorker = .{};
    try worker.init();
    defer worker.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 500);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    view.bindWorker(worker.presentation());
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    _ = try transport.vt.feed("\x1b]133;A\x07[root@localhost ~]# \x1b]133;B\x07");
    _ = try view.refreshTerminalService(fixture.owner, true);
    cx.handleTextInput("@up");
    try std.testing.expect(view.palette.isOpen());
    cx.handleKeyDown(.escape, .{});
    cx.handleTextInput("ls");
    cx.handleKeyDown(.@"return", .{});
    _ = try transport.vt.feed("ls\r\nfile.txt\r\n\x1b]133;A\x07[root@localhost ~]# \x1b]133;B\x07");
    _ = try view.refreshTerminalService(fixture.owner, true);
    // Readline can redraw an empty prompt after a control key. The local
    // byte tracker is unknown, but the shell integration has fresh evidence.
    cx.handleKeyDown(.l, .{ .ctrl = true });
    try std.testing.expect(view.line.unknown);
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    transport.execution = .{ .owner = fixture.owner, .completion_source = .shell_reported, .shell = .{ .prompt_ready = false } };
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    transport.execution.?.shell.prompt_ready = true;
    transport.execution.?.input_ready = false;
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    transport.execution.?.input_ready = true;
    transport.execution.?.owner.generation += 1;
    try std.testing.expect(!TerminalViewNode.serviceEditText(&view, "@"));
    transport.execution.?.owner = fixture.owner;
    cx.handleTextInput("@");
    cx.handleTextInput("u");
    cx.handleTextInput("p");
    try std.testing.expect(view.palette.isOpen());
    try std.testing.expectEqualStrings("up", view.palette.query.items);
    try std.testing.expect(view.line.atLineStart());
    try std.testing.expectEqualStrings("ls\r\x0c", transport.written.items);
}

test "builtin command whole SSH paste stays local and invalid parameters explain recovery" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    view.bindWorker(fixture.presentation());
    _ = cx.render();
    cx.setFocus(view.root);
    try view.requestPaste("@dl");
    _ = TerminalViewNode.onWorkerKeyDown(.@"return", .{}, &view);
    try std.testing.expect(view.local_editor.active);
    try std.testing.expectEqualStrings("@dl ", view.local_editor.text.items);
    try std.testing.expect(view.command_message_text == null);
    _ = TerminalViewNode.onWorkerKeyDown(.@"return", .{}, &view);
    try std.testing.expect(std.mem.indexOf(u8, view.command_message_text.?.getText().?.content, "缺少必要参数") != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
    view.setPreedit("Ver");
    try std.testing.expectEqualStrings("@dl Ver", view.local_input_node.getText().?.content);
    view.clearPreedit();
    _ = TerminalViewNode.onWorkerEvent(.{ .text_input = .{ .text = "Verify" } }, &view);
    try std.testing.expectEqualStrings("Verify", builtin_commands.parse(view.local_editor.text.items).download.remote_path);
    view.cancelLocalCommand();
    try view.requestPaste("@ts");
    const before = view.local_state.timestamp_gutter;
    _ = TerminalViewNode.onWorkerKeyDown(.@"return", .{}, &view);
    try std.testing.expectEqual(!before, view.local_state.timestamp_gutter);
    try std.testing.expectEqual(@as(usize, 0), fixture.worker.input.pending());
}

test "builtin command observer retains the actual pane origin" {
    const Sink = struct {
        origin: ?*TerminalViewNode = null,
        fn old(_: ?*anyopaque, _: []const u8, _: bool) void {}
        fn received(raw: ?*anyopaque, origin: *TerminalViewNode, text: []const u8, executed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (executed and std.mem.eql(u8, text, "@grp origin")) self.origin = origin;
        }
    };
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var sink: Sink = .{};
    view.palette_observer = .{ .context = &sink, .on_command = Sink.old, .on_command_from = Sink.received };
    try view.local_editor.adopt(a, "@grp origin");
    view.executeLocalCommandChecked();
    try std.testing.expect(sink.origin == &view);
    try std.testing.expect(!view.local_editor.active);
}

test "terminal scrollback wheel reaches native SSH output without application command records" {
    const a = std.testing.allocator;
    var adapter = try @import("../vt/ghostty_adapter.zig").Adapter.init(a, 3, 32);
    defer adapter.destroy();
    for (0..100) |i| {
        var buffer: [32]u8 = undefined;
        _ = try adapter.feed(try std.fmt.bufPrint(&buffer, "scroll-row-{d}\r\n", .{i}));
    }
    var source: @import("terminal_document_source.zig").Source = .{ .adapter = &adapter, .owner = .{ .session_id = @fromBackingInt(5) } };
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    const document = try a.create(@import("terminal_document.zig").Document);
    document.* = @import("terminal_document.zig").Document.init(a, source.service(), source.owner);
    view.legacy_document = document;
    view.bindArchived();
    try std.testing.expect(!document.enabled);
    _ = try view.refreshLegacyDocument();
    cx.layout();
    // Wheel scrolling belongs to the presented document, not the native VT.
    var before = try document.service().snapshot(a);
    defer before.deinit(a);
    const rect = view.root.globalRect();
    cx.handleScroll(.{ .x = rect.x + 100, .y = rect.y + 50, .dx = 0, .dy = 200 });
    var above = try document.service().snapshot(a);
    defer above.deinit(a);
    try std.testing.expect(above.projection.scrollback.viewport_offset < before.projection.scrollback.viewport_offset);
    try std.testing.expect(!std.mem.eql(u8, before.projection.graphemes, above.projection.graphemes));
    try std.testing.expect(!document.enabled);
    cx.handleScroll(.{ .x = rect.x + 100, .y = rect.y + 50, .dx = 0, .dy = -200 });
    var bottom = try document.service().snapshot(a);
    defer bottom.deinit(a);
    try std.testing.expectEqual(before.projection.scrollback.viewport_offset, bottom.projection.scrollback.viewport_offset);
    try std.testing.expectEqualSlices(u8, before.projection.graphemes, bottom.projection.graphemes);
    var native = try adapter.copyProjection(a);
    defer native.deinit(a);
    try std.testing.expectEqual(before.projection.scrollback.viewport_offset, native.scrollback.viewport_offset);
}

test "SSH startup rows and live cursor share the terminal grid origin" {
    const a = std.testing.allocator;
    var adapter = try @import("../vt/ghostty_adapter.zig").Adapter.init(a, 6, 80);
    defer adapter.destroy();
    var source: @import("terminal_document_source.zig").Source = .{ .adapter = &adapter, .owner = .{ .session_id = @fromBackingInt(5) } };
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.setOutput(cx, "正在连接…");
    const document = try a.create(@import("terminal_document.zig").Document);
    document.* = @import("terminal_document.zig").Document.init(a, source.service(), source.owner);
    view.legacy_document = document;
    _ = try view.refreshLegacyDocument();
    _ = try adapter.feed("Authorized users only.\r\n[root@ai01 ~]# ");
    _ = try view.refreshLegacyDocument();
    cx.layout();
    view.updateMetrics();
    const first = view.row_nodes[0].?.globalRect();
    try std.testing.expectEqualStrings("Authorized users only.", view.row_texts[0]);
    try std.testing.expectApproxEqAbs(view.metrics.origin_y, first.y, 0.01);
    try std.testing.expectEqual(@as(u16, 1), view.frame_cursor.row);
    try std.testing.expectEqual(@as(u16, 15), view.frame_cursor.col);

    // The target server starts its login banner with CRLF. Preserve that real
    // empty row while placing the live cursor after the final prompt.
    _ = try adapter.feed("\x1b[2J\x1b[H\r\nAuthorized users only.\r\n[root@ai01 ~]# ");
    _ = try view.refreshLegacyDocument();
    try std.testing.expectEqualStrings("", view.row_texts[0]);
    try std.testing.expectEqualStrings("Authorized users only.", view.row_texts[1]);
    try std.testing.expectEqual(@as(u16, 2), view.frame_cursor.row);
    try std.testing.expectEqual(@as(u16, 15), view.frame_cursor.col);

    try view.local_editor.adopt(a, "@log");
    view.executeLocalCommandChecked();
    try std.testing.expect(view.history.selected != null);
    try std.testing.expect(!view.frame_cursor.visible);
    view.closeHistory();
    _ = try adapter.feed("\r\n[root@ai01 ~]# ");
    _ = try view.refreshLegacyDocument();
    var live = try document.service().snapshot(a);
    defer live.deinit(a);
    try std.testing.expect(view.frame_cursor.visible);
    try std.testing.expectEqual(live.projection.cursor.row, view.frame_cursor.row);
    try std.testing.expectEqual(live.projection.cursor.col, view.frame_cursor.col);
    try std.testing.expect(view.frame_cursor.row > 0);
    try std.testing.expectEqual(@as(u16, 15), view.frame_cursor.col);
}

test "terminal wire styles preserve explicit black and white" {
    const wire = [_]text_frame.WireSpan{.{ .start = 0, .end = 1, .color = 0x000000ff, .bg = 0xffffffff, .flags = 0 }};
    const spans = try buildUiSpans(std.testing.allocator, &wire, "X", 8, 14);
    defer std.testing.allocator.free(spans);
    try std.testing.expectEqual(@as(usize, 1), spans.len);
    try std.testing.expectEqual(ui.Color.BLACK, spans[0].color.?);
    try std.testing.expectEqual(ui.Color.WHITE, spans[0].bg_color.?);
}

test "history track cursor follows window pointer coordinates and captures drag outside track" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 500);
    const host = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .padding = .{ .left = 240, .top = 60 }, .direction = .column }, .{});
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    const slot = try ui.box(cx, .{ .width = .fill(), .direction = .column, .flex_shrink = 0 }, .{});
    const pane = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_height = 0, .flex_shrink = 1, .direction = .column }, .{});
    try host.appendChild(a, slot);
    try host.appendChild(a, pane);
    try pane.appendChild(a, view.root);
    try view.setHistoryHost(slot);
    cx.root = host;
    var wire: [text_frame.header_bytes + 1]u8 = undefined;
    text_frame.encodeHeader(wire[0..text_frame.header_bytes], .{}, 80, 1, 0, 1);
    wire[text_frame.header_bytes] = 'x';
    for (0..5) |i| try view.history.append(@intCast(i), &wire);
    try view.mountHistoryBar();
    try std.testing.expect(view.openHistory());
    cx.layout();
    try std.testing.expect(view.history_bar.?.parent == slot);
    try std.testing.expect(!view.history_bar.?.isDescendantOf(pane));
    const card = view.history_bar.?.globalRect();
    const viewport = view.rows_box.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 44), card.h, 0.01);
    try std.testing.expect(viewport.y >= card.y + card.h + 8 - 0.01);
    try std.testing.expectApproxEqAbs(view.root.globalRect().y + view.root.globalRect().h, viewport.y + viewport.h, 0.01);
    try std.testing.expectApproxEqAbs(view.historyContentPadding().top, view.rows_box.style.padding.top, 0.01);
    const rect = view.history_track.?.globalRect();
    try std.testing.expect(rect.x > 240);
    // The pointer target keeps the full 16px height while the visible rail
    // stays 6px, so narrowing the paint never shrinks the drag area.
    try std.testing.expectApproxEqAbs(@as(f32, 16), rect.h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 6), view.history_rail.?.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 16), view.history_thumb.?.globalRect().w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 16), view.history_thumb.?.globalRect().h, 0.01);
    // The thumb is a pure indicator: it never enters hit testing, so the track
    // remains the only pointer, focus and keyboard target.
    try std.testing.expectEqual(ui.hit.HitBehavior.pass_through, view.history_thumb.?.style.hit_behavior().?);
    try std.testing.expect(!view.history_thumb.?.behavior.interaction.focusable);
    try std.testing.expect(view.history_thumb.?.behavior.events.on_event == null);
    try std.testing.expect(view.history_thumb.?.style.shadow() != null);
    // The visual circle must read on both the terminal background and the rail.
    const states = @import("theme_states.zig");
    const c = app_theme.current();
    try std.testing.expect(states.contrast(view.history_thumb.?.getBackground(), c.terminal) >= states.graphic_min);
    try std.testing.expect(states.contrast(view.history_thumb.?.getBackground(), c.well) >= states.graphic_min);
    // A 16px square with an 8px radius renders as a circle.
    try std.testing.expectApproxEqAbs(@as(f32, 8), view.history_thumb.?.style.border.radius, 0.01);
    // A point inside the thumb still resolves to the track, never the indicator.
    const hit = cx.hitTest(rect.x + rect.w * 0.5, rect.y + rect.h / 2).?;
    try std.testing.expect(hit == view.history_track.? or hit.isDescendantOf(view.history_track.?));
    const y = rect.y + rect.h / 2;
    cx.handleMouseMove(rect.x + rect.w * 0.25, y);
    try std.testing.expectEqual(ui.CursorShape.pointer, cx.current_cursor);
    cx.handleMouseDownEx(rect.x + rect.w * 0.25, y, .left, .{});
    try std.testing.expect(view.history_dragging);
    try std.testing.expectEqual(@as(?usize, 1), view.history.selected);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), view.history_fill.?.style.ext.?.scale_x, 0.01);
    cx.handleMouseMoveEx(rect.x + rect.w * 0.30, y, .{});
    try std.testing.expectEqual(@as(?usize, 1), view.history.selected);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), view.history_fill.?.style.ext.?.scale_x, 0.01);
    cx.handleMouseMoveEx(rect.x + rect.w * 0.75, y + 50, .{});
    try std.testing.expectEqual(ui.CursorShape.pointer, cx.current_cursor);
    try std.testing.expectEqual(@as(?usize, 3), view.history.selected);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), view.history_fill.?.style.ext.?.scale_x, 0.01);
    cx.handleMouseUpEx(rect.x + rect.w + 30, y + 50, .left, .{});
    try std.testing.expect(!view.history_dragging);
    try std.testing.expect(!cx.dispatcher.hasPointerCapture());
    try std.testing.expectEqual(@as(?usize, 4), view.history.selected);
    cx.handleMouseDownEx(rect.x + rect.w * 0.75, y, .left, .{});
    cx.handleMouseMoveEx(rect.x + rect.w * 0.75, y + 50, .{});
    cx.cancelPointerInteractions(.window_blur);
    try std.testing.expect(!view.history_dragging);
    try std.testing.expectEqual(ui.CursorShape.text, cx.current_cursor);
    view.closeHistory();
    cx.layout();
    try std.testing.expect(view.history_bar.?.style.display == .none);
    try std.testing.expect(slot.style.display == .none);
    try std.testing.expectApproxEqAbs(view.root.globalRect().y, view.rows_box.globalRect().y, 0.01);
    try std.testing.expect(view.openHistory());
    try view.setHistoryHost(null);
    try std.testing.expect(slot.style.display == .none);
    try std.testing.expect(view.history_bar.?.parent == view.root);
    try view.setHistoryHost(slot);
    try std.testing.expect(slot.style.display == .flex);
    try std.testing.expect(view.history_bar.?.parent == slot);
}

test "history thumb tracks replay position and hover emphasis without becoming a target" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1000, 480);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var wire: [text_frame.header_bytes + 1]u8 = undefined;
    text_frame.encodeHeader(wire[0..text_frame.header_bytes], .{}, 80, 1, 0, 1);
    wire[text_frame.header_bytes] = 'x';
    for (0..5) |i| try view.history.append(@intCast(i), &wire);
    try view.mountHistoryBar();
    try std.testing.expect(view.openHistory());
    // The after-layout hook positions the thumb once the rail has a real width.
    _ = cx.render();
    const rect = view.history_track.?.globalRect();
    const rail = view.history_rail.?.globalRect();
    const thumb = view.history_thumb.?;
    try std.testing.expectApproxEqAbs(rect.w, rail.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 6), rail.h, 0.01);
    // The indicator is purely visual: no focus, no handler, no hit behavior.
    try std.testing.expectEqual(ui.hit.HitBehavior.pass_through, thumb.style.hit_behavior().?);
    try std.testing.expect(!thumb.behavior.interaction.focusable);
    try std.testing.expect(thumb.behavior.events.on_event == null);
    const y = rect.y + rect.h / 2;
    cx.handleMouseMove(rect.x, y);
    cx.handleMouseDownEx(rect.x, y, .left, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 0), thumb.style.translate_x, 0.01);
    cx.handleMouseMoveEx(rect.x + rect.w * 0.5, y, .{});
    cx.handleMouseUpEx(rect.x + rect.w * 0.5, y, .left, .{});
    // Travel is the rail width minus the thumb, so both ends stay inside.
    try std.testing.expectApproxEqAbs((rail.w - 16) * 0.5, thumb.style.translate_x, 0.5);
    // The right edge is exclusive for hit testing, so press just inside it.
    cx.handleMouseDownEx(rect.x + rect.w - 1, y, .left, .{});
    cx.handleMouseUpEx(rect.x + rect.w - 1, y, .left, .{});
    try std.testing.expectApproxEqAbs(rail.w - 16, thumb.style.translate_x, 0.5);
    // Hover emphasis scales the indicator; the track still owns the pointer.
    try cx.setTestFrameStep(16);
    cx.handleMouseMove(rect.x + rect.w * 0.5, y);
    try std.testing.expect(view.history_thumb_hovered);
    for (0..40) |_| {
        cx.requestRedraw();
        cx.advanceFrameClock();
        _ = cx.render();
        if (@abs(thumb.style.scale_x() - 1.12) < 0.01) break;
    }
    try std.testing.expect(thumb.style.scale_x() > 1.05);
    try std.testing.expect(thumb.style.scale_y() > 1.05);
    try std.testing.expectEqual(ui.CursorShape.pointer, cx.current_cursor);
    // Leaving the track returns the indicator to rest.
    cx.handleMouseMove(rect.x + rect.w * 0.5, rect.y - 200);
    try std.testing.expect(!view.history_thumb_hovered);
    for (0..40) |_| {
        cx.requestRedraw();
        cx.advanceFrameClock();
        _ = cx.render();
        if (@abs(thumb.style.scale_x() - 1.0) < 0.01) break;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1), thumb.style.scale_x(), 0.02);
}

test "terminal frame redraws unchanged text when inverse colors change" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    var frame: text_frame.Frame = .{ .cursor = .{}, .cols = 8, .rows = 1, .text = "PID USER", .spans = &.{} };
    _ = try view.renderFrame(cx, frame);
    const inverse = [_]text_frame.WireSpan{.{ .start = 0, .end = 8, .color = 0xffffffff, .bg = 0x000000ff, .flags = 1 }};
    frame.spans = &inverse;
    _ = try view.renderFrame(cx, frame);
    const spans = view.row_nodes[0].?.getText().?.spans;
    try std.testing.expect(spans.len > 0);
    try std.testing.expectEqual(ui.Color.WHITE, spans[0].color.?);
    try std.testing.expectEqual(ui.Color.BLACK, spans[0].bg_color.?);
    frame.spans = &.{};
    _ = try view.renderFrame(cx, frame);
    try std.testing.expectEqual(@as(usize, 0), view.row_nodes[0].?.getText().?.spans.len);
}

test "custom command input sizes its text and caret advance with the actual painter" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 450);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    const Painter = struct {
        calls: usize = 0,
        fn measure(raw: *anyopaque, content: []const u8, _: f32, _: u16, _: bool, _: bool, _: u16, _: bool, _: f32, _: ?bool) ?f32 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u8, content, "Wi中😀")) return null;
            self.calls += 1;
            return 71.25;
        }
    };
    var painter: Painter = .{};
    cx.text.font_props_measure_fn = Painter.measure;
    cx.text.font_resolve_ctx = &painter;
    try view.local_editor.adopt(cx.allocator, "Wi中😀");
    view.renderLocalInput();
    try std.testing.expectApproxEqAbs(@as(f32, 71.25), view.local_input_cache.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 71.25), view.localInputAdvance(view.local_editor.text.items[0..view.local_editor.caret]), 0.001);
    try std.testing.expect(painter.calls >= 2);
}

test "SSH worker fallback retains the legacy cursor deadline" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try std.testing.expect(cx.nextWakeDelayNs() == null);
    view.scheduleWorkerFallback();
    const delay = cx.nextWakeDelayNs() orelse return error.MissingLegacyCursorDeadline;
    try std.testing.expect(delay <= 250 * std.time.ns_per_ms);
    try std.testing.expect(delay > 0);
}

test "SSH worker fallback adds no native idle deadline and preserves pending work" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(4, 16);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(transport.service());
    try std.testing.expect(cx.nextWakeDelayNs() == null);
    view.scheduleWorkerFallback();
    try std.testing.expect(cx.nextWakeDelayNs() == null);
    // Existing native pending work must retain its own earlier wakeup.
    cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
    view.scheduleWorkerFallback();
    const delay = cx.nextWakeDelayNs() orelse return error.MissingNativeWorkDeadline;
    try std.testing.expect(delay <= 8 * std.time.ns_per_ms);
}

test "disconnected terminal frame errors log once and resume after recovery" {
    const Runtime = @import("../host/runtime_service.zig").Runtime;
    const Callbacks = struct {
        fn reconnect(_: *anyopaque) ?@import("../vt/reconnect.zig").Control.Snapshot {
            return null;
        }
        fn publication(_: *anyopaque, _: SessionHandle) !?@import("../host/runtime_service.zig").NotificationPublication {
            return null;
        }
    };
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    applog.init(.{ .dir = directory, .keep_days = 0, .min_level = .warn }, std.testing.io);
    defer applog.shutdown();
    var transport: @import("terminal_surface_tests.zig").FakeTransport = undefined;
    try transport.init(4, 16);
    defer transport.deinit();
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    var view = try TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    var table: Runtime.VTable = undefined;
    table.reconnectSnapshot = Callbacks.reconnect;
    table.notificationPublication = Callbacks.publication;
    var runtime: Runtime = .{ .context = &transport, .vtable = &table };
    var seen: u64 = 0;
    var scratch: [1]u8 = undefined;
    var hook: TerminalViewNode.FrameHook = .{ .view = &view, .cx = cx, .worker = &runtime, .thread = &runtime, .status = undefined, .seen_generation = &seen, .scratch = &scratch };
    view.frame_hook = &hook;
    defer view.frame_hook = null;
    for ([_]anyerror{ error.StaleOwner, error.SessionNotWritable }) |failure| {
        transport.snapshot_error = failure;
        for (0..1000) |_| try std.testing.expect(!hook.consume());
    }
    transport.snapshot_error = null;
    _ = hook.consume();
    try std.testing.expect(hook.last_frame_error == null);
    try std.testing.expect(view.terminal_surface.?.snapshot != null);
    transport.snapshot_error = error.StaleOwner;
    view.terminal_surface.?.force_snapshot = true;
    try std.testing.expect(!hook.consume());
    try std.testing.expectEqual(applog.FlushResult.complete, applog.flush(1000));
    applog.shutdown();
    try std.testing.expectEqual(applog.CloseReceipt.released, applog.shutdownStep());
    var iterator = tmp.dir.iterate();
    const log = (try iterator.next(std.testing.io)).?;
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, log.name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "frame consume failed:"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "StaleOwner"));
}

test "terminal async search keyboard entry consumes older coherent results and cancels pending work" {
    const fixture = @import("terminal_surface_tests.zig");
    const work = @import("../vt/search_task.zig");
    const before = work.live_count.load(.acquire);
    var transport: fixture.FakeTransport = undefined;
    try transport.init(4, 30);
    defer transport.deinit();
    transport.async_search = true;
    try transport.controller.feedOutput(fixture.owner, 1, "old needle\r\nsecond", 100);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 180);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(transport.service());
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, false);
    try view.search.setQuery("needle");
    view.focus();
    _ = TerminalViewNode.onWorkerKeyDown(.f, .{ .ctrl = true, .super = true }, &view);
    try std.testing.expect(view.search_open);
    try std.testing.expect(view.service_search_task != null);
    for (0..8) |_| _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expectEqual(@as(u64, 1), view.service_search_background_scans);
    try std.testing.expectEqual(@as(u64, 0), view.service_search_synchronous_scans);
    try transport.completeSearch();
    try transport.controller.feedOutput(fixture.owner, 2, "\r\nlate output", 200);
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expectEqual(@as(usize, 1), view.search.matches.items.len);
    try std.testing.expect(view.service_search_task == null);
    try std.testing.expect(std.mem.indexOf(u8, view.service_search.?.document.text, "late output") == null);
    try std.testing.expect(view.service_search.?.document.source_version < view.terminal_surface.?.snapshot.?.projection.version);
    view.clearServiceSearch();
    view.openSearch();
    const cancelled = transport.search_job.?;
    view.closeSearch();
    try std.testing.expect(cancelled.cancelled.load(.acquire));
    try std.testing.expect(view.service_search_task == null);
    try std.testing.expectEqual(@as(u64, 1), view.service_search_cancelled);
    try transport.completeSearch();
    try std.testing.expectEqual(before, work.live_count.load(.acquire));
}

test "terminal async search retains composite application records without synchronous VT scans" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(5, 45);
    defer transport.deinit();
    transport.async_search = true;
    try transport.controller.feedOutput(fixture.owner, 1, "native needle\r\nprompt%", 100);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 220);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(transport.service());
    const surface = view.terminal_surface.?;
    const record = try surface.composite.begin("@help", 1000);
    try surface.composite.finish(fixture.owner, record, .success, "application needle");
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, false);
    try view.search.setQuery("needle");
    view.focus();
    _ = TerminalViewNode.onWorkerKeyDown(.f, .{ .ctrl = true, .super = true }, &view);
    try std.testing.expect(transport.search_job != null);
    try transport.completeSearch();
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expectEqual(@as(u64, 0), surface.composite.synchronous_scans);
    try std.testing.expectEqual(@as(u64, 0), view.service_search_synchronous_scans);
    try std.testing.expectEqual(@as(usize, 2), view.search.matches.items.len);
    try std.testing.expect(std.mem.indexOf(u8, view.service_search.?.document.text, "application needle") != null);
    const hit = view.search.matches.items[1];
    const point = view.service_search.?.document.point(hit.start).?;
    const anchor = try surface.service.createAnchor(point);
    defer surface.service.releaseAnchor(anchor) catch {};
    const resolved = (try surface.service.resolveAnchor(anchor)).?;
    try std.testing.expectEqual(point.row, resolved.row);
    try std.testing.expectEqual(point.source_version, resolved.source_version);
}

test "terminal async search composite progresses when output outruns every bounded tail" {
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(5, 45);
    defer transport.deinit();
    transport.async_search = true;
    try transport.vt.setScrollbackLimit(5000);
    try transport.controller.feedOutput(fixture.owner, 1, "native needle\r\nprompt%", 100);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 220);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(transport.service());
    const surface = view.terminal_surface.?;
    const doc = &surface.composite;
    const record = try doc.begin("@help", 1000);
    try doc.finish(fixture.owner, record, .success, "application needle");
    _ = cx.render();
    _ = try view.refreshTerminalService(fixture.owner, false);
    try transport.completeSearch();
    const captured_version = transport.vt.publishedVersion();
    var burst: std.ArrayList(u8) = .empty;
    defer burst.deinit(std.testing.allocator);
    for (0..80) |_| try burst.appendSlice(std.testing.allocator, "\r\nnew output exceeding tail");
    try transport.controller.feedOutput(fixture.owner, 2, burst.items, 200);
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(doc.source_complete);
    try std.testing.expectEqual(captured_version, doc.source_cache.?.source_version);
    try std.testing.expect(std.mem.indexOf(u8, doc.cached.?.text, "application needle") != null);
    try std.testing.expect(doc.source_retry_at_ns != null);
    try std.testing.expect(transport.search_job == null);
    try std.testing.expect(cx.nextWakeDelayNs() != null);
    doc.source_retry_at_ns = 0;
    transport.busy = true;
    cx.next_redraw_scheduled_at = null;
    cx.next_redraw_delay_ns = null;
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(cx.nextWakeDelayNs().? > std.time.ns_per_ms);
    transport.busy = false;
    doc.source_retry_at_ns = doc.full_capture_eligible_at_ns;
    try view.search.setQuery("needle");
    view.openSearch();
    try std.testing.expectEqual(@as(usize, 2), view.search.matches.items.len);
    const revision = doc.revision;
    for (3..11) |sequence| {
        try transport.controller.feedOutput(fixture.owner, sequence, burst.items, @intCast(sequence * 100));
        _ = try view.refreshTerminalService(fixture.owner, false);
    }
    try std.testing.expectEqual(@as(u64, 1), doc.background_scans);
    try std.testing.expectEqual(revision, doc.revision);
    try std.testing.expect(doc.source_complete);
    // Advance the capture budget without sleeping in the test. A completion
    // again overtaken by output still replaces the ready cache and progresses.
    doc.full_capture_eligible_at_ns = 0;
    doc.source_retry_at_ns = 0;
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(transport.search_job != null);
    try transport.completeSearch();
    try transport.controller.feedOutput(fixture.owner, 11, burst.items, 1100);
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(doc.source_complete);
    try std.testing.expect(doc.source_cache.?.source_version > captured_version);
    try std.testing.expect(std.mem.indexOf(u8, doc.cached.?.text, "application needle") != null);
    try std.testing.expectEqual(@as(u64, 2), doc.background_scans);
    try std.testing.expectEqual(@as(u64, 0), doc.synchronous_scans);
    try std.testing.expectEqual(@as(u64, 0), view.service_search_synchronous_scans);
    const hit = view.service_search.?.document.point(view.search.matches.items[1].start).?;
    // Cached composite coordinates can be old; native-anchor creation must
    // either validate their version or reject them, never target a new row.
    if (surface.service.createAnchor(hit)) |anchor| {
        defer surface.service.releaseAnchor(anchor) catch {};
        const position = (try surface.service.resolveAnchor(anchor)).?;
        try std.testing.expectEqual(hit.row, position.row);
        try std.testing.expectEqual(hit.source_version, position.source_version);
    } else |err| try std.testing.expectEqual(error.StaleProjection, err);
}

test "history archive Escape closes search but never exits the read-only document" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var wire: [text_frame.header_bytes + 4]u8 = undefined;
    text_frame.encodeHeader(wire[0..text_frame.header_bytes], .{}, 80, 1, 0, 4);
    @memcpy(wire[text_frame.header_bytes..], "test");
    try view.history.append(1, &wire);
    view.bindArchived();
    try view.mountHistoryBar();
    try std.testing.expect(view.openHistory());
    view.focus();
    _ = TerminalViewNode.onWorkerKeyDown(.escape, .{}, &view);
    try std.testing.expect(view.history.selected != null);
    try std.testing.expect(view.history_bar.?.style.display == .flex);
    view.search_open = true;
    _ = TerminalViewNode.onWorkerKeyDown(.escape, .{}, &view);
    try std.testing.expect(!view.search_open);
    try std.testing.expect(view.history.selected != null);
    view.closeHistory();
    try std.testing.expect(view.history.selected != null);
}

test "history active reading freezes the retained range while live output keeps recording" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 180);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    const text = "frozen-before";
    var wire: [text_frame.header_bytes + text.len]u8 = undefined;
    text_frame.encodeHeader(wire[0..text_frame.header_bytes], .{}, 80, 1, 0, text.len);
    @memcpy(wire[text_frame.header_bytes..], text);
    try view.history.append(10, &wire);
    try std.testing.expect(view.openHistory());
    const frozen_count = view.history_reading.?.anchors.items.len;
    @memcpy(wire[text_frame.header_bytes..], "live-after---");
    try view.recordingHistory().append(20, &wire);
    view.history_reading.?.seek(1);
    try view.renderHistoryReading();
    try std.testing.expectEqual(frozen_count, view.history_reading.?.anchors.items.len);
    try std.testing.expectEqual(@as(usize, 1), view.history.frames.items.len);
    try std.testing.expectEqualStrings(text, text_frame.decode(view.history.current().?.wire).?.text);
    view.closeHistory();
    try std.testing.expect(view.history_live == null and view.history_reading == null);
    try std.testing.expectEqualStrings("live-after---", text_frame.decode(view.history.latest().?.wire).?.text);
    try std.testing.expect(view.openHistory());
    try std.testing.expectEqual(@as(usize, 2), view.history.frames.items.len);
}

test "history replay paints a viewport across blank and structured frame witnesses" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 700);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var adapter = try @import("../vt/ghostty_adapter.zig").Adapter.init(a, 24, 80);
    defer adapter.destroy();
    var initial = try adapter.copyProjection(a);
    defer initial.deinit(a);
    try view.history.appendProjection(10, &initial);
    var source: @import("terminal_document_source.zig").Source = .{ .adapter = &adapter, .owner = .{ .session_id = @fromBackingInt(5) } };
    var document = @import("terminal_document.zig").Document.init(a, source.service(), source.owner);
    defer document.deinit();
    const id = try document.begin("@dots", 20);
    try document.finish(source.owner, id, .success, @import("donation_qr.zig").hint);
    var latest = try document.service().snapshot(a);
    defer latest.deinit(a);
    try view.history.appendProjection(20, &latest.projection);
    const captured = try document.service().searchSnapshot(a);
    view.history.attachSearch(captured.document);
    cx.layout();
    try std.testing.expect(view.openHistory());
    // The viewport begins in the older blank frame and continues into the
    // later application record. Painting only the first witness was blank.
    try std.testing.expect(view.history.current().?.search == null);
    var saw_hint = false;
    var qr_slices: usize = 0;
    for (view.row_texts[0..view.frame_rows]) |text| if (std.mem.indexOf(u8, text, @import("donation_qr.zig").hint) != null) {
        saw_hint = true;
    };
    for (view.record_qrs[0..view.frame_rows]) |qr| if (qr.root != null) {
        qr_slices += 1;
    };
    try std.testing.expect(saw_hint);
    try std.testing.expectEqual(@as(usize, 10), qr_slices);
    view.openSearch();
    try view.search.setQuery("@dots");
    view.locateSearch();
    var row: ?usize = null;
    for (view.row_texts[0..view.frame_rows], 0..) |text, index| if (std.mem.indexOf(u8, text, "@dots")) |_| {
        row = index;
        break;
    };
    const index = row orelse return error.MissingHistorySearchResult;
    const text = view.row_texts[index];
    const col: u16 = @intCast(std.mem.indexOf(u8, text, "@dots").?);
    const copied = try view.copyHistorySelection(.{ .start_row = index, .end_row = index, .start_col = col, .end_col = col + 4 }, a);
    defer a.free(copied);
    try std.testing.expectEqualStrings("@dots", copied);
    try std.testing.expect(view.search_marks.items.len > 0);
    cx.layout();
    const mark = view.search_marks.items[0];
    try std.testing.expectApproxEqAbs(view.row_nodes[index].?.globalRect().y, mark.globalRect().y, 0.01);
    const label = mark.children.items[0].getText().?;
    try std.testing.expectEqual(view.terminal_font_family_id, label.font_family);
    try std.testing.expectEqual(view.cell_width, label.monospace_char_width);
}

test "history timestamp preference repaints retained output without changing recorded time or position" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var adapter = try @import("../vt/ghostty_adapter.zig").Adapter.init(a, 4, 40);
    defer adapter.destroy();
    const Clock = struct {
        fn now() i64 {
            return 1793872800000;
        }
    };
    adapter.wall_clock_ms = Clock.now;
    _ = try adapter.feed("recorded output\r\n");
    var projection = try adapter.copyProjection(a);
    defer projection.deinit(a);
    try view.history.appendProjection(0, &projection);
    view.history.attachSearch(try adapter.searchSnapshot(a));
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    const position = view.history_reading.?.position;
    const without_gutter = view.row_nodes[0].?.globalRect().x;
    try std.testing.expect(view.timestamp_nodes[0] == null);
    view.setTimestampGutter(true);
    cx.layout();
    try std.testing.expect(view.timestamp_nodes[0].?.style.display == .flex);
    try std.testing.expectEqual(@as(?i64, Clock.now()), view.row_timestamps[0]);
    try std.testing.expect(view.row_nodes[0].?.globalRect().x > without_gutter);
    try std.testing.expectEqual(position, view.history_reading.?.position);
    view.setTimestampGutter(false);
    cx.layout();
    try std.testing.expect(view.timestamp_nodes[0].?.style.display == .none);
    try std.testing.expectEqual(without_gutter, view.row_nodes[0].?.globalRect().x);
    try std.testing.expectEqual(position, view.history_reading.?.position);
    try std.testing.expectEqual(@as(?i64, Clock.now()), view.row_timestamps[0]);
}

test "history log waits for the current snapshot without duplicating its record" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 700);
    var adapter = try @import("../vt/ghostty_adapter.zig").Adapter.init(a, 24, 80);
    defer adapter.destroy();
    const Source = @import("terminal_document_source.zig").Source;
    const Fixture = struct {
        source: Source,
        calls: usize = 0,
        fatal: bool = false,
        fn snapshot(raw: *anyopaque, binding: @import("../host/session_host.zig").ServiceHandle, allocator: std.mem.Allocator) !terminal_service.TerminalSnapshot {
            const source: *Source = @ptrCast(@alignCast(raw));
            const self: *@This() = @fieldParentPtr("source", source);
            self.calls += 1;
            if (self.calls == 2) return error.WorkerBusy;
            if (self.fatal and self.calls > 2) return error.StaleOwner;
            const original = source.service();
            return original.vtable.snapshot(raw, binding, allocator);
        }
    };
    var fixture: Fixture = .{ .source = .{ .adapter = &adapter, .owner = .{ .session_id = @fromBackingInt(5) } } };
    var service = fixture.source.service();
    var vtable = service.vtable.*;
    vtable.snapshot = Fixture.snapshot;
    service.vtable = &vtable;
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(service);
    var initial = try adapter.copyProjection(a);
    defer initial.deinit(a);
    try view.history.appendProjection(10, &initial);
    try view.local_editor.adopt(a, "@log");
    view.executeLocalCommandChecked();
    try std.testing.expect(view.command_record_retry);
    try std.testing.expect(view.local_editor.active);
    try std.testing.expect(view.history.selected == null);
    const surface = view.terminal_surface.?;
    try std.testing.expectEqual(@as(usize, 1), surface.composite.records.items.len);
    const id = view.active_command_record;
    view.executeLocalCommandChecked();
    try std.testing.expect(!view.command_record_retry);
    try std.testing.expect(!view.local_editor.active);
    try std.testing.expect(view.history.selected != null);
    try std.testing.expectEqual(@as(usize, 1), surface.composite.records.items.len);
    try std.testing.expectEqual(id, view.active_command_record);
    view.closeHistory();
    fixture.calls = 0;
    fixture.fatal = true;
    try view.local_editor.adopt(a, "@log");
    view.executeLocalCommandChecked();
    try std.testing.expect(view.command_record_retry);
    view.executeLocalCommandChecked();
    try std.testing.expect(!view.command_record_retry);
    try std.testing.expect(!view.local_editor.active);
    try std.testing.expect(view.history.selected == null);
}

test "builtin @log command transitions from open pending to exited success on closeHistory" {
    const a = std.testing.allocator;
    const Adapter = @import("../vt/ghostty_adapter.zig").Adapter;
    const Source = @import("terminal_document_source.zig").Source;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    var adapter = try Adapter.init(a, 6, 40);
    defer adapter.destroy();
    _ = try adapter.feed("prompt% ");
    var source: Source = .{ .adapter = &adapter, .owner = .{ .session_id = @fromBackingInt(18) } };
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.bindTerminalService(source.service());
    var initial = try adapter.copyProjection(a);
    defer initial.deinit(a);
    try view.history.appendProjection(10, &initial);
    try view.local_editor.adopt(a, "@log");
    view.executeLocalCommandChecked();
    const surface = view.terminal_surface.?;
    try std.testing.expect(view.history.selected != null);
    try std.testing.expectEqual(@as(usize, 1), surface.composite.records.items.len);
    try std.testing.expectEqual(@import("terminal_document.zig").State.pending, surface.composite.records.items[0].state);
    try std.testing.expectEqualStrings("已打开会话历史", surface.composite.records.items[0].output);
    view.closeHistory();
    try std.testing.expect(view.history.selected == null);
    try std.testing.expect(view.history_command_record == null);
    try std.testing.expectEqual(@import("terminal_document.zig").State.success, surface.composite.records.items[0].state);
    try std.testing.expectEqualStrings("已退出会话历史", surface.composite.records.items[0].output);
}

test "history track Escape exits active reading and preserves an archive document" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 160);
    const parent = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    cx.root = parent;
    const slot = try ui.box(cx, .{ .width = .fill(), .direction = .column, .flex_shrink = 0 }, .{});
    try parent.appendChild(a, slot);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    try parent.appendChild(a, view.root);
    try view.setHistoryHost(slot);
    try view.mountHistoryBar();
    const text = "recorded";
    var wire: [text_frame.header_bytes + text.len]u8 = undefined;
    text_frame.encodeHeader(wire[0..text_frame.header_bytes], .{}, 80, 1, 0, text.len);
    @memcpy(wire[text_frame.header_bytes..], text);
    try view.history.append(0, &wire);
    try view.history.append(1, &wire);
    try std.testing.expect(view.openHistory());
    cx.layout();
    cx.setFocus(view.history_track.?);
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(view.history.selected == null);
    try std.testing.expect(view.history_bar.?.style.display == .none);
    view.bindArchived();
    try std.testing.expect(view.openHistory());
    cx.layout();
    cx.setFocus(view.history_track.?);
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(view.history.selected != null);
    try std.testing.expect(view.history_bar.?.style.display == .flex);
}

test "terminal command annotations preserve grid copy hover wrapped rows and display setting" {
    const a = std.testing.allocator;
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(9, 28);
    defer transport.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(700, 400);
    var view = try @import("terminal_view.zig").TerminalViewNode.mount(cx);
    cx.root = view.root;
    defer view.releaseBuffers(cx);
    try view.bindTerminalService(transport.service());
    const command = "printf abcdefghijklmnopqrstuvwxyz0123456789";
    const id: @import("../host/identity.zig").ExecutionId = .{ .bytes = @splat(71) };
    try transport.vt.registerAiSubmission(id, command);
    try transport.controller.feedOutput(fixture.owner, 1, "\x1b]133;A\x07$ \x1b]133;B\x07" ++ command ++ "\r\n\x1b]133;C\x07OUTPUT\r\n\x1b]133;D;7\x07\x1b]133;A\x07$ \x1b]133;B\x07", 100);
    cx.layout();
    _ = try view.refreshTerminalService(fixture.owner, false);
    cx.layout();
    const surface = view.terminal_surface.?;
    const value = surface.snapshot.?.projection.commands[0];
    try std.testing.expect(value.ai_execution_id.?.eql(id));
    try std.testing.expectEqual(@as(?i32, 7), value.exit_code);
    try std.testing.expectEqual(@as(u16, 28), surface.snapshot.?.projection.cols);
    const row_index = value.screen_row.? - surface.snapshot.?.projection.scrollback.viewport_offset;
    const row = &surface.rows.items[row_index];
    try std.testing.expect(row.command_info != null);
    try std.testing.expectEqual(app_theme.current().surface_2.withAlpha(255), row.command_info.?.getBackground());
    try std.testing.expectEqualStrings("AI", row.command_ai.?.getText().?.content);
    try std.testing.expectEqualStrings("CommandAiTag", row.command_ai.?.meta.ownership.meta.component_name.?);
    try std.testing.expect(row.command_ai.?.style.height.px <= surface.options.row_height);
    // A theme application preserves the single metadata tag and plain AI label.
    cx.setTheme(&ui.theme.light);
    _ = cx.render();
    try std.testing.expectEqual(@as(f32, 0), row.command_ai.?.style.padding.left);
    try std.testing.expectEqual(@as(f32, 0), row.command_ai.?.style.padding.right);
    try std.testing.expectEqual(ui.Color.TRANSPARENT, row.command_ai.?.getBackground());
    try std.testing.expectEqual(app_theme.current().surface_2.withAlpha(255), row.command_info.?.getBackground());
    try std.testing.expectEqualStrings("EXIT 7", row.command_code.?.getText().?.content);
    try std.testing.expect(std.mem.indexOf(u8, surface.document.items, "AI") == null);
    try std.testing.expect(std.mem.indexOf(u8, surface.document.items, "×") == null);
    const wrapped = value.screen_row.? + 1;
    try std.testing.expect(@import("command_annotations.zig").coversRow(value, wrapped));
    const rect = surface.viewport.globalRect();
    cx.mouse_x = rect.x + 5;
    cx.mouse_y = rect.y + (surface.rows.items[wrapped].root.globalRect().y - rect.y) + 2;
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(row.command_info.?.style.display == .none);
    cx.mouse_x = -1;
    cx.mouse_y = -1;
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(row.command_info.?.style.display == .flex);
    view.setCommandInfoVisible(false);
    _ = try view.refreshTerminalService(fixture.owner, false);
    try std.testing.expect(row.command_info.?.style.display == .none);
    cx.needs_redraw = false;
    view.setCommandInfoVisible(false);
    try std.testing.expect(!cx.needs_redraw);
    try std.testing.expectEqual(@as(usize, 1), view.commandHistory().len);
    const before = transport.written.items.len;
    try std.testing.expect(view.locateCommand(value.id));
    try std.testing.expectEqual(before, transport.written.items.len);
    try transport.controller.feedOutput(fixture.owner, 2, "\x1b[?1049hALT", 110);
    _ = try view.refreshTerminalService(fixture.owner, false);
    for (surface.rows.items) |next| {
        if (next.command_info) |node| try std.testing.expect(node.style.display == .none);
    }
}

test "terminal command history keeps executions distinct and virtualizes complete recorded list" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 600);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const workspace_mod = @import("workspace.zig");
    var workspace: workspace_mod.Workspace = undefined;
    workspace.tabs = .empty;
    defer workspace.tabs.deinit(a);
    workspace.active_tab = 0;
    var tab: workspace_mod.SessionTab = undefined;
    tab.id = 1;
    tab.archived = false;
    tab.terminal = try TerminalViewNode.mount(cx);
    defer tab.terminal.?.releaseBuffers(cx);
    tab.root = tab.terminal.?.root;
    tab.setTitle("test zsh");
    try root.appendChild(a, tab.root);
    try workspace.tabs.append(a, &tab);
    for (0..520) |index| try tab.terminal.?.history.recordCommand(.{ .id = index + 1, .command = "true", .start_ms = @intCast(1000 + index), .elapsed_ms = 12, .exit_code = 0, .state = .succeeded }, 0);
    const ssh_bar = try ui.box(cx, .{}, .{});
    const local_bar = try ui.box(cx, .{}, .{});
    try root.appendChild(a, ssh_bar);
    try root.appendChild(a, local_bar);
    const popup = try @import("command_history_view.zig").View.mount(cx, scope, &workspace, root, ssh_bar, local_bar);
    popup.show(true);
    for (0..5) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(usize, 520), popup.visible_count);
    try std.testing.expectEqual(@as(usize, 520), popup.virtual.item_count);
    try std.testing.expect(popup.rows.items.len < 100);
    try std.testing.expectEqual(@as(u64, 520), popup.records.items[0].id);
    try std.testing.expectEqual(@as(u64, 1), popup.records.items[519].id);
    popup.toggle();
    try std.testing.expect(popup.mode == .closed);
    popup.toggle();
    try std.testing.expect(popup.mode == .pinned);
    cx.mouse_x = -100;
    cx.mouse_y = -100;
    for (0..3) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expect(popup.mode == .pinned);
}

test "command history popover does not poll while idle or running and refreshes on new command or reopen" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(920, 640);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;
    var config: @import("../config/config.zig").Config = .{};
    const workspace_mod = @import("workspace.zig");
    var workspace: workspace_mod.Workspace = undefined;
    workspace.app_config = &config;
    workspace.tabs = .empty;
    defer workspace.tabs.deinit(a);
    workspace.active_tab = 0;
    var tab: workspace_mod.SessionTab = undefined;
    tab.id = 1;
    tab.archived = false;
    tab.terminal = try TerminalViewNode.mount(cx);
    defer tab.terminal.?.releaseBuffers(cx);
    tab.root = tab.terminal.?.root;
    tab.setTitle("test zsh");
    try root.appendChild(a, tab.root);
    try workspace.tabs.append(a, &tab);
    try tab.terminal.?.history.recordCommand(.{ .id = 1, .command = "sleep 10", .start_ms = 1000, .state = .running }, 0);
    const ssh_bar = try ui.box(cx, .{}, .{});
    const local_bar = try ui.box(cx, .{}, .{});
    try root.appendChild(a, ssh_bar);
    try root.appendChild(a, local_bar);
    const popup = try @import("command_history_view.zig").View.mount(cx, scope, &workspace, root, ssh_bar, local_bar);

    popup.show(true);
    for (0..3) |_| {
        cx.next_redraw_delay_ns = null;
        cx.next_redraw_scheduled_at = null;
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(usize, 1), popup.visible_count);
    try std.testing.expectEqual(@as(u64, 1), popup.records.items[0].id);
    try std.testing.expectEqual(@as(?u64, null), cx.next_redraw_delay_ns);

    try tab.terminal.?.history.recordCommand(.{ .id = 2, .command = "echo ok", .start_ms = 2000, .elapsed_ms = 5, .exit_code = 0, .state = .succeeded }, 0);
    cx.next_redraw_delay_ns = null;
    cx.next_redraw_scheduled_at = null;
    cx.requestRedraw();
    cx.advanceFrameClock();
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqual(@as(usize, 2), popup.visible_count);
    try std.testing.expectEqual(@as(u64, 2), popup.records.items[0].id);
    try std.testing.expectEqual(@as(?u64, null), cx.next_redraw_delay_ns);

    popup.show(false);
    try std.testing.expect(popup.mode == .closed);
    popup.show(true);
    try std.testing.expect(popup.force_refresh);
    cx.next_redraw_delay_ns = null;
    cx.next_redraw_scheduled_at = null;
    cx.advanceFrameClock();
    cx.layout();
    _ = cx.render();
    try std.testing.expect(!popup.force_refresh);
    try std.testing.expectEqual(@as(usize, 2), popup.visible_count);
    try std.testing.expectEqual(@as(?u64, null), cx.next_redraw_delay_ns);
}

test "terminal command archive restores first row annotations and locates its real recorded output" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(700, 400);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    const ai_id: @import("../host/identity.zig").ExecutionId = .{ .bytes = @splat(3) };
    const cast = "{\"version\":2,\"width\":40,\"height\":4}\n[0,\"o\",\"\\u001b]133;A\\u0007$ \\u001b]133;B\\u0007false\\r\\n\\u001b]133;C\\u0007\\u001b]133;D;1\\u0007$ \"]\n";
    const metadata: @import("../vt/recording_manifest.zig").Manifest = .{
        .archive_key = "11111111111111111111111111111111",
        .recording_id = "22222222222222222222222222222222",
        .source_kind = .local,
        .started_ms = 100,
        .recording = .{ .generations = &.{.{ .recording_generation = 1, .session_id = 1, .session_generation = 1, .initial_cols = 40, .initial_rows = 4, .receive_time_origin = 0, .event_sequence_start = 1 }} },
        .events = &.{.{ .sequence = 1, .raw_offset = 0, .raw_length = 1, .cast_line = 1, .kind = .output }},
        .command_history = &.{.{ .recording_generation = 1, .value = .{ .id = 1, .command = "false", .start_ms = 100, .end_ms = 112, .elapsed_ms = 12, .exit_code = 1, .state = .failed, .ai_execution_id = ai_id } }},
    };
    view.history.deinit();
    view.history = try @import("history_cast.zig").loadWithManifest(a, cast, null, .{}, metadata);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    try view.renderHistoryReading();
    try std.testing.expectEqual(@as(usize, 1), view.commandHistory().len);
    try std.testing.expect(view.commandLocationAvailable(1));
    try std.testing.expect(view.locateCommand(1));
    var seen = false;
    for (view.history_command_info) |maybe| if (maybe) |node| {
        try std.testing.expectEqual(app_theme.current().surface_2.withAlpha(255), node.getBackground());
        const tag = node.children.items[0];
        if (tag.style.display == .none) continue;
        try std.testing.expectEqualStrings("CommandAiTag", tag.meta.ownership.meta.component_name.?);
        try std.testing.expectEqualStrings("AI", tag.getText().?.content);
        const content = node.children.items[1].getText().?.content;
        try std.testing.expect(std.mem.indexOf(u8, content, "1") != null);
        try std.testing.expect(std.mem.indexOf(u8, content, "12 ms") != null);
        seen = true;
    };
    try std.testing.expect(seen);
    view.setCommandInfoVisible(false);
    for (view.history_command_info) |maybe| if (maybe) |node| try std.testing.expect(node.style.display == .none);
}

test "builtin editor shares shell editing keys and completes each parameter domain without PTY writes" {
    const a = std.testing.allocator;
    var fixture: ClipboardTestWorker = .{};
    try fixture.init();
    defer fixture.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    view.bindWorker(fixture.presentation());
    cx.root = view.root;
    var transport: @import("terminal_surface_tests.zig").FakeTransport = undefined;
    try transport.init(4, 80);
    defer transport.deinit();
    try view.bindTerminalService(transport.service());
    cx.setFocus(view.root);
    _ = cx.render();
    for ([_][]const u8{ "@dl", "@up", "@ai", "@new", "@grp", "@theme", "@shell", "@history" }) |name| {
        const draft = try std.fmt.allocPrint(a, "{s} 中文 tail", .{name});
        defer a.free(draft);
        try view.local_editor.adopt(a, draft);
        cx.handleKeyDown(.w, .{ .ctrl = true });
        const expected = try std.fmt.allocPrint(a, "{s} 中文 ", .{name});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, view.local_editor.text.items);
        cx.handleKeyDown(.a, .{ .ctrl = true });
        try std.testing.expectEqual(@as(usize, 0), view.local_editor.caret);
        cx.handleKeyDown(.e, .{ .ctrl = true });
        try std.testing.expectEqual(view.local_editor.text.items.len, view.local_editor.caret);
        cx.handleKeyDown(.w, .{ .ctrl = true });
        cx.handleKeyDown(.a, .{ .ctrl = true });
        cx.handleKeyDown(.f, .{ .ctrl = true });
        cx.handleKeyDown(.k, .{ .ctrl = true });
        try std.testing.expectEqualStrings("@", view.local_editor.text.items);
    }
    for ([_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "@history o", .expected = "@history o" },
        .{ .input = "@shell a", .expected = "@shell attach" },
        .{ .input = "@ts of", .expected = "@ts off" },
    }) |item| {
        try view.local_editor.adopt(a, item.input);
        cx.handleKeyDown(.tab, .{});
        if (std.mem.eql(u8, item.input, "@history o")) {
            try std.testing.expectEqualStrings("@history on", view.local_editor.text.items);
            cx.handleKeyDown(.tab, .{});
            try std.testing.expectEqualStrings("@history off", view.local_editor.text.items);
        } else try std.testing.expectEqualStrings(item.expected, view.local_editor.text.items);
    }
    try std.testing.expectEqualStrings("", transport.written.items);
}

test "palette panel scroll capture forwards header wheel events to scrollable rows" {
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    _ = cx.render();
    view.updateMetrics();
    view.openCommandPalette();
    for (0..4) |_| {
        cx.advanceFrameClock();
        _ = cx.render();
    }
    try std.testing.expect(view.palette_scroll.state.maxScrollY() > 0);
    const header = view.palette_panel.children.items[0].globalRect();
    cx.handleScroll(.{ .x = header.x + 12, .y = header.y + header.h * 0.5, .dx = 0, .dy = -68 });
    try std.testing.expect(view.palette_scroll.state.scroll_y > 0);
}

test "@new shows secondary host and local terminal candidates, filters, and executes clicked choice" {
    const a = std.testing.allocator;
    const fixture = @import("terminal_surface_tests.zig");
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(800, 400);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 80);
    defer transport.deinit();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    var worker_fixture: ClipboardTestWorker = .{};
    try worker_fixture.init();
    defer worker_fixture.deinit();
    view.bindWorker(worker_fixture.presentation());
    cx.root = view.root;
    try view.attachSearch(scope);
    try view.bindTerminalService(transport.service());
    _ = try view.refreshTerminalService(fixture.owner, false);
    const Capture = struct {
        buf: [128]u8 = @splat(0),
        len: usize = 0,
        executed: bool = false,
        fn last(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
        fn candidates(_: ?*anyopaque, cmd: []const u8, alloc: std.mem.Allocator) ![]const []const u8 {
            if (std.mem.eql(u8, cmd, "@new")) {
                return alloc.dupe([]const u8, &.{ "本地终端", "prod-db", "staging web", "--pick" });
            }
            return &.{};
        }
        fn onCommand(raw: ?*anyopaque, cmd: []const u8, executed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const n = @min(cmd.len, self.buf.len);
            @memcpy(self.buf[0..n], cmd[0..n]);
            self.len = n;
            self.executed = executed;
        }
    };
    var cap: Capture = .{};
    view.palette_observer = .{ .context = &cap, .on_command = Capture.onCommand, .parameter_candidates = Capture.candidates };
    cx.setFocus(view.root);
    _ = cx.render();
    view.updateMetrics();

    // Adopting @new opens the secondary candidate list including 本地终端 and saved hosts.
    try view.local_editor.adopt(a, "@new");
    view.renderLocalInput();
    for (0..4) |_| {
        cx.advanceFrameClock();
        _ = cx.render();
    }
    try std.testing.expect(view.parameter_panel != null);
    try std.testing.expectEqual(@as(usize, 4), view.parameter_items.items.len);
    try std.testing.expectEqualStrings("本地终端", view.parameter_items.items[0]);

    // Arrow down steps candidates without collapsing the remaining options.
    cx.handleKeyDown(.down, .{});
    _ = cx.render();
    try std.testing.expectEqualStrings("@new 本地终端", view.local_editor.text.items);
    cx.handleKeyDown(.down, .{});
    cx.handleKeyDown(.down, .{});
    _ = cx.render();
    try std.testing.expectEqualStrings("@new \"staging web\"", view.local_editor.text.items);

    // Manual filter narrows to 本地终端 when typing "local" or host substring.
    try view.local_editor.adopt(a, "@new local");
    view.parameter_browsing = false;
    view.renderLocalInput();
    for (0..4) |_| {
        cx.advanceFrameClock();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(usize, 1), view.parameter_items.items.len);
    try std.testing.expectEqualStrings("本地终端", view.parameter_items.items[0]);

    // Clicking the candidate executes @new 本地终端.
    const row = view.parameter_rows.items[0];
    const rect = row.globalRect();
    cx.handleMouseDownEx(rect.x + rect.w * 0.5, rect.y + rect.h * 0.5, .left, .{});
    cx.handleMouseUpEx(rect.x + rect.w * 0.5, rect.y + rect.h * 0.5, .left, .{});
    try std.testing.expect(cap.executed);
    try std.testing.expectEqualStrings("@new 本地终端", cap.last());
}

test "history replay builtin record card aligns inline padding and paints status icon only on first result row" {
    const a = std.testing.allocator;
    const geom = @import("terminal_record_geometry.zig");
    for ([_]bool{ false, true }) |timestamps| {
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setViewport(920, 480);
        var view = try TerminalViewNode.mount(cx);
        defer view.releaseBuffers(cx);
        cx.root = view.root;
        view.setTimestampGutter(timestamps);
        var adapter = try @import("../vt/ghostty_adapter.zig").Adapter.init(a, 12, 80);
        defer adapter.destroy();
        var source: @import("terminal_document_source.zig").Source = .{ .adapter = &adapter, .owner = .{ .session_id = @fromBackingInt(11) } };
        var document = @import("terminal_document.zig").Document.init(a, source.service(), source.owner);
        defer document.deinit();
        const id = try document.begin("@up archive.tar.gz", 1798526200000);
        try document.finish(source.owner, id, .success, "已完成 · 上传 · 100%\n远程目录：/home/yanta");
        var snap = try document.service().snapshot(a);
        defer snap.deinit(a);
        try view.history.appendProjection(1798526200000, &snap.projection);
        const captured = try document.service().searchSnapshot(a);
        view.history.attachSearch(captured.document);
        cx.layout();
        try std.testing.expect(view.openHistory());
        cx.layout();

        var header_row: ?usize = null;
        var first_result_row: ?usize = null;
        var second_result_row: ?usize = null;
        for (view.history.current().?.presentation) |p| {
            if (p.y < view.history_display_skip) continue;
            const at = p.y - view.history_display_skip;
            if (p.kind == 1 and p.id[1] == 0) header_row = at;
            if (p.kind == 2 and p.id[1] == (1 << 32)) first_result_row = at;
            if (p.kind == 2 and p.id[1] == ((1 << 32) | 1)) second_result_row = at;
        }
        const h = header_row.?;
        const r1 = first_result_row.?;
        const r2 = second_result_row.?;

        const art = view.record_backgrounds[h].?.globalRect();
        const expected_left = view.root.globalRect().x + view.rows_box.style.padding.left;
        const expected_right = view.root.globalRect().x + view.root.globalRect().w - view.rows_box.style.padding.right;
        try std.testing.expectApproxEqAbs(expected_left, art.x, 0.1);
        try std.testing.expectApproxEqAbs(expected_right, art.x + art.w, 0.1);
        const marker = view.record_markers[h].?.globalRect();
        try std.testing.expectEqual(.flex, view.record_markers[h].?.style.display);
        try std.testing.expectApproxEqAbs(art.x + geom.padding_inline, marker.x, 0.1);
        const clock = view.record_times[h].?.globalRect();
        try std.testing.expectEqual(.flex, view.record_times[h].?.style.display);
        try std.testing.expectApproxEqAbs(art.x + art.w - geom.padding_inline, clock.x + clock.w, 0.1);
        const state1 = view.record_states[r1].?.globalRect();
        try std.testing.expectEqual(.flex, view.record_states[r1].?.style.display);
        try std.testing.expectApproxEqAbs(art.x + geom.padding_inline, state1.x, 0.1);
        try std.testing.expect(view.record_states[r2] == null or view.record_states[r2].?.style.display == .none);
    }
}

test "history surface deduplicates backspace editing and renders one colored EXIT 0 badge" {
    const a = std.testing.allocator;
    const Manifest = @import("../vt/recording_manifest.zig");
    const cast =
        "{\"version\":2,\"width\":80,\"height\":12}\n" ++
        "[0.0,\"o\",\"\\u001b]133;A\\u0007[root@N4 ~]# \\u001b]133;B\\u0007clusbench --hpl -d dcu -I 2 --plugin default -\"]\n" ++
        "[0.2,\"o\",\" S\"]\n" ++
        "[0.4,\"o\",\"\\b \\b\\b \\b\\b \\b\\u001b[K\"]\n" ++
        "[0.6,\"o\",\"-S\\r\\n\\u001b]133;C\\u000720261230T113657958 - TASK_ID: 20261230T113657958\\r\\n\\u001b]133;D;0\\u0007\"]\n";
    const metadata: Manifest.Manifest = .{
        .archive_key = "11111111111111111111111111111111",
        .recording_id = "22222222222222222222222222222222",
        .source_kind = .ssh,
        .started_ms = 1000,
        .recording = .{ .generations = &.{.{ .recording_generation = 1, .session_id = 1, .session_generation = 1, .initial_cols = 80, .initial_rows = 12, .receive_time_origin = 0, .event_sequence_start = 1 }} },
        .events = &.{
            .{ .sequence = 1, .raw_offset = 0, .raw_length = 1, .cast_line = 1, .kind = .output },
            .{ .sequence = 2, .raw_offset = 1, .raw_length = 1, .cast_line = 2, .kind = .output },
            .{ .sequence = 3, .raw_offset = 2, .raw_length = 1, .cast_line = 3, .kind = .output },
            .{ .sequence = 4, .raw_offset = 3, .raw_length = 1, .cast_line = 4, .kind = .output },
        },
        .command_history = &.{.{ .recording_generation = 1, .value = .{ .id = 1, .command = "clusbench --hpl -d dcu -I 2 --plugin default -S", .start_ms = 1000, .end_ms = 75000, .elapsed_ms = 74000, .exit_code = 0, .state = .succeeded } }},
    };
    const player = try @import("history_player.zig").Player.initFromCast(a, cast, null, metadata);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(920, 420);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    view.bindHistoryPlayer(player, true);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    _ = view.refreshHistorySurface();
    cx.layout();
    const surface = view.history_surface orelse return error.MissingHistorySurface;
    const doc = try surface.service.searchSnapshot(a);
    var search_doc = doc;
    defer search_doc.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, search_doc.document.text, "clusbench --hpl"));
    try std.testing.expect(std.mem.indexOf(u8, search_doc.document.text, "clusbench --hpl -d dcu -I 2 --plugin default -S") != null);
    var badges: usize = 0;
    var badge_row: ?*ui.Node = null;
    for (surface.rows.items) |row| {
        if (row.command_info) |info| if (info.style.display == .flex) {
            badges += 1;
            badge_row = row.root;
            try std.testing.expectEqualStrings("EXIT 0", row.command_code.?.getText().?.content);
            try std.testing.expectEqual(app_theme.current().ok_ink, row.command_code.?.getText().?.color);
        };
    }
    try std.testing.expectEqual(@as(usize, 1), badges);
    const r = badge_row.?.globalRect();
    cx.mouse_x = r.x + 8;
    cx.mouse_y = r.y + 4;
    _ = view.refreshHistorySurface();
    var visible_on_hover: usize = 0;
    for (surface.rows.items) |row| if (row.command_info) |info| if (info.style.display == .flex) {
        visible_on_hover += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), visible_on_hover);
    try std.testing.expect(view.worker == null and view.terminal_surface == null);
}

test "history surface replays progress bar overwrites cleanly and draws box glyphs via cell graphics" {
    const a = std.testing.allocator;
    const cast =
        "{\"version\":2,\"width\":80,\"height\":12}\n" ++
        "[0.0,\"o\",\"Node  Benchmark  Device\\r\\n\"]\n" ++
        "[1.0,\"o\",\"Running Base Benchmark \\u2501\\u2501\\u2501 0%\\r\\n\"]\n" ++
        "[2.0,\"o\",\"\\u001b[A\\u001b[2KN4    dcu_hpl_ca DCU0\\r\\nRunning Base Benchmark \\u2501\\u2501\\u2501 50%\\r\\n\"]\n" ++
        "[3.0,\"o\",\"\\u001b[A\\u001b[2KN4    dcu_hpl_ca DCU1\\r\\n\"]\n";
    const player = try @import("history_player.zig").Player.initFromCast(a, cast, null, null);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(920, 420);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    view.bindHistoryPlayer(player, true);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    _ = view.refreshHistorySurface();
    const surface = view.history_surface.?;
    var final_doc = try surface.service.searchSnapshot(a);
    defer final_doc.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, final_doc.document.text, "Running Base Benchmark") == null);
    try std.testing.expect(std.mem.indexOf(u8, final_doc.document.text, "DCU0") != null);
    try std.testing.expect(std.mem.indexOf(u8, final_doc.document.text, "DCU1") != null);

    view.seekHistoryEvent(2);
    cx.layout();
    _ = view.refreshHistorySurface();
    const label = view.history_help.?.getText().?.content;
    try std.testing.expect(std.mem.startsWith(u8, label, "帧 0:02"));
    var mid_doc = try surface.service.searchSnapshot(a);
    defer mid_doc.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, mid_doc.document.text, "Running Base Benchmark") != null);
    var saw_bar_graphic = false;
    for (surface.rows.items) |row| {
        for (row.glyphs.items) |glyph| {
            if (glyph.node.style.display == .flex) if (glyph.drawing) |drawing| {
                if (drawing.cp == 0x2501) saw_bar_graphic = true;
            };
        }
    }
    try std.testing.expect(saw_bar_graphic);
}

test "history surface replays alternate screen TUI and hides command annotations" {
    const a = std.testing.allocator;
    const cast =
        "{\"version\":2,\"width\":40,\"height\":8}\n" ++
        "[0.0,\"o\",\"\\u001b]133;A\\u0007$ \\u001b]133;B\\u0007vim\\r\\n\\u001b]133;C\\u0007\"]\n" ++
        "[1.0,\"o\",\"\\u001b[?1049h\\u001b[2J\\u001b[HTUI-HEADER\"]\n" ++
        "[2.0,\"o\",\"\\u001b[?1049l\\u001b]133;D;0\\u0007after-vim\\r\\n\"]\n";
    const player = try @import("history_player.zig").Player.initFromCast(a, cast, null, null);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(720, 320);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    view.bindHistoryPlayer(player, true);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    const surface = view.history_surface.?;
    try std.testing.expect(!surface.snapshot.?.projection.modes.alternate_screen);
    view.seekHistoryEvent(1);
    cx.layout();
    try std.testing.expect(surface.snapshot.?.projection.modes.alternate_screen);
    for (surface.rows.items) |row| if (row.command_info) |info| try std.testing.expectEqual(.none, info.style.display);
    view.seekHistoryEvent(2);
    cx.layout();
    try std.testing.expect(!surface.snapshot.?.projection.modes.alternate_screen);
}

test "history surface restores builtin application cards and QR slices across backward and forward seeks" {
    const a = std.testing.allocator;
    const owner: SessionHandle = .{ .session_id = @fromBackingInt(5), .generation = 1 };
    var recording = try @import("../vt/timeline.zig").Timeline.init(a, 16, 65536);
    defer recording.deinit();
    try recording.append(0, 0, "before\r\nprompt% ");
    try recording.appendApplication(.{ .id = 1, .owner = owner, .timestamp_ms = 1, .command = "@ts", .output = "已开启时间戳", .state = .success }, 16);
    try recording.appendApplication(.{ .id = 2, .owner = owner, .timestamp_ms = 2, .command = "@dots", .output = @import("donation_qr.zig").hint, .state = .success }, 16);
    try recording.append(3, 16, "after\r\n");
    var buf: [65536]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try recording.exportCast(&writer, 80, 24);
    const player = try @import("history_player.zig").Player.initFromCast(a, writer.buffered(), null, null);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(920, 560);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    view.bindHistoryPlayer(player, true);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    _ = view.refreshHistorySurface();
    const surface = view.history_surface.?;
    try std.testing.expect(surface.composite.records.items.len == 2);
    var articles: usize = 0;
    var qr_slices: usize = 0;
    for (surface.rows.items) |row| {
        if (row.article) |art| if (art.style.display == .flex) {
            articles += 1;
        };
        if (row.donation_qr.root != null) qr_slices += 1;
    }
    try std.testing.expect(articles >= 2);
    try std.testing.expect(qr_slices > 0);
    view.seekHistoryEvent(0);
    cx.layout();
    _ = view.refreshHistorySurface();
    try std.testing.expectEqual(@as(usize, 0), surface.composite.records.items.len);
    for (surface.rows.items) |row| if (row.article) |art| try std.testing.expectEqual(.none, art.style.display);
    view.seekHistoryEvent(player.events.len - 1);
    cx.layout();
    _ = view.refreshHistorySurface();
    try std.testing.expectEqual(@as(usize, 2), surface.composite.records.items.len);
}

test "history surface adapts viewport height for taller and shorter recordings" {
    const a = std.testing.allocator;
    // Taller recording (40 rows) inside a short ~10-row pane.
    var tall_cast: std.ArrayList(u8) = .empty;
    defer tall_cast.deinit(a);
    try tall_cast.appendSlice(a, "{\"version\":2,\"width\":80,\"height\":40}\n[0.0,\"o\",\"");
    for (0..40) |i| try tall_cast.print(a, "row-{d}\\r\\n", .{i});
    try tall_cast.appendSlice(a, "\"]\n");
    {
        const player = try @import("history_player.zig").Player.initFromCast(a, tall_cast.items, null, null);
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setViewport(860, 260);
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        var view = try TerminalViewNode.mount(cx);
        defer view.releaseBuffers(cx);
        cx.root = view.root;
        try view.attachSearch(scope);
        view.bindHistoryPlayer(player, true);
        view.bindArchived();
        cx.layout();
        try std.testing.expect(view.openHistory());
        cx.layout();
        _ = view.refreshHistorySurface();
        const surface = view.history_surface.?;
        const bottom = surface.snapshot.?.projection;
        var saw_last = false;
        for (bottom.visible_rows) |row| {
            var line_buf: [128]u8 = undefined;
            var len: usize = 0;
            for (bottom.cells[row.cell_start..][0..row.cell_count]) |cell| {
                const g = bottom.grapheme(cell);
                if (len + g.len <= line_buf.len) {
                    @memcpy(line_buf[len..][0..g.len], g);
                    len += g.len;
                }
            }
            if (std.mem.indexOf(u8, line_buf[0..len], "row-39") != null) saw_last = true;
        }
        try std.testing.expect(saw_last);
        surface.service.scroll(.top) catch {};
        surface.force_snapshot = true;
        _ = view.refreshHistorySurface();
        const top = surface.snapshot.?.projection;
        var saw_first = false;
        for (top.visible_rows) |row| {
            var line_buf: [128]u8 = undefined;
            var len: usize = 0;
            for (top.cells[row.cell_start..][0..row.cell_count]) |cell| {
                const g = top.grapheme(cell);
                if (len + g.len <= line_buf.len) {
                    @memcpy(line_buf[len..][0..g.len], g);
                    len += g.len;
                }
            }
            if (std.mem.indexOf(u8, line_buf[0..len], "row-0") != null) saw_first = true;
        }
        try std.testing.expect(saw_first);
    }
    // Short 1-line recording in an 80x24 header inside a short pane keeps line 0 at top.
    {
        const short_cast = "{\"version\":2,\"width\":80,\"height\":24}\n[0.0,\"o\",\"short-only-line\"]\n";
        const player = try @import("history_player.zig").Player.initFromCast(a, short_cast, null, null);
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setViewport(860, 180);
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        var view = try TerminalViewNode.mount(cx);
        defer view.releaseBuffers(cx);
        cx.root = view.root;
        try view.attachSearch(scope);
        view.bindHistoryPlayer(player, true);
        view.bindArchived();
        cx.layout();
        try std.testing.expect(view.openHistory());
        cx.layout();
        _ = view.refreshHistorySurface();
        const surface = view.history_surface.?;
        const proj = surface.snapshot.?.projection;
        try std.testing.expect(proj.visible_rows.len > 0);
        const r0 = proj.visible_rows[0];
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        for (proj.cells[r0.cell_start..][0..r0.cell_count]) |cell| {
            const g = proj.grapheme(cell);
            if (len + g.len <= buf.len) {
                @memcpy(buf[len..][0..g.len], g);
                len += g.len;
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "short-only-line") != null);
    }
}

test "history surface supports search copy theme P3 timestamp gutter and typography without losing position" {
    const a = std.testing.allocator;
    const old_theme = app_theme.currentName();
    defer app_theme.select(old_theme);
    const cast =
        "{\"version\":2,\"width\":10,\"height\":3}\n" ++
        "[0.0,\"o\",\"\\u001b[1;31mabcdef界é\\u001b[0m\\r\\n\"]\n" ++
        "[1.0,\"o\",\"two\\r\\nthree\\r\\nfour\\r\\nfive\\r\\nsix\\r\\n\"]\n";
    const player = try @import("history_player.zig").Player.initFromCast(a, cast, null, null);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 220);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    view.bindHistoryPlayer(player, true);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    const surface = view.history_surface.?;
    view.openSearch();
    _ = cx.render();
    cx.handleTextInput("界é");
    _ = cx.render();
    try std.testing.expectEqual(@as(usize, 1), view.search.count());
    try std.testing.expect(view.search_marks.items.len > 0);
    try std.testing.expect(view.search_marks.items[0].style.display == .flex);
    // Escape closes search without leaving the archived replay.
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(!view.search_open);
    try std.testing.expect(view.worker == null and view.terminal_surface == null and view.history_surface != null);

    // Anchor selection + copySelectionText returns exact text.
    const snap = surface.snapshot.?;
    const s = try surface.service.createAnchor(.{ .space = .viewport, .row = 0, .col = 0, .source_version = snap.projection.version });
    const e = try surface.service.createAnchor(.{ .space = .viewport, .row = 0, .col = 6, .source_version = snap.projection.version });
    surface.selection = .{ .start = s, .end = e, .rectangle = false };
    const copied = (try view.copySelectionText(a)).?;
    defer a.free(copied);
    try std.testing.expectEqualStrings("abcdef", copied);
    surface.clearSelection();

    // Theme + P3 + timestamp gutter + command info + typography keep seek position.
    view.seekHistoryEvent(1);
    const saved_event = player.current_event;
    const p3: terminal_surface.DisplayP3Palette = .{
        .bg = .{ 0.06, 0.07, 0.09 },
        .fg = .{ 0.9, 0.9, 0.9 },
        .cursor = .{ 0.4, 0.7, 1.0 },
        .cursor_text = .{ 0, 0, 0 },
        .selection = .{ 0.3, 0.4, 0.8 },
        .selection_fg = .{ 1, 1, 1 },
        .ansi = @splat(.{ 0.5, 0.5, 0.5 }),
    };
    app_theme.select(.light);
    try view.setTerminalThemeWithPalette(.{
        .revision = 1,
        .foreground = 0x111111ff,
        .background = 0xfafafaff,
        .cursor = 0x2255ccff,
        .selection = 0x3366dd55,
        .ansi = @splat(0x444444ff),
    }, p3);
    try std.testing.expectEqual(@as(u64, 1), surface.snapshot.?.applied_theme_revision);
    view.setTimestampGutter(true);
    try std.testing.expect(surface.options.timestamps);
    view.setTimestampGutter(false);
    try std.testing.expect(!surface.options.timestamps);
    view.setCommandInfoVisible(false);
    try std.testing.expect(!surface.command_info_visible);
    view.setCommandInfoVisible(true);
    try view.setTypographyFamily(16, 1.5, 500, "system", 0);
    try std.testing.expectEqual(@as(f32, 16), surface.options.font_size);
    try std.testing.expectEqual(saved_event, player.current_event);
}

test "history surface locates commands across >512 commands and reconnect generations" {
    const a = std.testing.allocator;
    const Manifest = @import("../vt/recording_manifest.zig");
    var cast: std.ArrayList(u8) = .empty;
    defer cast.deinit(a);
    try cast.appendSlice(a, "{\"version\":2,\"width\":40,\"height\":4}\n");
    var events: std.ArrayList(Manifest.Event) = .empty;
    defer events.deinit(a);
    var history: std.ArrayList(Manifest.CommandExecution) = .empty;
    defer history.deinit(a);
    for (0..520) |i| {
        const line = i + 1;
        const gen: u64 = if (i < 10) 1 else 2;
        try cast.print(a, "[{d}.0,\"o\",\"\\u001b]133;A\\u0007$ \\u001b]133;B\\u0007cmd-{d}\\r\\n\\u001b]133;C\\u0007\\u001b]133;D;{d}\\u0007\"]\n", .{ i, i, i % 2 });
        try events.append(a, .{ .sequence = line, .raw_offset = i, .raw_length = 1, .cast_line = line, .kind = .output });
        try history.append(a, .{ .recording_generation = gen, .value = .{ .id = line, .command = "cmd", .start_ms = @intCast(1000 + i), .end_ms = @intCast(1010 + i), .elapsed_ms = 10, .exit_code = @intCast(i % 2), .state = if (i % 2 == 0) .succeeded else .failed } });
    }
    const metadata: Manifest.Manifest = .{
        .archive_key = "11111111111111111111111111111111",
        .recording_id = "22222222222222222222222222222222",
        .source_kind = .ssh,
        .started_ms = 1000,
        .recording = .{ .generations = &.{
            .{ .recording_generation = 1, .session_id = 1, .session_generation = 1, .initial_cols = 40, .initial_rows = 4, .receive_time_origin = 0, .event_sequence_start = 1 },
            .{ .recording_generation = 2, .session_id = 1, .session_generation = 2, .initial_cols = 40, .initial_rows = 4, .receive_time_origin = 10, .event_sequence_start = 11 },
        } },
        .events = events.items,
        .command_history = history.items,
    };
    const player = try @import("history_player.zig").Player.initFromCast(a, cast.items, null, metadata);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(720, 320);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    view.bindHistoryPlayer(player, true);
    view.bindArchived();
    cx.layout();
    try std.testing.expect(view.openHistory());
    cx.layout();
    try std.testing.expectEqual(@as(usize, 520), view.commandHistory().len);
    try std.testing.expect(view.commandLocationAvailable(1));
    try std.testing.expect(view.commandLocationAvailable(520));
    try std.testing.expect(view.locateCommand(1));
    try std.testing.expectEqual(@as(usize, 0), player.current_event);
    try std.testing.expect(view.locateCommand(520));
    try std.testing.expectEqual(@as(usize, 519), player.current_event);
}

test "live @log opens history surface with wallclock time, freezes output, and restores live input on Escape" {
    const a = std.testing.allocator;
    const VtTimeline = @import("../vt/timeline.zig").Timeline;
    const fixture = @import("terminal_surface_tests.zig");
    var transport: fixture.FakeTransport = undefined;
    try transport.init(8, 60);
    defer transport.deinit();
    var live_timeline = try VtTimeline.init(a, 64, 65536);
    defer live_timeline.deinit();
    try live_timeline.append(1798526200000, 0, "before-log\r\n");
    try transport.controller.feedOutput(fixture.owner, 1, "before-log\r\n", 100);

    const LeaseCtx = struct {
        fn capture(raw: *anyopaque, alloc: std.mem.Allocator) !VtTimeline {
            const self: *VtTimeline = @ptrCast(@alignCast(raw));
            return self.snapshotWithAllocator(alloc);
        }
        fn release(_: *anyopaque) void {}
    };
    const Wrapper = struct {
        base: terminal_service.Service,
        timeline: *VtTimeline,
        fn lease(raw: *anyopaque, _: @import("../host/session_host.zig").ServiceHandle) !VtTimeline.ExportLease {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .context = self.timeline, .capture = LeaseCtx.capture, .release = LeaseCtx.release, .cols = 60, .rows = 8 };
        }
        fn write(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, r: terminal_service.WriteRequest) !terminal_service.Submission {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.write(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, r);
        }
        fn resize(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, g: terminal_service.Geometry) !void {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.resize(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, g);
        }
        fn read(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, buf: []u8) !terminal_service.Read {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.read(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, buf);
        }
        fn receipt(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle) !?terminal_service.WriteReceipt {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.receipt(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b);
        }
        fn status(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle) !terminal_service.Status {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.status(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b);
        }
        fn textSlot(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle) !*TextSlot {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.text_slot(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b);
        }
        fn snapshot(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, alloc: std.mem.Allocator) !terminal_service.TerminalSnapshot {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.snapshot(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, alloc);
        }
        fn preparePaste(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, alloc: std.mem.Allocator, text: []const u8) !terminal_service.Paste {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.prepare_paste(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, alloc, text);
        }
        fn commitPaste(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, p: terminal_service.Paste, seq: u64, conf: bool) !terminal_service.Submission {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.commit_paste(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, p, seq, conf);
        }
        fn key(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, r: terminal_service.KeyRequest) !terminal_service.Submission {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.key(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, r);
        }
        fn mouse(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, r: terminal_service.MouseRequest) !terminal_service.Submission {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.mouse(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, r);
        }
        fn createAnchor(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, p: terminal_service.Point) !terminal_service.Anchor {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.create_anchor(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, p);
        }
        fn resolveAnchor(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, an: terminal_service.Anchor) !?terminal_service.AnchorPosition {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.resolve_anchor(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, an);
        }
        fn releaseAnchor(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, an: terminal_service.Anchor) !void {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.release_anchor(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, an);
        }
        fn selectionText(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, sel: terminal_service.Selection, alloc: std.mem.Allocator, lim: usize) ![]u8 {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.selection_text(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, sel, alloc, lim);
        }
        fn scroll(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, s: terminal_service.Scroll) !void {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.scroll(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, s);
        }
        fn lines(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, l: terminal_service.LineLimits, alloc: std.mem.Allocator) !terminal_service.Lines {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.read_lines(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, l, alloc);
        }
        fn theme(raw: *anyopaque, b: @import("../host/session_host.zig").ServiceHandle, t: terminal_service.Theme) !void {
            return @as(*@This(), @ptrCast(@alignCast(raw))).base.vtable.theme(@as(*@This(), @ptrCast(@alignCast(raw))).base.context, b, t);
        }
        const vtable: terminal_service.Service.VTable = .{
            .write = write,
            .resize = resize,
            .read = read,
            .receipt = receipt,
            .status = status,
            .text_slot = textSlot,
            .snapshot = snapshot,
            .prepare_paste = preparePaste,
            .commit_paste = commitPaste,
            .key = key,
            .mouse = mouse,
            .create_anchor = createAnchor,
            .resolve_anchor = resolveAnchor,
            .release_anchor = releaseAnchor,
            .selection_text = selectionText,
            .scroll = scroll,
            .read_lines = lines,
            .theme = theme,
            .recording_lease = lease,
        };
    };
    var wrapper: Wrapper = .{ .base = transport.service(), .timeline = &live_timeline };
    const service: terminal_service.Service = .{ .binding = wrapper.base.binding, .context = &wrapper, .vtable = &Wrapper.vtable };
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 320);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var view = try TerminalViewNode.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    try view.attachSearch(scope);
    try view.bindTerminalService(service);
    cx.layout();
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expect(view.openHistory());
    cx.layout();
    try std.testing.expect(view.history_surface != null);
    try std.testing.expect(view.terminal_surface.?.root.style.display == .none);
    const label = view.history_help.?.getText().?.content;
    try std.testing.expect(!std.mem.startsWith(u8, label, "帧 "));
    try std.testing.expect(std.mem.indexOf(u8, label, ":") != null);

    // Live output keeps arriving in background without mutating the frozen replay.
    try live_timeline.append(1798526205000, 12, "after-log\r\n");
    var frozen_doc = try view.history_surface.?.service.searchSnapshot(a);
    defer frozen_doc.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, frozen_doc.document.text, "after-log") == null);

    // Typing is swallowed while history is open.
    cx.handleTextInput("x");
    try std.testing.expectEqual(@as(usize, 0), transport.written.items.len);

    // Escape exits history and restores live input handlers.
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(!view.isHistoryOpen());
    try std.testing.expect(view.history_surface == null);
    try std.testing.expect(view.terminal_surface.?.root.style.display == .flex);
    cx.handleTextInput("y");
    _ = try view.refreshTerminalService(fixture.owner, true);
    try std.testing.expectEqualStrings("y", transport.written.items);
}
