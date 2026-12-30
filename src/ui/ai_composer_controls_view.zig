//! Read-only projections of configured AI capabilities. Selection only emits
//! a typed, captured action; the host confirms it with update().
const std = @import("std");
const ui = @import("ui");
const config = @import("../config/config.zig");
const provider = @import("../ai/provider.zig");
const identity = @import("../host/identity.zig");
pub const Owner = @import("../ai/tool_scope.zig").Owner;
const S = @import("ai_composer_controls_styles.zig");
const WorkspaceTicket = @import("ai_workspace_view.zig").Ticket;
pub const Effort = provider.Effort;
pub const PermissionMode = config.PermissionMode;
pub const ExecutionMode = config.ExecutionMode;
const execution_mode_count = @typeInfo(ExecutionMode).@"enum".field_names.len;
pub const SessionRetention = config.SessionRetention;
const retention_choices = [_]ui.widgets.SelectOption{
    .{ .value = "auto_idle", .label = config.sessionRetentionLabel(.auto_idle), .test_id = "ai.retention.auto_idle" },
    .{ .value = "ask", .label = config.sessionRetentionLabel(.ask), .test_id = "ai.retention.ask" },
    .{ .value = "keep", .label = config.sessionRetentionLabel(.keep), .test_id = "ai.retention.keep" },
    .{ .value = "inherit", .label = "恢复默认", .test_id = "ai.retention.inherit" },
};
pub const Attachment = enum { image, local_text, remote_file };
const attachment_kinds = std.enums.values(Attachment);
pub const AttachmentState = struct { image: bool = false, local_text: bool = false, remote_file: bool = false, count: usize = 0 };
pub const ModelKey = struct {
    provider_id: []const u8,
    model_id: []const u8,
    pub fn eql(self: ModelKey, other: ModelKey) bool {
        return std.mem.eql(u8, self.provider_id, other.provider_id) and std.mem.eql(u8, self.model_id, other.model_id);
    }
};
pub const UsagePartKind = enum { system, tools, messages, images, unattributed, draft };
pub const UsagePart = struct { name: []const u8, tokens: u64, estimated: ?bool = null, kind: ?UsagePartKind = null };
pub const Usage = struct {
    used_tokens: u64,
    limit_tokens: u64,
    estimated: bool = false,
    parts: []const UsagePart = &.{},
    measured_input: ?u64 = null,
    skill_catalog: @import("../ai/provider.zig").SkillCatalogStatus = .{},
    request_tokens: ?u64 = null,
    redacted: ?bool = null,
    compaction: @import("../ai/context_compaction.zig").Status = .idle,
    can_compact: bool = false,
    compaction_before: u64 = 0,
    compaction_after: u64 = 0,

    fn rowCount(self: Usage) usize {
        return self.parts.len + @intFromBool(self.measured_input != null) + @intFromBool(self.skill_catalog.incomplete());
    }
};
const DefaultStatus = @import("../ai/model_discovery.zig").DefaultStatus;

pub const Snapshot = struct {
    owner: Owner,
    /// Configuration epoch. Current selection/usage may update within it;
    /// replacing provider identities/capabilities requires a newer epoch.
    revision: u64,
    providers: []const config.AiProvider = &.{},
    current: ?ModelKey = null,
    model_selection_required: bool = false,
    default_model_status: DefaultStatus = .setup,
    permission: PermissionMode = .confirm,
    allow_auto_permission: bool = true,
    global_execution_mode: ExecutionMode = .auto,
    global_session_retention: SessionRetention = .auto_idle,
    execution_mode_override: ?ExecutionMode = null,
    session_retention_override: ?SessionRetention = null,
    effort: ?Effort = null,
    thinking: ?bool = null,
    attachments: AttachmentState = .{},
    workspace: ?WorkspaceTicket = null,
    usage: ?Usage = null,
    editable: bool = true,
    swarm_mode: ?@import("../ai/swarm_mode.zig").Mode = null,
    inventory_authorized: bool = false,
    inventory_conversation_id: ?identity.ConversationId = null,
};
pub const Action = union(enum) {
    revoke_inventory: identity.ConversationId,
    compact_context,
    cancel_compaction,
    model: ModelKey,
    permission: PermissionMode,
    execution_mode: ?ExecutionMode,
    session_retention: ?SessionRetention,
    effort: struct { model: ModelKey, value: Effort },
    thinking: struct { model: ModelKey, enabled: bool },
    attachment: Attachment,
    choose_workspace: WorkspaceTicket,
    /// V0.7 §10: swarm orchestration mode (Auto/Swarm/Boost).
    swarm_mode: @import("../ai/swarm_mode.zig").Mode,
};
pub const Envelope = struct { owner: Owner, revision: u64, action: Action };
pub const Callbacks = struct { context: *anyopaque, action: *const fn (*anyopaque, Envelope) anyerror!void, open_settings: ?*const fn (*anyopaque) void = null, models_opened: ?*const fn (*anyopaque) void = null };
pub fn providerId(value: config.AiProvider) []const u8 {
    return if (value.name.len != 0) value.name else @tagName(value.kind);
}
pub fn executionModeIcon(mode: ExecutionMode) []const u8 {
    return switch (mode) {
        .auto => "sparkles",
        .ask => "circle-help",
        .isolated_exec => "layers",
        .interactive => "terminal",
    };
}
pub fn permissionLabel(value: PermissionMode) []const u8 {
    return if (value == .confirm) "确认后执行" else "自动执行";
}
pub fn effortLabel(value: Effort) []const u8 {
    return switch (value) {
        .low => "低",
        .medium => "中",
        .high => "高",
        .xhigh => "较高",
        .max => "最高",
        .none => "关闭",
        .ultra => "超高",
    };
}
const Model = struct { key: ModelKey, enabled: bool, context_window: u32, context_discovered: bool, reasoning: bool, toggle: bool, thinking_default: ?bool, vision: bool, efforts: [7]bool };
const Projection = struct { owner: Owner, revision: u64, models: []const Model, current: ?ModelKey, model_selection_required: bool, default_model_status: DefaultStatus, permission: PermissionMode, allow_auto_permission: bool, global_execution_mode: ExecutionMode, global_session_retention: SessionRetention, execution_mode_override: ?ExecutionMode, session_retention_override: ?SessionRetention, effort: ?Effort, thinking: ?bool, attachments: AttachmentState, workspace: ?WorkspaceTicket, usage: ?Usage, editable: bool, swarm_mode: ?@import("../ai/swarm_mode.zig").Mode, inventory_authorized: bool, inventory_conversation_id: ?identity.ConversationId, config_hash: u64 };
// Discovery provenance changes authority/configuration, but does not change a
// model row when all resolved capabilities and displayed values are identical.
fn modelRowsEql(a: Projection, b: Projection) bool {
    if (!a.owner.eql(b.owner) or !optionalKeyEql(a.current, b.current) or a.editable != b.editable or a.models.len != b.models.len or a.default_model_status != b.default_model_status) return false;
    for (a.models, b.models) |left, right| {
        if (!left.key.eql(right.key) or left.enabled != right.enabled or left.context_window != right.context_window or
            left.reasoning != right.reasoning or left.vision != right.vision or left.toggle != right.toggle or
            left.thinking_default != right.thinking_default or !std.meta.eql(left.efforts, right.efforts)) return false;
    }
    return true;
}
const Owned = struct {
    arena: std.heap.ArenaAllocator,
    value: Projection,
    fn init(allocator: std.mem.Allocator, snapshot: Snapshot) !Owned {
        if (snapshot.revision == 0 or (switch (snapshot.owner) {
            .session => |id| id == 0,
            .group => |id| id == 0,
        })) return error.InvalidOwner;
        if (snapshot.usage) |usage| if (usage.limit_tokens == 0) return error.InvalidUsage;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var models: std.ArrayList(Model) = .empty;
        var hash = std.hash.Wyhash.init(0);
        for (snapshot.providers) |item| {
            const id = providerId(item);
            for (item.models) |model| {
                if (model.id.len == 0) continue;
                try appendModel(a, &models, &hash, id, item.kind, item.endpoint, item.enabled and @import("../config/settings_ai_draft.zig").endpointValid(item.endpoint) and (item.api_key.len != 0 or item.api_key_ref != null or @import("../ai/provider_config.zig").allowsNoAuth(item.kind, item.endpoint)), model);
            }
            if (item.models.len == 0 and item.model.len != 0) try appendModel(a, &models, &hash, id, item.kind, item.endpoint, item.enabled and @import("../config/settings_ai_draft.zig").endpointValid(item.endpoint) and (item.api_key.len != 0 or item.api_key_ref != null or @import("../ai/provider_config.zig").allowsNoAuth(item.kind, item.endpoint)), .{ .id = item.model, .context_window = item.context_window, .efforts = @splat(false) });
        }
        var usage = snapshot.usage;
        if (usage) |*value| {
            const parts = try a.dupe(UsagePart, value.parts);
            for (parts) |*part| part.name = try a.dupe(u8, part.name);
            value.parts = parts;
        }
        const current = if (snapshot.current) |key| try cloneKey(a, key) else null;
        return .{ .arena = arena, .value = .{ .owner = snapshot.owner, .revision = snapshot.revision, .models = try models.toOwnedSlice(a), .current = current, .model_selection_required = snapshot.model_selection_required, .default_model_status = snapshot.default_model_status, .permission = snapshot.permission, .allow_auto_permission = snapshot.allow_auto_permission, .global_execution_mode = snapshot.global_execution_mode, .global_session_retention = snapshot.global_session_retention, .execution_mode_override = snapshot.execution_mode_override, .session_retention_override = snapshot.session_retention_override, .effort = snapshot.effort, .thinking = snapshot.thinking, .attachments = snapshot.attachments, .workspace = snapshot.workspace, .usage = usage, .editable = snapshot.editable, .swarm_mode = snapshot.swarm_mode, .inventory_authorized = snapshot.inventory_authorized, .inventory_conversation_id = snapshot.inventory_conversation_id, .config_hash = hash.final() } };
    }
    fn appendModel(a: std.mem.Allocator, models: *std.ArrayList(Model), hash: *std.hash.Wyhash, id: []const u8, kind: config.ProviderKind, endpoint: []const u8, enabled: bool, value: config.AiModel) !void {
        const key: ModelKey = .{ .provider_id = id, .model_id = value.id };
        for (models.items) |previous| if (previous.key.eql(key)) return error.DuplicateModel;
        const efforts = if (kind == .openai_compat or value.reasoning_discovered) value.efforts else @as([7]bool, @splat(false));
        try models.append(a, .{ .key = try cloneKey(a, key), .enabled = enabled and std.mem.trim(u8, value.id, " \t\r\n").len != 0 and value.context_window != 0, .context_window = value.context_window, .context_discovered = value.context_discovered, .reasoning = value.reasoning, .thinking_default = value.thinking_default, .toggle = value.reasoning_toggle and (value.reasoning_adaptive or @import("../ai/provider_config.zig").toggleProtocol(kind, endpoint, value.id) != .none), .vision = value.vision, .efforts = efforts });
        hash.update(id);
        hash.update(&.{0});
        hash.update(value.id);
        hash.update(&.{ 0, @intFromBool(enabled), @intFromBool(value.reasoning), @intFromBool(value.vision), @intFromBool(value.reasoning_toggle), @intFromBool(value.reasoning_discovered), @intFromBool(value.reasoning_adaptive) });
        hash.update(&.{if (value.thinking_default) |v| (if (v) @as(u8, 1) else 2) else 0});
        hash.update(std.mem.asBytes(&value.context_window));
        hash.update(std.mem.asBytes(&value.context_discovered));
        for (efforts) |supported| hash.update(&.{@intFromBool(supported)});
    }
    fn deinit(self: *Owned) void {
        self.arena.deinit();
    }
};
fn cloneKey(a: std.mem.Allocator, key: ModelKey) !ModelKey {
    return .{ .provider_id = try a.dupe(u8, key.provider_id), .model_id = try a.dupe(u8, key.model_id) };
}
const ReasoningChoice = union(enum) { off, on, effort: Effort };
const Capture = struct { owner: Owner, revision: u64, inventory_conversation_id: ?identity.ConversationId, workspace: ?WorkspaceTicket };
const Popup = struct { widget: ui.widgets.popover.PopoverResult, body: *ui.Node, title: ?*ui.Node = null, capture: ?Capture = null, anchor_width: ?f32 = null };
const Choice = struct {
    view: *View,
    kind: S.Kind,
    action: ?Action = null,
    fn choose(self: *Choice) void {
        if (self.action) |action| self.view.emit(self.kind, action) else self.view.close(self.kind, true);
    }
};
const Anchor = struct {
    view: *View,
    kind: S.Kind,
    fn get(raw: *anyopaque) ui.widgets.popover.AnchorRect {
        const self: *Anchor = @ptrCast(@alignCast(raw));
        var rect = self.view.buttons[@backingInt(self.kind)].globalRect();
        if (self.kind == .model) if (self.view.popups[@backingInt(self.kind)].anchor_width) |width| {
            // The chip's right edge follows the composer; its left edge changes
            // with effort text. Keep the opening alignment until the next open.
            rect.x += rect.w - width;
            rect.w = width;
        };
        return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
    }
    fn openChanged(self: *Anchor, open: bool) void {
        if (open) return;
        const popup = &self.view.popups[@backingInt(self.kind)];
        popup.capture = null;
        if (self.kind == .execution) self.view.execution_focus_pending = false;
        self.view.focus_pending = null;
        if (self.view.cx.focus_manager.current_focus) |focused| if (focused.isDescendantOf(popup.widget.chrome)) self.view.cx.setFocus(self.view.buttons[@backingInt(self.kind)]);
    }
};

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    callbacks: Callbacks,
    root: *ui.Node = undefined,
    /// Append the host's existing send/stop controls here once. Send and
    /// Stop share this single slot; only one is visible at a time.
    trailing: *ui.Node = undefined,
    followup_send: ?*ui.Node = null,
    ordinary_spacer: *ui.Node = undefined,
    interaction_active: bool = false,
    buttons: [7]*ui.Node = undefined,
    button_styles: [7]*ui.Signal(ui.BoxStyle) = undefined,
    disabled: [7]*ui.Signal(bool) = undefined,
    hover_style: *ui.Signal(?ui.BoxStyle),
    labels: [7]?*ui.Node = @splat(null),
    icons: [7]*ui.Node = undefined,
    chevrons: [3]*ui.Node = undefined,
    popups: [7]Popup = undefined,
    popup_count: usize = 0,
    source: ?Owned = null,
    pending: ?Owned = null,
    clear_pending: bool = false,
    usage_dirty: bool = true,
    filtered: std.ArrayList(usize) = .empty,
    model_rows: std.ArrayList(struct { index: usize, header: bool }) = .empty,
    collapsed_providers: std.ArrayList([]u8) = .empty,
    pending_provider: ?usize = null,
    model_card: *ui.Node = undefined,
    model_title: *ui.Node = undefined,
    model_close: *ui.Node = undefined,
    reasoning_card: *ui.Node = undefined,
    effort_area: *ui.Node = undefined,
    model_count: *ui.Signal(usize),
    model_version: *ui.Signal(u64),
    model_empty: *ui.Node = undefined,
    model_settings: *ui.Node = undefined,
    model_list: *ui.Node = undefined,
    permission_disabled: *ui.Signal(bool),
    permission_auto_disabled: *ui.Signal(bool),
    inventory_revoke_disabled: *ui.Signal(bool),
    inventory_revoke: *ui.Node = undefined,
    permission_rows: [2]*ui.Node = undefined,
    permission_styles: [2]*ui.Signal(ui.BoxStyle) = undefined,
    permission_checks: [2]*ui.Node = undefined,
    execution_scroll: ui.widgets.ScrollAreaResult = undefined,
    execution_glyphs: [execution_mode_count]*ui.Node = undefined,
    execution_rows: [execution_mode_count]*ui.Node = undefined,
    execution_styles: [execution_mode_count]*ui.Signal(ui.BoxStyle) = undefined,
    execution_checks: [execution_mode_count]*ui.Node = undefined,
    /// V0.7 §10.1: mode chip state. Session-level mode; switching applies to
    /// the next user request. The label tracks the active mode.
    swarm_mode: @import("../ai/swarm_mode.zig").Mode = .auto,
    mode_chevron: *ui.Node = undefined,
    mode_wrapper: *ui.Node = undefined,
    mode_glyphs: [3]*ui.Node = undefined,
    mode_rows: [3]*ui.Node = undefined,
    mode_styles: [3]*ui.Signal(ui.BoxStyle) = undefined,
    mode_checks: [3]*ui.Node = undefined,
    mode_label: ?*ui.Node = null,
    retention_select: ui.widgets.SelectResult = undefined,
    retention_value: *ui.Signal(?[]const u8),
    retention_default: *ui.Signal([]const u8),
    retention_options: *ui.Signal([]const ui.widgets.SelectOption),
    slider_value: *ui.Signal(f32),
    reasoning_choices: [8]ReasoningChoice = undefined,
    reasoning_count: usize = 0,
    proposed_reasoning: ?ReasoningChoice = null,
    slider: ui.widgets.slider.SliderResult = undefined,
    slider_markers: [8]*ui.Node = undefined,
    slider_thumb: *ui.Node = undefined,
    slider_track: *ui.Node = undefined,
    effort_name: *ui.Node = undefined,
    effort_title: *ui.Node = undefined,
    effort_ticks: [8]*ui.Node = undefined,
    attachment_rows: [attachment_kinds.len]*ui.Node = undefined,
    attachment_disabled: [attachment_kinds.len]*ui.Signal(bool) = undefined,
    workspace_disabled: *ui.Signal(bool) = undefined,
    workspace_gap: *ui.Node = undefined,
    workspace_row: *ui.Node = undefined,
    usage_body: *ui.Node = undefined,
    usage_scope: ?*ui.Scope = null,
    ring: *ui.Node = undefined,
    model_brand: *ui.Node = undefined,
    model_truncated: *ui.Signal(bool) = undefined,
    model_hint_label: *ui.Node = undefined,
    model_brand_hash: ?u64 = null,
    model_has_effort: bool = false,
    selector_hints: [7]?*ui.Signal([]const u8) = @splat(null),
    selector_wrappers: [7]?*ui.Node = @splat(null),
    focus_pending: ?S.Kind = null,
    colors: S.theme.Colors,
    last_error: ?anyerror = null,
    popup_layout_dirty: bool = true,
    toolbar_layout: ?S.ToolbarLayout = null,
    execution_focus_pending: bool = false,
    execution_open_seen: bool = false,
    keep_model_popup_on_update: bool = false,
    viewport: ui.Size = .ZERO,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks) !*View {
        const self = try scope.createState(View, .{ .cx = cx, .scope = scope, .callbacks = callbacks, .hover_style = try scope.createSignal(?ui.BoxStyle, S.hover()), .model_count = try scope.createSignal(usize, 0), .model_version = try scope.createSignal(u64, 0), .slider_value = try scope.createSignal(f32, 0), .retention_value = try scope.createSignal(?[]const u8, null), .retention_default = try scope.createSignal([]const u8, config.sessionRetentionLabel(.auto_idle)), .retention_options = try scope.createSignal([]const ui.widgets.SelectOption, retention_choices[0..3]), .permission_disabled = try scope.createSignal(bool, true), .permission_auto_disabled = try scope.createSignal(bool, true), .inventory_revoke_disabled = try scope.createSignal(bool, true), .colors = S.theme.current() });
        try scope.onCleanup(View, self, release);
        self.root = try ui.box(cx, S.row(), .{});
        self.root.meta.ownership.meta.test_id = "ai.composer.controls";
        // Clear our focus before native Button/Popover child scopes dispose.
        const focus_guard = try scope.childScope();
        try focus_guard.onCleanup(View, self, releaseFocus);
        const names = [_][]const u8{ "添加附件", "执行权限", "选择模型", "推理档位", "上下文与来源", "当前对话运行方式", "编排模式" };
        const assets = [_]ui.SvgAsset{ ui.icons.plus, ui.icons.get("hand").?, ui.icons.chevron_down, ui.icons.get("sliders-horizontal").?, ui.icons.circle, ui.icons.terminal, ui.icons.get("bot").? };
        for (0..7) |index| {
            self.disabled[index] = try scope.createSignal(bool, true);
            const base = switch (index) {
                0 => S.iconButton(8),
                1 => S.chip(S.permission_width, 8),
                2 => S.chip(190, 8),
                3 => S.chip(80, 7),
                4 => S.chip(48, 8),
                6 => S.modeChip(false),
                else => S.chip(88, 8),
            };
            self.button_styles[index] = try scope.createSignal(ui.BoxStyle, base);
            if (index == 1 or index == 4 or index == 5 or index == 6) self.selector_hints[index] = try scope.createText(names[index], .{});
            const accessible_name: ui.Source([]const u8) = if (self.selector_hints[index]) |hint| .{ .signal = hint } else .{ .value = names[index] };
            const toggle_context = try scope.createState(Toggle, .{ .view = self, .kind = @fromBackingInt(@intCast(index)) });
            const button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = index == 0, .a11y_label = accessible_name, .disabled = self.disabled[index], .base_style = self.button_styles[index], .hover_style = self.hover_style, .on_click = cx.on(Toggle, toggle_context, Toggle.click) }).mount(scope, cx);
            prepareCustomButton(button, if (index == 0) .center else .start, cx.allocator);
            button.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
            button.meta.ownership.meta.test_id = switch (index) {
                0 => "ai.composer.attachment",
                1 => "ai.composer.permission",
                2 => "ai.composer.model",
                3 => "ai.composer.effort",
                4 => "ai.composer.usage",
                6 => "ai.composer.mode",
                else => "ai.composer.execution",
            };
            self.buttons[index] = button;
            const size: f32 = switch (index) {
                0, 4 => 14,
                1, 5, 6 => 12,
                3 => 14,
                2 => 10,
                else => 16,
            };
            self.icons[index] = if (index == 4) try ui.box(cx, S.ring(), .{}) else try ui.iconTint(cx, assets[index], S.theme.current().fg_3, S.icon(size));
            if (index != 2) try button.appendChild(cx.allocator, self.icons[index]);
            if (index == 1 or index == 3 or index == 4) self.icons[index].setStyleInline(cx.allocator, S.chipIcon(@fromBackingInt(@intCast(index))));
            if (index == 2) {
                self.model_brand = try ui.box(cx, S.modelBrand(), .{});
                self.model_brand.meta.ownership.meta.test_id = "ai.composer.model.logo";
                try button.appendChild(cx.allocator, self.model_brand);
            }
            if (index == 1 or index == 2 or index == 3 or index == 4 or index == 5) {
                const text = try self.label(button, if (index == 1) "执行权限" else if (index == 2) "选择模型" else if (index == 3) "推理设置" else if (index == 4) "—" else "自行判断", S.selectorText(), if (index == 5) S.executionLabel() else S.chipLabel(@fromBackingInt(@intCast(index))));
                self.labels[index] = text;
            }
            if (index == 1 or index == 2 or index == 3) {
                const chevron = if (index == 2) self.icons[index] else try ui.iconTint(cx, ui.icons.chevron_down, S.theme.current().fg_3, S.icon(10));
                self.chevrons[if (index == 3) 2 else index - 1] = chevron;
                chevron.setStyleInline(cx.allocator, S.chipChevron(@fromBackingInt(@intCast(index))));
                try button.appendChild(cx.allocator, chevron);
            }
            if (index == 5) try button.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.chevron_down, S.theme.current().fg_3, S.icon(12)));
            if (index == 6) {
                self.labels[6] = try self.label(button, "Auto", S.selectorText(), S.flexibleLabel(14));
                self.mode_chevron = try ui.iconTint(cx, ui.icons.chevron_down, S.theme.current().fg_2, S.icon(10));
                try button.appendChild(cx.allocator, self.mode_chevron);
            }
            if (index == 4) {
                self.ring = self.icons[index];
                self.ring.setCustomDraw(drawRing, self);
            }
            switch (index) {
                0, 3 => try self.root.appendChild(cx.allocator, button),
                1, 5, 6 => {
                    const wrapper = try self.mountSelectorHint(index);
                    try self.root.appendChild(cx.allocator, wrapper);
                    if (index == 6) self.mode_wrapper = wrapper;
                },
                else => {}, // Usage and model are grouped at the trailing end.
            }
        }
        self.buttons[3].setDisplay(.none);
        cx.detachChild(self.buttons[3], self.labels[3].?);
        try self.buttons[2].insertChildBefore(cx.allocator, self.labels[3].?, self.chevrons[1]);
        self.chevrons[1].setStyleInline(cx.allocator, S.modelChipChevron());
        self.ring.setStyleInline(cx.allocator, S.label(8, 8));
        self.ring.setStyleInline(cx.allocator, .{ .position = .relative, .inset = .{} });
        self.ordinary_spacer = try ui.spacer(cx);
        try self.root.appendChild(cx.allocator, self.ordinary_spacer);
        try self.root.appendChild(cx.allocator, try self.mountSelectorHint(4));
        self.model_truncated = try scope.createSignal(bool, false);
        const model_hint = try @import("control_hint.zig").mount(cx, scope, self.buttons[2], "选择模型", .{ .id = "ai.composer.model.tooltip", .enabled = self.model_truncated, .layout = S.selectorHint(), .width = 320, .wrap = .char });
        self.model_hint_label = model_hint.content.children.items[0];
        self.selector_wrappers[2] = model_hint.wrapper;
        try self.root.appendChild(cx.allocator, model_hint.wrapper);
        self.trailing = try ui.box(cx, S.trailing(), .{});
        self.trailing.meta.ownership.meta.test_id = "ai.composer.trailing";
        try self.root.appendChild(cx.allocator, self.trailing);

        for (0..7) |index| {
            self.popups[index] = try self.mountPopup(@fromBackingInt(@intCast(index)));
            self.popup_count += 1;
        }
        try self.mountAttachments();
        try self.mountPermissions();
        try self.mountExecution();
        try self.mountModels();
        try self.mountModeMenu();
        try self.mountEffort();
        const usage_scroll = try ui.widgets.ScrollArea(.{}).mount(scope, cx);
        usage_scroll.container.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0 });
        usage_scroll.content.setStyleInline(cx.allocator, .{ .width = .fill(), .direction = .column, .gap = 6 });
        self.usage_body = usage_scroll.content;
        try self.popups[@backingInt(S.Kind.usage)].body.appendChild(cx.allocator, usage_scroll.container);
        try cx.addAfterLayoutHook(self, afterLayout);
        return self;
    }
    fn mountSelectorHint(self: *View, index: usize) !*ui.Node {
        const id = switch (index) {
            1 => "ai.composer.permission.tooltip",
            4 => "ai.composer.usage.tooltip",
            5 => "ai.composer.execution.tooltip",
            6 => "ai.composer.mode.tooltip",
            else => unreachable,
        };
        const hint = try @import("control_hint.zig").mount(self.cx, self.scope, self.buttons[index], self.selector_hints[index].?, .{ .id = id, .layout = S.selectorHint() });
        self.selector_wrappers[index] = hint.wrapper;
        return hint.wrapper;
    }

    fn updateSelectorHint(self: *View, index: usize, title: []const u8, current: []const u8) !void {
        var buffer: [96]u8 = undefined;
        self.selector_hints[index].?.set(try std.fmt.bufPrint(&buffer, "{s} · {s}", .{ title, current }));
    }
    const Toggle = struct {
        view: *View,
        kind: S.Kind,
        fn click(self: *Toggle) void {
            self.view.toggle(self.kind);
        }
    };
    fn mountPopup(self: *View, kind: S.Kind) !Popup {
        const anchor = try self.scope.createState(Anchor, .{ .view = self, .kind = kind });
        const open = try self.scope.createSignal(bool, false);
        const result = try ui.widgets.Popover(.{ .open = open, .trigger = .manual, .position = .top_start, .anchor = .{ .virtual = .{ .ctx = anchor, .getRect = Anchor.get } }, .offset = .{ .static = 6 }, .width = if (kind == .model) null else S.width(kind), .max_height = if (kind == .usage) 600 else if (kind == .permission) S.height(kind) + 38 else if (kind == .attachment) S.height(kind) + S.workspace_menu_extra_height else S.height(kind), .close_on_escape = true, .close_on_outside_click = true, .constrain_width_to_viewport = true, .flip = true, .shift_main_axis = true, .viewport_padding = 8, .on_open_change = self.cx.on(Anchor, anchor, Anchor.openChanged) }).mount(self.scope, self.cx);
        result.wrapper.setStyleInline(self.cx.allocator, S.wrapper());
        try self.root.appendChild(self.cx.allocator, result.wrapper);
        result.chrome.setStyleInline(self.cx.allocator, S.panel(kind, self.cx.viewport));
        result.chrome.meta.ownership.meta.test_id = switch (kind) {
            .attachment => "ai.attachment.menu",
            .permission => "ai.permission.menu",
            .model => "ai.model.menu",
            .effort => "ai.effort.menu",
            .usage => "ai.usage.menu",
            .execution => "ai.execution.menu",
            .mode => "ai.mode.menu",
        };
        var title: ?*ui.Node = null;
        if (kind == .permission or kind == .usage or kind == .execution or kind == .mode) {
            const header = try ui.box(self.cx, S.header(), .{});
            header.meta.ownership.meta.test_id = if (kind == .permission) "ai.permission.header" else if (kind == .execution) "ai.execution.header" else if (kind == .mode) "ai.mode.header" else "ai.usage.header";
            const heading_icon = try ui.iconTint(self.cx, if (kind == .permission) ui.icons.shield else if (kind == .execution) ui.icons.terminal else if (kind == .mode) ui.icons.get("network").? else ui.icons.chart_pie, S.theme.current().accent, S.icon(16));
            heading_icon.meta.ownership.meta.test_id = if (kind == .permission) "ai.permission.header.icon" else if (kind == .execution) "ai.execution.header.icon" else if (kind == .mode) "ai.mode.header.icon" else "ai.usage.header.icon";
            try header.appendChild(self.cx.allocator, heading_icon);
            title = try self.label(header, switch (kind) {
                .permission => "执行权限",
                .model => "选择模型",
                .effort => "推理档位",
                .usage => "上下文与来源",
                .execution => "当前对话运行方式",
                .mode => "编排模式",
                else => unreachable,
            }, S.text(13, 700, 20, false), S.flexibleLabel(20));
            title.?.meta.ownership.meta.test_id = if (kind == .permission) "ai.permission.title" else if (kind == .execution) "ai.execution.title" else if (kind == .mode) "ai.mode.title" else "ai.usage.title";
            const close_context = try self.scope.createState(Choice, .{ .view = self, .kind = kind });
            const close_button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = 14, .a11y_label = "关闭选项", .base_style = S.close(), .hover_style = self.hover_style, .on_click = self.cx.on(Choice, close_context, Choice.choose) }).mount(self.scope, self.cx);
            close_button.meta.ownership.meta.test_id = if (kind == .permission) "ai.permission.close" else if (kind == .execution) "ai.execution.close" else if (kind == .mode) "ai.mode.close" else "ai.usage.close";
            try header.appendChild(self.cx.allocator, close_button);
            _ = try @import("control_hint.zig").attach(self.cx, self.scope, close_button, "关闭选项（Esc）", .{});
            try result.content.appendChild(self.cx.allocator, header);
        }
        const body = if (kind == .attachment) result.content else try ui.box(self.cx, S.body(kind), .{});
        if (kind != .attachment) try result.content.appendChild(self.cx.allocator, body);
        return .{ .widget = result, .body = body, .title = title };
    }
    fn mountAttachments(self: *View) !void {
        const parent = self.popups[@backingInt(S.Kind.attachment)].body;
        for (attachment_kinds, 0..) |kind, index| {
            const row: struct { label: []const u8, icon: []const u8, id: []const u8 } = switch (kind) {
                .image => .{ .label = "选择图片…", .icon = "image", .id = "ai.attachment.image" },
                .local_text => .{ .label = "选择本地文件…", .icon = "file-text", .id = "ai.attachment.local_text" },
                .remote_file => .{ .label = "引用远程文件…", .icon = "server", .id = "ai.attachment.remote_file" },
            };
            self.attachment_disabled[index] = try self.scope.createSignal(bool, true);
            const choice = try self.scope.createState(Choice, .{ .view = self, .kind = .attachment, .action = .{ .attachment = kind } });
            self.attachment_rows[index] = try self.mountAttachmentRow(parent, row.label, row.icon, row.id, self.attachment_disabled[index], self.hover_style, self.cx.on(Choice, choice, Choice.choose));
        }
        self.workspace_gap = try ui.box(self.cx, S.attachmentGroupSpacing(), .{});
        self.workspace_gap.meta.ownership.meta.test_id = "ai.attachment.workspace.gap";
        self.workspace_gap.setHitTestVisible(false);
        self.workspace_gap.setDisplay(.none);
        try parent.appendChild(self.cx.allocator, self.workspace_gap);
        self.workspace_disabled = try self.scope.createSignal(bool, true);
        const workspace_hover = try S.theme.paintSignal(?ui.BoxStyle, self.cx, self.scope, S.workspaceRowHover, .{});
        self.workspace_row = try self.mountAttachmentRow(parent, "设置本地工作区…", "folder", "ai.attachment.workspace", self.workspace_disabled, workspace_hover, self.cx.on(View, self, chooseWorkspace));
        self.workspace_row.setDisplay(.none);
        try self.scope.createEffect(.{
            .row = self.workspace_row,
            .hovered = try ui.hooks.useHover(self.scope, self.workspace_row),
            .disabled = self.workspace_disabled,
            .palette = try self.cx.themeSignal(self.scope),
        }, struct {
            fn paint(state: anytype) void {
                _ = state.palette.get();
                const hovered = state.hovered.get();
                const disabled = state.disabled.get();
                const colors = S.theme.current();
                for (state.row.children.items) |child| {
                    if (child.getText() != null) child.setTextColor(if (disabled) colors.fg_3 else if (hovered) colors.accent else colors.fg_1);
                    _ = child.setTint(if (disabled) colors.fg_3 else if (hovered) colors.accent else colors.fg_2);
                }
            }
        }.paint);
    }
    fn mountAttachmentRow(self: *View, parent: *ui.Node, label_text: []const u8, icon: []const u8, id: []const u8, disabled: *ui.Signal(bool), hover: *ui.Signal(?ui.BoxStyle), on_click: ui.Handler(void)) !*ui.Node {
        const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = label_text, .disabled = disabled, .base_style = S.attachmentRow(), .hover_style = hover, .on_click = on_click }).mount(self.scope, self.cx);
        prepareCustomButton(button, .start, self.cx.allocator);
        button.meta.ownership.meta.test_id = id;
        const glyph = try ui.iconTint(self.cx, ui.icons.get(icon).?, S.theme.current().fg_2, S.icon(16));
        glyph.setHitTestVisible(false);
        try button.appendChild(self.cx.allocator, glyph);
        const label_node = try self.label(button, label_text, S.text(11.5, 400, 18, false), S.flexibleLabel(18));
        label_node.setHitTestVisible(false);
        try parent.appendChild(self.cx.allocator, button);
        return button;
    }
    fn chooseWorkspace(self: *View) void {
        const captured = self.capture(.attachment) orelse return;
        const ticket = captured.workspace orelse return;
        self.emit(.attachment, .{ .choose_workspace = ticket });
    }
    fn mountPermissions(self: *View) !void {
        const parent = self.popups[@backingInt(S.Kind.permission)].body;
        for (0..2) |index| {
            const mode: PermissionMode = @fromBackingInt(@intCast(index));
            self.permission_styles[index] = try self.scope.createSignal(ui.BoxStyle, S.option(32, false));
            const choice = try self.scope.createState(Choice, .{ .view = self, .kind = .permission, .action = .{ .permission = mode } });
            const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = permissionLabel(mode), .disabled = if (mode == .auto) self.permission_auto_disabled else self.permission_disabled, .base_style = self.permission_styles[index], .hover_style = self.hover_style, .on_click = self.cx.on(Choice, choice, Choice.choose) }).mount(self.scope, self.cx);
            prepareCustomButton(button, .start, self.cx.allocator);
            button.meta.ownership.meta.test_id = if (mode == .confirm) "ai.permission.confirm" else "ai.permission.auto";
            self.permission_rows[index] = button;
            self.permission_checks[index] = try ui.iconTint(self.cx, ui.icons.circle, S.theme.current().fg_2, S.icon(14));
            try button.appendChild(self.cx.allocator, self.permission_checks[index]);
            try button.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.get(if (mode == .confirm) "hand" else "shield-check").?, S.theme.current().fg_2, S.icon(16)));
            _ = try self.label(button, permissionLabel(mode), S.text(12, 500, 18, false), S.label(if (mode == .confirm) 60 else 48, 18));
            _ = try self.label(button, if (mode == .confirm) "执行命令前确认" else "授权内自动执行（含组内写入）", S.text(10.5, 400, 16, true), S.flexibleLabel(16));
            try parent.appendChild(self.cx.allocator, button);
        }
        self.inventory_revoke = try ui.widgets.Button(.{ .variant = .ghost, .label = "撤销会话列表授权", .a11y_label = "撤销当前对话的会话列表授权", .disabled = self.inventory_revoke_disabled, .base_style = S.option(32, false), .hover_style = self.hover_style, .on_click = self.cx.on(View, self, revokeInventory) }).mount(self.scope, self.cx);
        self.inventory_revoke.meta.ownership.meta.test_id = "ai.permission.revoke_inventory";
        self.inventory_revoke.setDisplay(.none);
        try parent.appendChild(self.cx.allocator, self.inventory_revoke);
    }
    fn mountExecution(self: *View) !void {
        const popup = &self.popups[@backingInt(S.Kind.execution)];
        const scroll = try ui.widgets.ScrollArea(.{}).mount(self.scope, self.cx);
        self.execution_scroll = scroll;
        scroll.container.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0 });
        scroll.container.meta.ownership.meta.test_id = "ai.execution.viewport";
        scroll.content.setStyleInline(self.cx.allocator, .{ .width = .fill(), .direction = .column, .gap = 2 });
        try popup.body.appendChild(self.cx.allocator, scroll.container);
        for (0..execution_mode_count) |index| {
            const mode: ExecutionMode = @fromBackingInt(@intCast(index));
            const name = config.executionModeLabel(mode);
            self.execution_styles[index] = try self.scope.createSignal(ui.BoxStyle, S.executionOption(false));
            const choice = try self.scope.createState(Choice, .{ .view = self, .kind = .execution, .action = .{ .execution_mode = mode } });
            const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = name, .disabled = self.disabled[5], .base_style = self.execution_styles[index], .hover_style = self.hover_style, .on_click = self.cx.on(Choice, choice, Choice.choose) }).mount(self.scope, self.cx);
            prepareCustomButton(button, .start, self.cx.allocator);
            button.meta.ownership.meta.test_id = switch (mode) {
                .auto => "ai.execution.auto",
                .ask => "ai.execution.ask",
                .isolated_exec => "ai.execution.isolated_exec",
                .interactive => "ai.execution.interactive",
            };
            self.execution_rows[index] = button;
            self.execution_glyphs[index] = try ui.iconTint(self.cx, ui.icons.get(executionModeIcon(mode)).?, S.theme.current().fg_2, S.icon(14));
            try button.appendChild(self.cx.allocator, self.execution_glyphs[index]);
            _ = try self.label(button, name, S.text(11.5, 400, 18, false), S.flexibleLabel(18));
            self.execution_checks[index] = try ui.iconTint(self.cx, ui.icons.get("check").?, S.theme.current().accent, S.icon(14));
            try button.appendChild(self.cx.allocator, self.execution_checks[index]);
            try scroll.content.appendChild(self.cx.allocator, button);
        }
        const policy = try ui.box(self.cx, S.policySection(), .{});
        _ = try self.label(policy, "任务会话处理", S.text(11.5, 400, 18, false), S.flexibleLabel(18));
        self.retention_select = try ui.widgets.Select(.{ .options = self.retention_options, .placeholder = self.retention_default, .value = ui.Model(?[]const u8){ .controlled = .{ .signal = self.retention_value } }, .width = 136, .disabled = self.disabled[5], .on_change = self.cx.on(View, self, View.retentionChanged) }).mount(self.scope, self.cx);
        self.retention_select.trigger.meta.ownership.meta.test_id = "ai.execution.retention";
        self.retention_select.chrome.meta.ownership.meta.test_id = "ai.retention.menu";
        self.retention_select.trigger.setStyleInline(self.cx.allocator, S.policyControl());
        self.retention_select.content_slot.setStyleInline(self.cx.allocator, .{ .font_size = 11.5, .font_weight = 400 });
        try policy.appendChild(self.cx.allocator, self.retention_select.wrapper);
        try scroll.content.appendChild(self.cx.allocator, policy);
    }
    /// V0.7 §10.1/§10.1.4: the mode menu lists Auto/Swarm/Boost plus the
    /// template section (the built-in 均衡 template this edition; custom
    /// template management lands with settings integration). Choosing a mode
    /// applies to the next user request.
    fn mountModeMenu(self: *View) !void {
        const popup = &self.popups[@backingInt(S.Kind.mode)];
        const scroll = try ui.widgets.ScrollArea(.{}).mount(self.scope, self.cx);
        scroll.container.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0 });
        scroll.container.meta.ownership.meta.test_id = "ai.mode.viewport";
        scroll.content.setStyleInline(self.cx.allocator, .{ .width = .fill(), .direction = .column, .gap = 2 });
        try popup.body.appendChild(self.cx.allocator, scroll.container);
        const swarm_mode = @import("../ai/swarm_mode.zig");
        for ([_]swarm_mode.Mode{ .auto, .swarm, .boost }, 0..) |mode, index| {
            const name = swarm_mode.modeLabel(mode);
            self.mode_styles[index] = try self.scope.createSignal(ui.BoxStyle, S.executionOption(false));
            const choice = try self.scope.createState(Choice, .{ .view = self, .kind = .mode, .action = .{ .swarm_mode = mode } });
            const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = name, .base_style = self.mode_styles[index], .hover_style = self.hover_style, .on_click = self.cx.on(Choice, choice, Choice.choose) }).mount(self.scope, self.cx);
            prepareCustomButton(button, .start, self.cx.allocator);
            button.meta.ownership.meta.test_id = switch (mode) {
                .auto => "ai.mode.auto",
                .swarm => "ai.mode.swarm",
                .boost => "ai.mode.boost",
            };
            self.mode_rows[index] = button;
            self.mode_glyphs[index] = try ui.iconTint(self.cx, ui.icons.get(swarm_mode.modeIcon(mode)).?, S.theme.current().fg_2, S.icon(14));
            try button.appendChild(self.cx.allocator, self.mode_glyphs[index]);
            _ = try self.label(button, name, S.text(11.5, 400, 18, false), S.flexibleLabel(18));
            _ = try self.label(button, switch (mode) {
                .auto => "按任务自动判断",
                .swarm => "并行协作",
                .boost => "实现、复审、修复",
            }, S.text(10, 400, 16, false), S.flexibleLabel(16));
            self.mode_checks[index] = try ui.iconTint(self.cx, ui.icons.get("check").?, S.theme.current().accent_ink, S.icon(14));
            try button.appendChild(self.cx.allocator, self.mode_checks[index]);
            try scroll.content.appendChild(self.cx.allocator, button);
        }
    }
    fn retentionChanged(self: *View, value: ?[]const u8) void {
        const text = value orelse return;
        const retention: ?SessionRetention = if (std.mem.eql(u8, text, "inherit")) null else std.meta.stringToEnum(SessionRetention, text) orelse return;
        self.emit(.execution, .{ .session_retention = retention });
    }
    fn refreshExecution(self: *View, source: ?*const Projection) !void {
        const colors = S.theme.current();
        const selected = if (source) |value| value.execution_mode_override else null;
        const global = if (source) |value| value.global_execution_mode else .auto;
        const current = config.executionModeLabel(selected orelse global);
        try self.labels[5].?.setTextContent(self.cx.allocator, current);
        try self.updateSelectorHint(5, "当前对话运行方式", current);
        for (0..execution_mode_count) |index| {
            const active = index == @as(usize, @intCast(@backingInt(selected orelse global)));
            self.execution_styles[index].set(S.executionOption(active));
            _ = self.execution_glyphs[index].setTint(if (active) colors.accent_ink else colors.fg_2);
            _ = self.execution_checks[index].setTint(colors.accent);
            self.execution_checks[index].setOpacityRaw(if (active) 1 else 0);
            if (self.execution_rows[index].behavior.interaction.a11y) |*attrs| attrs.selected = active;
        }
        const retention = if (source) |value| value.session_retention_override else null;
        self.retention_default.set(config.sessionRetentionLabel(if (source) |value| value.global_session_retention else .auto_idle));
        self.retention_value.set(if (retention) |value| @tagName(value) else null);
        self.retention_options.set(if (retention == null) retention_choices[0..3] else &retention_choices);
    }
    fn modelContextWidth(self: *const View) f32 {
        var width: f32 = 0;
        if (self.source) |source| for (source.value.models) |model| {
            var buffer: [64]u8 = undefined;
            const value = tokenText(&buffer, model.context_window) catch unreachable;
            width = @max(width, self.cx.text.measureTextWidth(value, 10, 400, true));
        };
        return @ceil(width);
    }
    fn modelPanelWidth(self: *const View) f32 {
        // Panel/card/row padding, marker, brand, capability icons and five gaps.
        const row_chrome: f32 = 30 + 12 + 24 + 12 + 16 + 28 + 40;
        const header_width = 30 + 17 + 16 + 24 + self.cx.text.measureTextWidth("模型与推理强度", 13, 700, false);
        const context_width = self.modelContextWidth();
        var width = header_width;
        if (self.source) |source| for (source.value.models) |model| {
            width = @max(width, row_chrome + context_width + @ceil(self.cx.text.measureTextWidth(model.key.model_id, 11, 400, false)));
            width = @max(width, 30 + 12 + 12 + 12 + 16 + 12 + @ceil(self.cx.text.measureTextWidth(model.key.provider_id, 13, 600, false)));
        };
        return @ceil(width);
    }
    fn mountModels(self: *View) !void {
        const parent = self.popups[@backingInt(S.Kind.model)].body;
        const header = try ui.box(self.cx, S.modelHeader(), .{});
        try header.appendChild(self.cx.allocator, try ui.iconTint(self.cx, ui.icons.sparkles, S.theme.current().fg_2, S.icon(17)));
        self.model_title = try self.label(header, "模型与推理强度", S.text(13, 700, 20, false), S.flexibleLabel(20));
        const close_context = try self.scope.createState(Choice, .{ .view = self, .kind = .model });
        self.model_close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .icon_size = 14, .a11y_label = "关闭模型列表", .base_style = S.close(), .hover_style = self.hover_style, .on_click = self.cx.on(Choice, close_context, Choice.choose) }).mount(self.scope, self.cx);
        self.model_close.setStyleInline(self.cx.allocator, .{ .width = .{ .px = 24 }, .height = .{ .px = 24 } });
        self.model_close.meta.ownership.meta.test_id = "ai.model.close";
        try header.appendChild(self.cx.allocator, self.model_close);
        _ = try @import("control_hint.zig").attach(self.cx, self.scope, self.model_close, "关闭模型列表（Esc）", .{});
        try parent.appendChild(self.cx.allocator, header);
        self.model_card = try ui.box(self.cx, S.modelListCard(192), .{});
        try parent.appendChild(self.cx.allocator, self.model_card);
        self.model_empty = try self.label(self.model_card, "暂无已配置模型", S.text(11.5, 400, 18, true), S.flexibleLabel(30));
        self.model_settings = try ui.widgets.Button(.{ .label = "打开 AI 设置", .variant = .secondary, .base_style = S.option(28, false), .on_click = self.cx.on(View, self, openModelSettings) }).mount(self.scope, self.cx);
        self.model_settings.meta.ownership.meta.test_id = "ai.model.settings";
        try self.model_card.appendChild(self.cx.allocator, self.model_settings);
        const list = try ui.widgets.VirtualList(.{ .item_count = self.model_count, .data_version = self.model_version, .item_height = 30, .item_height_fn = modelItemHeight, .item_height_context = self, .height = 172, .overscan = 1 }).rows(self, renderModel).viewMount(self.scope, self.cx);
        self.model_list = list.root.?;
        self.model_list.meta.ownership.meta.test_id = "ai.model.list";
        self.model_list.setStyleInline(self.cx.allocator, S.models());
        try self.model_card.appendChild(self.cx.allocator, self.model_list);
        self.reasoning_card = try ui.box(self.cx, S.modelCard(40), .{});
        try parent.appendChild(self.cx.allocator, self.reasoning_card);
    }
    fn openModelSettings(self: *View) void {
        if (self.callbacks.open_settings) |open| open(self.callbacks.context);
    }
    fn modelItemHeight(index: usize, raw: ?*anyopaque) f32 {
        const self: *View = @ptrCast(@alignCast(raw orelse return 30));
        return if (index < self.model_rows.items.len and self.model_rows.items[index].header) 28 else 30;
    }
    fn renderModel(self: *View, filtered_index: usize, scope: *ui.Scope, cx: *ui.Cx) !*ui.Node {
        const source = if (self.source) |*source| &source.value else return error.NoModelSource;
        if (filtered_index >= self.model_rows.items.len) return error.StaleModelRow;
        const entry = self.model_rows.items[filtered_index];
        const model = source.models[entry.index];
        if (entry.header) {
            const state = try scope.createState(ProviderGroup, .{ .view = self, .index = entry.index });
            const provider_name = try scope.createText(model.key.provider_id, .{});
            const row = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = provider_name, .base_style = S.groupLabel(), .on_click = cx.on(ProviderGroup, state, ProviderGroup.toggle) }).mount(scope, cx);
            row.meta.ownership.meta.test_id = "ai.model.provider";
            const collapsed = self.providerCollapsed(model.key.provider_id);
            try row.appendChild(cx.allocator, try ui.iconTint(cx, if (collapsed) ui.icons.chevron_right else ui.icons.chevron_down, S.theme.current().fg_2, S.icon(12)));
            const brand = @import("ai_brand.zig");
            try row.appendChild(cx.allocator, try brand.mount(cx, brand.provider(provider_name.peek(), ""), provider_name.peek(), 16));
            _ = try self.label(row, provider_name.peek(), S.text(13, 600, 18, false), S.flexibleLabel(18));
            return row;
        }
        const id = try scope.createText(model.key.model_id, .{});
        const provider_id = try scope.createText(model.key.provider_id, .{});
        const choice = try scope.createState(Choice, .{ .view = self, .kind = .model, .action = .{ .model = .{ .provider_id = provider_id.peek(), .model_id = id.peek() } } });
        const selected = if (source.current) |current| current.eql(model.key) else false;
        var levels: std.Io.Writer.Allocating = .init(scope.allocator);
        defer levels.deinit();
        for (model.efforts, 0..) |supported, effort_index| if (supported and model.reasoning) {
            if (levels.written().len != 0) try levels.writer.writeAll(" / ");
            try levels.writer.writeAll(effortLabel(@fromBackingInt(@intCast(effort_index))));
        };
        var token_buffer: [32]u8 = undefined;
        const full_name = try std.fmt.allocPrint(scope.allocator, "{s}\n{s} · {s}\n上下文 {s} tokens · {s}\n{s} · 工具能力未声明\n{s}{s}", .{ id.peek(), provider_id.peek(), id.peek(), try tokenText(&token_buffer, model.context_window), if (model.enabled) "可用" else "Provider 未配置或已禁用", if (model.vision) "支持图片输入" else "仅文本输入", if (model.reasoning) "推理档位：" else "无推理档位", levels.written() });
        defer scope.allocator.free(full_name);
        const description = try scope.createText(full_name, .{});
        // Tooltip has no fixed-width contract in this zenit revision. Its
        // underlying native Popover gives the shared model-info surface its
        // declared 284px width while retaining flip and viewport clamp.
        const hint = try ui.widgets.Popover(.{ .trigger = .manual, .position = .right, .offset = .{ .static = 8 }, .width = 284, .max_height = 180, .constrain_width_to_viewport = true, .shift_main_axis = true, .tier = .tooltip, .close_on_outside_click = false, .close_on_escape = false }).mount(scope, cx);
        hint.chrome.meta.ownership.meta.test_id = "ai.model.details";
        hint.chrome.behavior.interaction.a11y = .{ .role = .tooltip };
        hint.chrome.setHitTestVisible(false);
        hint.chrome.setStyleInline(cx.allocator, .{ .width = .{ .px = 284 }, .min_width = 284, .max_width = 284, .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 }, .background = S.theme.current().overlay, .border = .{ .radius = 9 } });
        var detail_style = S.text(11, 400, 18, true);
        detail_style.wrap = .word;
        const detail_label = try ui.text(cx, description.peek(), detail_style);
        detail_label.setStyleInline(cx.allocator, .{ .width = .fill() });
        try hint.content.appendChild(cx.allocator, detail_label);
        const row_base = try scope.createSignal(ui.BoxStyle, S.modelOption(selected));
        const button = try ui.widgets.Button(.{ .variant = .ghost, .a11y_label = description, .disabled = !model.enabled or !source.editable, .base_style = row_base, .hover_style = self.hover_style, .on_click = cx.on(Choice, choice, Choice.choose) }).mount(scope, cx);
        prepareCustomButton(button, .start, cx.allocator);
        suppressPointerFocusSurface(button);
        button.meta.ownership.meta.test_id = "ai.model.option";
        if (button.behavior.interaction.a11y) |*attrs| {
            attrs.selected = selected;
            attrs.description = description.peek();
        }
        const ink = if (model.enabled) S.theme.current().fg_2 else S.theme.current().fg_3;
        const marker_style = S.modelMarker();
        const marker = try ui.box(cx, marker_style, .{});
        marker.meta.ownership.meta.test_id = if (selected) "ai.model.selected" else "ai.model.unselected";
        if (selected) {
            _ = try self.label(marker, "›", S.modelMarkerText(), S.label(4.234375, 16));
        } else {
            try marker.appendChild(cx.allocator, try ui.box(cx, S.modelMarkerDot(), .{}));
        }
        try button.appendChild(cx.allocator, marker);
        const brand = @import("ai_brand.zig");
        const logo = try brand.mount(cx, brand.model(id.peek()), brand.basename(id.peek()), 16);
        logo.meta.ownership.meta.test_id = "ai.model.logo";
        try button.appendChild(cx.allocator, logo);
        const name = try self.label(button, id.peek(), S.text(11, 400, 16, false), S.modelName());
        var name_text = name.getText().?;
        name_text.text_overflow = .ellipsis;
        name.setText(name_text);
        name.meta.ownership.meta.test_id = "ai.model.name";
        name.setTextColor(if (model.enabled) S.theme.current().fg_1 else S.theme.current().fg_3);
        const context_text = try tokenText(&token_buffer, model.context_window);
        const context_width = self.modelContextWidth();
        const context_label = try self.label(button, context_text, S.text(10, 400, 13, false), S.label(context_width, 13));
        if (context_label.getText()) |text| {
            var value = text;
            value.use_monospace_font = true;
            value.text_overflow = .clip;
            value.text_align = .end;
            context_label.setText(value);
        }
        context_label.setTextColor(ink);
        context_label.meta.ownership.meta.test_id = "ai.model.context";
        {
            const reasoning_hint = try ui.widgets.Tooltip(.{ .text = if (model.reasoning) "支持推理" else "不支持推理" }).mount(scope, cx);
            reasoning_hint.wrapper.setStyleInline(cx.allocator, S.visionTarget());
            reasoning_hint.trigger.setStyleInline(cx.allocator, S.visionTarget());
            reasoning_hint.trigger.meta.ownership.meta.test_id = "ai.model.reasoning";
            reasoning_hint.content.meta.ownership.meta.test_id = "ai.model.reasoning.tooltip";
            try reasoning_hint.trigger.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.get("brain").?, if (model.enabled and model.reasoning) S.theme.current().accent_ink else S.theme.current().fg_3, S.icon(14)));
            try button.appendChild(cx.allocator, reasoning_hint.wrapper);
        }
        {
            const vision_hint = try ui.widgets.Tooltip(.{ .text = if (model.vision) "支持图片输入与识图" else "不支持识图，仅支持文本输入" }).mount(scope, cx);
            vision_hint.wrapper.setStyleInline(cx.allocator, S.visionTarget());
            vision_hint.trigger.setStyleInline(cx.allocator, S.visionTarget());
            vision_hint.trigger.meta.ownership.meta.test_id = "ai.model.vision";
            try vision_hint.trigger.appendChild(cx.allocator, try ui.iconTint(cx, ui.icons.get(if (model.vision) "image" else "image-off").?, if (model.enabled and model.vision) S.theme.current().accent_ink else S.theme.current().fg_3, S.icon(14)));
            try button.appendChild(cx.allocator, vision_hint.wrapper);
        }
        hint.wrapper.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = 30 }, .min_width = 0 });
        hint.trigger.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .{ .px = 30 }, .min_width = 0 });
        try hint.trigger.appendChild(cx.allocator, button);
        // Hover and keyboard-visible focus drive the same model detail surface;
        // pointer clicks and automatic menu focus must not open it without hover.
        const focused = try ui.hooks.useFocusState(scope, cx, button);
        const hovered = try ui.hooks.useHover(scope, hint.wrapper);
        try scope.createEffect(.{ .focused = focused.visible, .row_base = row_base, .selected = selected }, struct {
            fn run(ctx: anytype) void {
                var style = S.modelOption(ctx.selected);
                if (ctx.focused.get()) style.background = if (ctx.selected) S.theme.states().selected_hover else S.theme.states().focus;
                ctx.row_base.set(style);
            }
        }.run);
        if (hint.open) |open| try scope.createEffect(.{ .focused = focused.visible, .hovered = hovered, .open = open, .parent = self.popups[@backingInt(S.Kind.model)].widget.open.? }, struct {
            fn run(ctx: anytype) void {
                ctx.open.set(ctx.parent.get() and (ctx.focused.get() or ctx.hovered.get()));
            }
        }.run);
        return hint.wrapper;
    }
    fn mountEffort(self: *View) !void {
        const parent = self.reasoning_card;
        const header = try ui.box(self.cx, S.reasoningHeader(), .{});
        self.effort_title = try self.label(header, "推理强度", S.text(10, 400, 16.5, true), S.flexibleLabel(16.5));
        self.effort_name = try self.label(header, "不支持推理设置", S.text(10, 500, 16.5, true), .{ .width = .{ .fit = .{} }, .height = .{ .px = 16.5 }, .flex_shrink = 0 });
        self.effort_name.meta.ownership.meta.test_id = "ai.effort.value";
        try parent.appendChild(self.cx.allocator, header);
        const area = try ui.box(self.cx, S.sliderArea(), .{});
        self.effort_area = area;
        self.slider = try ui.widgets.Slider(.{ .label_text = "推理档位", .min = 0, .max = 4, .step = 0, .width = 308, .track_height = 3, .thumb_size = 12, .value = ui.split(self.slider_value, self.cx.on(View, self, effortProposed)), .disabled = self.disabled[@backingInt(S.Kind.effort)], .test_id = "ai.effort.slider.track" }).mount(self.scope, self.cx);
        self.slider.wrapper.setStyleInline(self.cx.allocator, S.slider());
        self.slider.wrapper.meta.ownership.meta.test_id = "ai.effort.slider";
        self.slider.wrapper.behavior.events.capture_context = self;
        self.slider.wrapper.behavior.events.on_event_capture = sliderKey;
        // These are the public Node parts of the installed native Slider:
        // track-area contains track/fill followed by the pointer-driven thumb.
        const track_area = self.slider.wrapper.children.items[0];
        self.slider_track = track_area.children.items[0];
        self.slider_thumb = track_area.children.items[1];
        self.slider_track.setBackground(S.sliderTrackInk());
        self.slider_thumb.setStyleInline(self.cx.allocator, S.sliderThumb());
        for (0..8) |index| {
            const tick = try ui.box(self.cx, S.sliderTick(index, 8), .{});
            self.slider_markers[index] = tick;
            tick.meta.ownership.meta.test_id = "ai.effort.marker";
            try track_area.insertChildBefore(self.cx.allocator, tick, self.slider_thumb);
        }
        try area.appendChild(self.cx.allocator, self.slider.wrapper);
        var tick_text = S.text(9, 400, 12, true);
        tick_text.text_align = .center;
        for (0..8) |index| {
            self.effort_ticks[index] = try self.label(track_area, "", tick_text, S.sliderLabel(index, 8));
            self.effort_ticks[index].setHitTestVisible(false);
        }
        try parent.appendChild(self.cx.allocator, area);
    }
    /// Borrowed inputs are projected to owned display data during this call.
    /// Publication/rebinding happens in the next safe layout hook.
    pub fn update(self: *View, snapshot: ?Snapshot) !void {
        if (snapshot) |value| {
            var next = try Owned.init(self.cx.allocator, value);
            errdefer next.deinit();
            const previous = if (self.pending) |*pending| &pending.value else if (self.source) |*source| &source.value else null;
            if (previous) |old| if (old.owner.eql(value.owner)) {
                if (value.revision < old.revision) return error.StaleSnapshot;
                if (value.revision == old.revision and next.value.config_hash != old.config_hash) return error.ConfigurationChangedWithoutRevision;
                if (projectionEql(old.*, next.value)) {
                    next.deinit();
                    return;
                }
            };
            if (self.pending) |*old| old.deinit();
            self.pending = next;
            self.clear_pending = false;
        } else {
            if (self.source == null and self.pending == null and !self.clear_pending) return;
            if (self.pending) |*old| old.deinit();
            self.pending = null;
            self.clear_pending = true;
        }
        self.cx.requestRedraw();
    }
    fn refreshMode(self: *View, mode: ?@import("../ai/swarm_mode.zig").Mode, editable: bool) !void {
        const swarm = @import("../ai/swarm_mode.zig");
        self.swarm_mode = mode orelse .auto;
        self.mode_wrapper.setDisplay(if (mode != null and !self.interaction_active) .flex else .none);
        self.disabled[6].set(!editable or mode == null);
        if (self.disabled[6].peek()) self.close(.mode, false);
        const name = swarm.modeLabel(self.swarm_mode);
        try self.labels[6].?.setTextContent(self.cx.allocator, name);
        try self.updateSelectorHint(6, "编排模式", name);
        const colors = S.theme.current();
        const ink = if (self.disabled[6].peek()) colors.fg_3 else colors.fg_2;
        setAsset(self.icons[6], swarm.modeIcon(self.swarm_mode), 12, ink);
        _ = self.mode_chevron.setTint(ink);
        self.labels[6].?.setTextColor(ink);
        for (self.mode_styles, 0..) |style, index| {
            const active = index == @backingInt(self.swarm_mode);
            style.set(S.executionOption(active));
            _ = self.mode_glyphs[index].setTint(if (active) colors.accent_ink else colors.fg_2);
            _ = self.mode_checks[index].setTint(colors.accent_ink);
            self.mode_checks[index].setOpacityRaw(if (active) 1 else 0);
            if (self.mode_rows[index].behavior.interaction.a11y) |*attrs| attrs.selected = active;
        }
    }

    /// Discovery changes the control revision, but the model picker can rebind
    /// to the new catalog at flush's safe point without closing under the user.
    pub fn preserveModelPopup(self: *View) void {
        self.keep_model_popup_on_update = true;
    }
    pub fn dismiss(self: *View) void {
        for (0..7) |index| self.close(@fromBackingInt(@intCast(index)), false);
        self.focus_pending = null;
    }
    /// Interaction decisions replace all ordinary composer controls.
    pub fn setInteraction(self: *View, active: bool) void {
        if (active and !self.interaction_active) self.dismiss();
        self.interaction_active = active;
        self.trailing.setDisplay(if (active) .none else .flex);
        self.mode_wrapper.setDisplay(if (active or self.source == null or self.source.?.value.swarm_mode == null) .none else .flex);
        for (self.buttons, self.selector_wrappers, 0..) |button, wrapper, index| {
            button.setDisplay(if (active or index == 3) .none else .flex);
            if (index != 6) if (wrapper) |node| node.setDisplay(if (active) .none else .flex);
        }
        self.ordinary_spacer.setDisplay(if (active) .none else .flex);
    }
    pub fn isOpen(self: *const View) bool {
        for (self.popups) |popup| if (popup.widget.open.?.peek()) return true;
        return false;
    }
    pub fn flush(self: *View) !void {
        if (self.pending_provider) |index| {
            self.pending_provider = null;
            try self.toggleProvider(index);
        }
        var changed = false;
        var controls_changed = false;
        var models_changed = false;
        if (self.clear_pending) {
            self.clear_pending = false;
            self.dismiss();
            if (self.source) |*old| old.deinit();
            self.source = null;
            changed = true;
            controls_changed = true;
            models_changed = true;
        } else if (self.pending) |next| {
            controls_changed = if (self.source) |old| !controlsEql(old.value, next.value) else true;
            models_changed = if (self.source) |old| !modelRowsEql(old.value, next.value) else true;
            if (self.source) |*old| {
                if (!old.value.owner.eql(next.value.owner) or old.value.revision != next.value.revision) {
                    const same_owner = old.value.owner.eql(next.value.owner);
                    const keep_model = self.keep_model_popup_on_update and same_owner and self.popups[@backingInt(S.Kind.model)].widget.open.?.peek();
                    const keep_mode = same_owner and next.value.swarm_mode != null and next.value.editable and self.popups[@backingInt(S.Kind.mode)].widget.open.?.peek();
                    self.dismiss();
                    for ([_]S.Kind{ .model, .mode }, [_]bool{ keep_model, keep_mode }) |kind, keep| {
                        if (!keep) continue;
                        const popup = &self.popups[@backingInt(kind)];
                        popup.widget.open.?.set(true);
                        popup.capture = .{ .owner = next.value.owner, .revision = next.value.revision, .inventory_conversation_id = next.value.inventory_conversation_id, .workspace = next.value.workspace };
                    }
                } else {
                    if (!optionalKeyEql(old.value.current, next.value.current)) self.close(.effort, false);
                    if (!WorkspaceTicket.same(old.value.workspace, next.value.workspace)) self.close(.attachment, false);
                }
                old.deinit();
            }
            self.source = next;
            self.pending = null;
            changed = true;
        }
        if (controls_changed) self.proposed_reasoning = null;
        self.keep_model_popup_on_update = false;
        const colors = S.theme.current();
        const themed = !std.meta.eql(colors, self.colors);
        if (themed) {
            repaint(self.root, self.colors);
            for (self.popups) |popup| repaint(popup.widget.chrome, self.colors);
        }
        if (changed or themed) {
            try self.refreshUsageBadge();
            self.usage_dirty = true;
        }
        if (controls_changed or themed) try self.refresh();
        if (models_changed or themed) try self.filterModels();
        if (self.usage_dirty and self.popups[4].widget.open.?.peek()) {
            try self.refreshUsage();
            self.usage_dirty = false;
            self.popup_layout_dirty = true;
        }
        self.colors = colors;
        if (controls_changed or themed or self.popup_layout_dirty or !std.meta.eql(self.viewport, self.cx.viewport)) {
            for (0..7) |index| {
                const kind: S.Kind = @fromBackingInt(@intCast(index));
                var style = S.panel(kind, self.cx.viewport);
                if (kind == .attachment and self.source != null and self.source.?.value.workspace != null) {
                    const panel_height = @min(S.height(.attachment) + S.workspace_menu_extra_height, @max(0, self.cx.viewport.height - 16));
                    style.height = .{ .px = panel_height };
                    style.min_height = panel_height;
                    style.max_height = panel_height;
                }
                if (kind == .permission) {
                    const authorized = if (self.source) |source| source.value.inventory_authorized and source.value.inventory_conversation_id != null else false;
                    const panel_height = @min(S.height(.permission) + @as(f32, if (authorized) 38 else 0), @max(0, self.cx.viewport.height - 16));
                    style.height = .{ .px = panel_height };
                    style.min_height = panel_height;
                    style.max_height = panel_height;
                }
                if (kind == .model) {
                    style.width = .{ .px = @min(self.modelPanelWidth(), @max(0, self.cx.viewport.width - 16)) };
                    const middle: f32 = 180;
                    const reason_height: f32 = if (self.disabled[3].peek()) 32.5 else 67.5;
                    var reason_style = S.modelCard(reason_height);
                    reason_style.padding = ui.Padding.all(8);
                    reason_style.gap = 3;
                    self.reasoning_card.setStyleInline(self.cx.allocator, reason_style);
                    self.model_card.setStyleInline(self.cx.allocator, S.modelListCard(middle));
                    const panel_height = @min(30 + 26 + middle + reason_height + 18, @max(0, self.cx.viewport.height - 16));
                    style.height = .{ .px = panel_height };
                    style.min_height = panel_height;
                }
                if (kind == .usage) if (self.source) |source| if (source.value.usage) |usage| {
                    const panel_height = S.usageHeight(usage.rowCount(), self.cx.viewport.height);
                    style.height = .{ .px = panel_height };
                    style.min_height = panel_height;
                    style.max_height = panel_height;
                };
                self.popups[index].widget.chrome.setStyleInline(self.cx.allocator, style);
            }
            self.popup_layout_dirty = false;
            self.viewport = self.cx.viewport;
        }
        // Native Slider reapplies its own white/disabled thumb when the
        // capability signal changes; keep the current global-role paint.
        const slider_ink = if (self.disabled[3].peek()) colors.fg_3 else colors.accent;
        if (!ui.Color.eql(self.slider_track.getBackground(), S.sliderTrackInk())) self.slider_track.setBackground(S.sliderTrackInk());
        if (!ui.Color.eql(self.slider_thumb.getBackground(), slider_ink)) self.slider_thumb.setBackground(slider_ink);
        const fill = self.slider_track.children.items[0];
        if (!ui.Color.eql(fill.getBackground(), slider_ink)) fill.setBackground(slider_ink);
    }
    pub fn canOpen(self: *const View, kind: S.Kind) bool {
        return !self.interaction_active and self.source != null and !self.disabled[@backingInt(kind)].peek();
    }
    pub fn openChoice(self: *View, kind: S.Kind) void {
        if (self.canOpen(kind) and !self.popups[@backingInt(kind)].widget.open.?.peek()) self.toggle(kind);
    }
    fn toggle(self: *View, requested: S.Kind) void {
        const kind: S.Kind = if (requested == .effort) .model else requested;
        const index = @backingInt(kind);
        if (self.disabled[index].peek() or self.source == null) return;
        if (self.popups[index].widget.open.?.peek()) {
            self.close(kind, true);
            return;
        }
        self.dismiss();
        const source = &self.source.?.value;
        self.last_error = null;
        if (kind == .model) self.model_title.setTextContent(self.cx.allocator, "模型与推理强度") catch {};
        self.popups[index].capture = .{ .owner = source.owner, .revision = source.revision, .inventory_conversation_id = source.inventory_conversation_id, .workspace = source.workspace };
        if (kind == .model) self.popups[index].anchor_width = self.buttons[index].globalRect().w;
        self.popups[index].widget.open.?.set(true);
        if (kind == .model) if (self.callbacks.models_opened) |opened| opened(self.callbacks.context);
        self.focus_pending = kind;
        self.execution_focus_pending = kind == .execution;
        self.popup_layout_dirty = true;
        self.cx.requestRedraw();
    }
    fn close(self: *View, kind: S.Kind, restore: bool) void {
        const popup = &self.popups[@backingInt(kind)];
        if (kind == .execution) {
            self.execution_focus_pending = false;
            if (self.retention_select.open) |open| open.set(false);
        }
        const was_open = popup.widget.open.?.peek();
        popup.widget.open.?.set(false);
        popup.capture = null;
        if (restore and was_open) self.cx.setFocus(self.buttons[@backingInt(kind)]);
    }
    fn capture(self: *View, kind: S.Kind) ?Capture {
        const popup = &self.popups[@backingInt(if (kind == .effort) S.Kind.model else kind)];
        if (!popup.widget.open.?.peek()) return null;
        const captured = popup.capture orelse return null;
        const source = if (self.source) |*source| &source.value else return null;
        if (!captured.owner.eql(source.owner) or captured.revision != source.revision) return null;
        if (self.clear_pending) return null;
        if (self.pending) |*pending| if (!captured.owner.eql(pending.value.owner) or captured.revision != pending.value.revision) return null;
        return captured;
    }
    fn findModel(self: *const View, key: ModelKey) ?Model {
        const source = if (self.source) |source| source.value else return null;
        for (source.models) |item| if (item.key.eql(key)) return item;
        return null;
    }
    fn currentModel(self: *const View) ?Model {
        const source = if (self.source) |source| source.value else return null;
        return self.findModel(source.current orelse return null);
    }
    fn attachmentAvailable(self: *const View, attachment: Attachment) bool {
        const source = if (self.source) |source| source.value else return false;
        if (!source.editable) return false;
        const allowed = switch (attachment) {
            .image => source.attachments.image,
            .local_text => source.attachments.local_text,
            .remote_file => source.attachments.remote_file,
        };
        if (!allowed) return false;
        // Capture remains available when the next model lacks vision. The
        // host preserves the image and explains why sending is blocked.
        return true;
    }
    fn revokeInventory(self: *View) void {
        const captured = self.capture(.permission) orelse return;
        const conversation_id = captured.inventory_conversation_id orelse return;
        self.emit(.permission, .{ .revoke_inventory = conversation_id });
    }
    fn emit(self: *View, kind: S.Kind, action: Action) void {
        const captured = self.capture(kind) orelse return;
        const source = &self.source.?.value;
        if (!source.editable and action != .revoke_inventory) return;
        if (action == .permission and action.permission == .auto and !source.allow_auto_permission) return;
        switch (action) {
            .swarm_mode => {},
            .revoke_inventory => |conversation_id| {
                if (!source.inventory_authorized or source.inventory_conversation_id == null or !source.inventory_conversation_id.?.eql(conversation_id)) return;
                if (self.pending) |pending| if (!pending.value.inventory_authorized or pending.value.inventory_conversation_id == null or !pending.value.inventory_conversation_id.?.eql(conversation_id)) return;
            },
            .model => |key| {
                const selected = self.findModel(key) orelse return;
                if (!selected.enabled) return;
            },
            .permission, .execution_mode, .session_retention => {},
            .compact_context => if (source.usage == null or !source.usage.?.can_compact) return,
            .cancel_compaction => if (source.usage == null or source.usage.?.compaction != .running) return,
            .effort => |value| {
                const selected = self.currentModel() orelse return;
                if (!selected.enabled or !selected.key.eql(value.model) or !selected.reasoning or !selected.efforts[@backingInt(value.value)]) return;
            },
            .thinking => |value| {
                const selected = self.currentModel() orelse return;
                if (!selected.enabled or !selected.key.eql(value.model) or !selected.reasoning or !selected.toggle) return;
            },
            .attachment => |attachment| if (!self.attachmentAvailable(attachment)) return,
            .choose_workspace => |ticket| {
                if (!WorkspaceTicket.same(ticket, source.workspace)) return;
                if (self.pending) |*pending| {
                    if (!pending.value.editable or !WorkspaceTicket.same(ticket, pending.value.workspace)) return;
                }
            },
        }
        self.callbacks.action(self.callbacks.context, .{ .owner = captured.owner, .revision = captured.revision, .action = action }) catch |err| {
            self.last_error = err;
            if (kind == .effort) self.model_title.setTextContent(self.cx.allocator, "无法保存，请重试") catch {};
            if (self.popups[@backingInt(kind)].title) |title| title.setTextContent(self.cx.allocator, "无法更新，请重试") catch {};
            return;
        };
        self.last_error = null;
        if (kind == .effort) self.model_title.setTextContent(self.cx.allocator, "模型与推理强度") catch {};
        switch (action) {
            .effort => |value| self.proposed_reasoning = .{ .effort = value.value },
            .thinking => |value| self.proposed_reasoning = if (value.enabled) .on else .off,
            else => {},
        }
        if (action == .compact_context or (kind != .effort and kind != .model and kind != .usage)) self.close(kind, true);
    }
    fn chooseReasoning(self: *View, index: usize) void {
        if (index >= self.reasoning_count) return;
        const selected = self.currentModel() orelse return;
        switch (self.reasoning_choices[index]) {
            .off => self.emit(.model, .{ .thinking = .{ .model = selected.key, .enabled = false } }),
            .on => self.emit(.model, .{ .thinking = .{ .model = selected.key, .enabled = true } }),
            .effort => |value| self.emit(.effort, .{ .effort = .{ .model = selected.key, .value = value } }),
        }
    }
    fn effortProposed(self: *View, raw: f32) void {
        if (!std.math.isFinite(raw) or self.reasoning_count == 0) return;
        const index: usize = @intFromFloat(@round(std.math.clamp(raw, 0, 4) * @as(f32, @floatFromInt(self.reasoning_count - 1)) / 4));
        const source = if (self.pending) |value| value.value else if (self.source) |value| value.value else return;
        const choice = self.reasoning_choices[index];
        if (self.proposed_reasoning) |proposed| {
            if (std.meta.eql(proposed, choice)) return;
        } else switch (choice) {
            .effort => |effort| if (source.effort == effort and source.thinking != false) return,
            .off => if (source.thinking == false) return,
            .on => if (source.thinking == true) return,
        }
        self.chooseReasoning(index);
    }
    fn sliderKey(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw orelse return .ignored));
        if (event != .key_down) return .ignored;
        const key = event.key_down.key;
        if (key != .left and key != .right and key != .home and key != .end) return .ignored;
        if (self.capture(.effort) == null or self.disabled[@backingInt(S.Kind.effort)].peek()) return .ignored;
        if (self.reasoning_count == 0) return .ignored;
        const current: i32 = @intFromFloat(@round(self.slider_value.peek() * @as(f32, @floatFromInt(self.reasoning_count - 1)) / 4));
        const last: i32 = @intCast(self.reasoning_count - 1);
        const next = if (key == .home) 0 else if (key == .end) last else std.math.clamp(current + @as(i32, if (key == .left) -1 else 1), 0, last);
        self.chooseReasoning(@intCast(next));
        return .stop;
    }
    const ProviderGroup = struct {
        view: *View,
        index: usize,
        fn toggle(self: *ProviderGroup) void {
            self.view.pending_provider = self.index;
            self.view.cx.requestRedraw();
        }
    };
    fn providerCollapsed(self: *View, id: []const u8) bool {
        for (self.collapsed_providers.items) |value| if (std.mem.eql(u8, value, id)) return true;
        return false;
    }
    fn toggleProvider(self: *View, index: usize) !void {
        const source = if (self.source) |*value| &value.value else return;
        if (index >= source.models.len) return;
        const id = source.models[index].key.provider_id;
        for (self.collapsed_providers.items, 0..) |value, i| if (std.mem.eql(u8, value, id)) {
            self.cx.allocator.free(self.collapsed_providers.orderedRemove(i));
            try self.filterModels();
            return;
        };
        const copy = try self.cx.allocator.dupe(u8, id);
        errdefer self.cx.allocator.free(copy);
        try self.collapsed_providers.append(self.cx.allocator, copy);
        try self.filterModels();
    }
    fn filterModels(self: *View) !void {
        self.filtered.clearRetainingCapacity();
        if (self.source) |*source| for (source.value.models, 0..) |_, index| {
            try self.filtered.append(self.cx.allocator, index);
        };
        self.model_rows.clearRetainingCapacity();
        var previous: ?[]const u8 = null;
        if (self.source) |source| for (self.filtered.items) |index| {
            const id = source.value.models[index].key.provider_id;
            if (previous == null or !std.mem.eql(u8, previous.?, id)) try self.model_rows.append(self.cx.allocator, .{ .index = index, .header = true });
            if (!self.providerCollapsed(id)) try self.model_rows.append(self.cx.allocator, .{ .index = index, .header = false });
            previous = id;
        };
        self.model_count.set(self.model_rows.items.len);
        self.model_version.set(self.model_version.peek() +| 1);
        self.popup_layout_dirty = true;
        self.model_empty.setDisplay(if (self.filtered.items.len == 0) .flex else .none);
        self.model_list.setDisplay(if (self.filtered.items.len == 0) .none else .flex);
        var available = false;
        if (self.source) |*value| for (value.value.models) |model| {
            available = available or model.enabled;
        };
        const status = if (self.source) |source| source.value.default_model_status else .setup;
        self.model_settings.setDisplay(if (!available and status == .setup and self.callbacks.open_settings != null) .flex else .none);
        try self.model_empty.setTextContent(self.cx.allocator, switch (status) {
            .loading => "正在加载模型…",
            .unavailable => "暂时无法加载模型",
            .setup => "暂无已配置模型",
        });
    }
    fn refreshModelBrand(self: *View, id: ?[]const u8) !void {
        const brand = @import("ai_brand.zig");
        var hash = std.hash.Wyhash.init(0);
        hash.update(id orelse "");
        std.hash.autoHash(&hash, S.theme.current().fg_1);
        std.hash.autoHash(&hash, S.theme.states().hover);
        if (self.model_brand_hash == hash.final()) return;
        const next = if (id) |name| try brand.mount(self.cx, brand.model(name), brand.basename(name), 16) else null;
        while (self.model_brand.children.items.len > 0) {
            const child = self.model_brand.children.items[0];
            self.cx.detachChild(self.model_brand, child);
            self.cx.destroyDetached(child);
        }
        if (next) |node| try self.model_brand.appendChild(self.cx.allocator, node);
        self.model_brand_hash = hash.final();
    }
    fn refresh(self: *View) !void {
        const colors = S.theme.current();
        const source = if (self.source) |*source| &source.value else null;
        const editable = if (source) |value| value.editable else false;
        const current = self.currentModel();
        var any_model = false;
        if (source) |value| for (value.models) |item| {
            any_model = any_model or item.enabled;
        };
        const has_workspace = source != null and source.?.workspace != null;
        self.workspace_row.setDisplay(if (has_workspace) .flex else .none);
        self.workspace_gap.setDisplay(if (has_workspace) .flex else .none);
        self.workspace_disabled.set(!has_workspace or !editable);
        var any_attachment = has_workspace and editable;
        for (attachment_kinds, 0..) |kind, index| {
            const enabled = self.attachmentAvailable(kind);
            self.attachment_disabled[index].set(!enabled);
            for (self.attachment_rows[index].children.items) |child| {
                if (child.getText() != null) child.setTextColor(if (enabled) colors.fg_1 else colors.fg_3);
                _ = child.setTint(if (enabled) colors.fg_2 else colors.fg_3);
            }
            any_attachment = any_attachment or enabled;
        }
        var any_effort = false;
        if (current) |item| for (item.efforts) |enabled| {
            any_effort = any_effort or enabled;
        };
        self.disabled[0].set(!any_attachment);
        const inventory_authorized = if (source) |value| value.inventory_authorized and value.inventory_conversation_id != null else false;
        self.disabled[1].set(!editable and !inventory_authorized);
        self.permission_disabled.set(!editable);
        self.permission_auto_disabled.set(!editable or !self.source.?.value.allow_auto_permission);
        self.inventory_revoke_disabled.set(!inventory_authorized);
        self.inventory_revoke.setDisplay(if (inventory_authorized) .flex else .none);
        self.disabled[5].set(!editable);
        self.disabled[2].set(!editable or (!any_model and self.callbacks.open_settings == null));
        self.reasoning_count = 0;
        if (current) |model| if (model.reasoning and model.enabled) {
            if (model.toggle) {
                self.reasoning_choices[self.reasoning_count] = .off;
                self.reasoning_count += 1;
            }
            for ([_]usize{ 5, 0, 1, 2, 3, 4, 6 }) |index| if (model.efforts[index]) {
                self.reasoning_choices[self.reasoning_count] = .{ .effort = @fromBackingInt(@intCast(index)) };
                self.reasoning_count += 1;
            };
            if (model.toggle and !any_effort) {
                self.reasoning_choices[self.reasoning_count] = .on;
                self.reasoning_count += 1;
            }
        };
        self.disabled[3].set(!editable or self.reasoning_count == 0);
        if (self.disabled[0].peek()) self.close(.attachment, false);
        if (self.disabled[1].peek()) self.close(.permission, false);
        if (self.disabled[2].peek()) self.close(.model, false);
        if (self.disabled[3].peek()) self.close(.effort, false);
        if (self.disabled[4].peek()) self.close(.usage, false);
        if (self.disabled[5].peek()) self.close(.execution, false);
        self.hover_style.set(S.hover());
        for (0..7) |index| {
            // Palette and data refreshes keep the measured layout until the
            // text or available width actually changes its budget.
            var style = self.button_styles[index].peek();
            style.background = S.theme.popupAction();
            self.button_styles[index].set(style);
            _ = self.icons[index].setTint(if (self.disabled[index].peek()) colors.fg_3 else colors.fg_2);
            if (self.labels[index]) |label_node| label_node.setTextColor(if (self.disabled[index].peek()) colors.fg_3 else colors.fg_2);
        }
        for (self.chevrons) |icon_node| _ = icon_node.setTint(colors.fg_2);
        try self.refreshExecution(source);
        try self.refreshMode(if (source) |value| value.swarm_mode else null, editable);
        const permission = if (source) |value| permissionLabel(value.permission) else "执行权限";
        try self.labels[1].?.setTextContent(self.cx.allocator, permission);
        if (source == null) self.selector_hints[1].?.set(permission) else try self.updateSelectorHint(1, "执行权限", permission);
        setAsset(self.icons[1], if (source != null and source.?.permission == .auto) "shield-check" else "hand", 12, if (editable) colors.fg_2 else colors.fg_3);
        const current_key = if (source) |value| value.current else null;
        const unavailable = current_key != null and (current == null or !current.?.enabled);
        const model_name = if (unavailable) "模型不可用" else if (current) |item| item.key.model_id else if (source) |value|
            if (value.model_selection_required) "未选择模型" else switch (value.default_model_status) {
                .loading => "加载模型中…",
                .unavailable => "模型暂不可用",
                .setup => "未配置模型",
            }
        else
            "选择模型";
        try self.refreshModelBrand(if (unavailable) null else if (current) |item| item.key.model_id else null);
        try self.labels[2].?.setTextContent(self.cx.allocator, model_name);
        try self.model_hint_label.setTextContent(self.cx.allocator, if (unavailable) current_key.?.model_id else model_name);
        var model_text = self.labels[2].?.getText().?;
        model_text.text_overflow = .ellipsis;
        self.labels[2].?.setText(model_text);
        if (self.buttons[2].behavior.interaction.a11y) |*attrs| attrs.label = self.labels[2].?.getText().?.content;
        for (0..2) |index| {
            const selected = source != null and @backingInt(source.?.permission) == index;
            self.permission_styles[index].set(S.option(32, selected));
            setAsset(self.permission_checks[index], if (selected) "check" else "circle", 14, colors.fg_2);
            if (self.permission_rows[index].behavior.interaction.a11y) |*attrs| attrs.selected = selected;
        }
        const effort = if (source) |value| value.effort orelse (if (current != null and current.?.enabled and current.?.reasoning and value.thinking != false) Effort.lowestSupported(current.?.efforts) else null) else null;
        const default_thinking = if (current) |m| m.thinking_default orelse false else false;
        const thinking_enabled = if (source) |value| value.thinking orelse default_thinking else default_thinking;
        self.effort_area.setDisplay(if (!self.disabled[3].peek()) .flex else .none);
        self.effort_name.setDisplay(.flex);
        const effort_text = if (current == null or !current.?.enabled) "模型未就绪" else if (!current.?.reasoning) "不支持推理" else if (current.?.toggle and !any_effort) (if (source.?.thinking == null and current.?.thinking_default == null) "模型默认" else if (thinking_enabled) "思考开" else "思考关") else if (!any_effort) "推理未开放" else if (effort) |value| if (current.?.efforts[@backingInt(value)]) effortLabel(value) else "档位不支持" else "模型默认";
        self.effort_title.setDisplay(if (!self.disabled[3].peek()) .flex else .none);
        try self.effort_name.setTextContent(self.cx.allocator, if (std.mem.eql(u8, effort_text, "模型默认")) "跟随模型默认" else if (current != null and current.?.enabled and current.?.reasoning and !current.?.toggle and !any_effort) "未开放思考开关或推理档位" else effort_text);
        try self.labels[3].?.setTextContent(self.cx.allocator, effort_text);
        self.model_has_effort = !unavailable and current != null and current.?.reasoning;
        if (self.buttons[2].behavior.interaction.a11y) |*attrs| attrs.value_text = if (self.model_has_effort) self.labels[3].?.getText().?.content else null;
        var selected_choice: ?usize = null;
        for (self.reasoning_choices[0..self.reasoning_count], 0..) |choice, index| {
            const selected = switch (choice) {
                .off => (source.?.thinking != null or current.?.thinking_default != null) and !thinking_enabled,
                .on => (source.?.thinking != null or current.?.thinking_default != null) and thinking_enabled,
                .effort => |value| effort != null and value == effort.? and (source.?.thinking == null or thinking_enabled),
            };
            if (selected) selected_choice = index;
        }
        self.slider_value.set(if (self.reasoning_count > 1) @as(f32, @floatFromInt(selected_choice orelse 0)) * 4 / @as(f32, @floatFromInt(self.reasoning_count - 1)) else 0);
        self.slider_thumb.setDisplay(if (selected_choice != null) .flex else .none);
        for (0..8) |index| {
            const visible = index < self.reasoning_count;
            self.effort_ticks[index].setDisplay(if (visible) .flex else .none);
            self.slider_markers[index].setDisplay(if (visible) .flex else .none);
            if (visible) {
                const choice = self.reasoning_choices[index];
                try self.effort_ticks[index].setTextContent(self.cx.allocator, switch (choice) {
                    .off => "关闭",
                    .on => "开启",
                    .effort => |value| effortLabel(value),
                });
                self.slider_markers[index].setStyleInline(self.cx.allocator, S.sliderTick(index, self.reasoning_count));
                self.effort_ticks[index].setStyleInline(self.cx.allocator, S.sliderLabel(index, self.reasoning_count));
            }
            self.effort_ticks[index].setTextColor(colors.fg_2);
        }
        self.slider_track.setBackground(S.sliderTrackInk());
        self.slider_thumb.setStyleInline(self.cx.allocator, S.sliderThumb());
        self.effort_title.setTextColor(colors.fg_2);
        self.effort_name.setTextColor(if (selected_choice != null) colors.accent_ink else colors.fg_2);
        if (self.buttons[3].behavior.interaction.a11y) |*attrs| attrs.label = self.effort_name.getText().?.content;
    }
    fn refreshUsageBadge(self: *View) !void {
        const source = if (self.source) |*value| &value.value else null;
        self.disabled[4].set(source == null or source.?.usage == null);
        if (self.disabled[4].peek()) self.close(.usage, false);
        var buffer: [64]u8 = undefined;
        const usage = if (source) |value| value.usage else null;
        const badge_text = if (usage) |value| try percentText(&buffer, value) else "—";
        try self.labels[4].?.setTextContent(self.cx.allocator, badge_text);
        try self.updateSelectorHint(4, "上下文与来源", if (usage != null) badge_text else "暂无用量");
        self.ring.markRenderDirty();
    }
    fn refreshUsage(self: *View) !void {
        while (self.usage_body.children.items.len != 0) {
            const node = self.usage_body.children.items[0];
            self.cx.detachChild(self.usage_body, node);
            self.cx.destroyDetached(node);
        }
        if (self.usage_scope) |old| old.dispose();
        self.usage_scope = try self.scope.childScope();
        const source = if (self.source) |source| source.value else return;
        const usage = source.usage orelse return;
        var buffer: [192]u8 = undefined;
        const summary = try ui.box(self.cx, S.usageRow(), .{});
        summary.meta.ownership.meta.test_id = "ai.usage.summary";
        _ = try self.label(summary, "当前占用", S.text(11, 400, 18, true), S.label(64, 18));
        var percent_buffer: [24]u8 = undefined;
        _ = try self.label(summary, try percentText(&percent_buffer, usage), S.text(11.5, 500, 18, false), S.label(34, 18));
        try summary.appendChild(self.cx.allocator, try ui.spacer(self.cx));
        var used_buffer: [24]u8 = undefined;
        var limit_buffer: [24]u8 = undefined;
        var total_style = S.text(11.5, 500, 18, false);
        total_style.text_align = .end;
        _ = try self.label(summary, try std.fmt.bufPrint(&buffer, "{s}{s} / {s}", .{ if (usage.estimated) "~" else "", try tokenText(&used_buffer, usage.used_tokens), try tokenText(&limit_buffer, usage.limit_tokens) }), total_style, S.label(112, 18));
        try self.usage_body.appendChild(self.cx.allocator, summary);
        const track_row = try ui.box(self.cx, S.usageTrackRow(), .{});
        const track = try ui.box(self.cx, S.usageTrack(), .{});
        track.meta.ownership.meta.test_id = "ai.usage.track";
        var remaining: f32 = 1;
        for (usage.parts, 0..) |part, index| {
            const ratio = @min(remaining, @as(f32, @floatFromInt(part.tokens)) / @as(f32, @floatFromInt(usage.limit_tokens)));
            if (ratio <= 0) continue;
            const segment = try ui.box(self.cx, S.usageSegment(ratio, if (part.kind) |kind| @backingInt(kind) else index), .{});
            segment.meta.ownership.meta.test_id = "ai.usage.part.segment";
            try track.appendChild(self.cx.allocator, segment);
            remaining -= ratio;
        }
        try track_row.appendChild(self.cx.allocator, track);
        const running = usage.compaction == .running;
        const action_label: []const u8 = if (running) "取消压缩" else switch (usage.compaction) {
            .failed => "压缩失败，点击重试",
            .cancelled => "已取消压缩，点击重新压缩",
            .succeeded => if (usage.can_compact) "上下文已压缩，点击再次压缩" else "上下文已压缩",
            else => if (usage.can_compact) "压缩上下文" else "当前无可压缩的历史上下文",
        };
        const choice = try self.usage_scope.?.createState(Choice, .{ .view = self, .kind = .usage, .action = if (running) .cancel_compaction else .compact_context });
        const disabled = try self.usage_scope.?.createSignal(bool, !running and !usage.can_compact);
        const button = try ui.widgets.Button(.{ .a11y_label = action_label, .icon_only = true, .icon_asset = if (running) ui.icons.x else ui.icons.get("minimize-2").?, .icon_size = @as(f32, 16), .icon_tint = S.theme.current().accent_ink, .variant = .ghost, .disabled = disabled, .base_style = S.compactionButton(), .hover_style = S.hover(), .on_click = self.cx.on(Choice, choice, Choice.choose) }).mount(self.usage_scope.?, self.cx);
        button.meta.ownership.meta.test_id = if (running) "ai.usage.compaction.cancel" else "ai.usage.compaction.start";
        const hint = try ui.widgets.Tooltip(.{ .text = action_label, .open_delay_ms = 450 }).mount(self.usage_scope.?, self.cx);
        try hint.trigger.appendChild(self.cx.allocator, button);
        try track_row.appendChild(self.cx.allocator, hint.wrapper);
        try self.usage_body.appendChild(self.cx.allocator, track_row);
        var value_style = S.text(11, 400, 18, false);
        value_style.text_align = .end;
        for (usage.parts, 0..) |part, index| {
            const row = try ui.box(self.cx, S.usageRow(), .{});
            row.meta.ownership.meta.test_id = "ai.usage.part.row";
            try row.appendChild(self.cx.allocator, try ui.box(self.cx, S.usageSwatch(if (part.kind) |kind| @backingInt(kind) else index), .{}));
            _ = try self.label(row, part.name, S.text(11, 400, 18, true), S.flexibleLabel(18));
            const value = try self.label(row, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ if (part.tokens != 0 and (part.estimated orelse usage.estimated)) "~" else "", try tokenText(&used_buffer, part.tokens) }), value_style, S.label(64, 18));
            value.meta.ownership.meta.test_id = "ai.usage.part.value";
            try self.usage_body.appendChild(self.cx.allocator, row);
        }
        if (usage.skill_catalog.incomplete()) {
            const row = try ui.box(self.cx, S.usageRow(), .{});
            row.meta.ownership.meta.test_id = "ai.usage.skill_catalog";
            _ = try self.label(row, "技能目录", S.text(11, 400, 18, true), S.label(64, 18));
            const status = usage.skill_catalog;
            const detail = if (status.shortened == 0)
                try std.fmt.bufPrint(&buffer, "{d} 项未列出", .{status.omitted})
            else if (status.omitted == 0)
                try std.fmt.bufPrint(&buffer, "{d} 条描述已截断", .{status.shortened})
            else
                try std.fmt.bufPrint(&buffer, "{d} 条描述已截断 · {d} 项未列出", .{ status.shortened, status.omitted });
            _ = try self.label(row, detail, value_style, S.flexibleLabel(18));
            try self.usage_body.appendChild(self.cx.allocator, row);
        }
        if (usage.measured_input) |measured| {
            const reference = try ui.box(self.cx, S.usageRow(), .{});
            reference.meta.ownership.meta.test_id = "ai.usage.measured";
            _ = try self.label(reference, "上次请求输入（实测）", S.text(11, 400, 18, true), S.flexibleLabel(18));
            _ = try self.label(reference, try tokenText(&used_buffer, measured), value_style, S.label(64, 18));
            try self.usage_body.appendChild(self.cx.allocator, reference);
        }
        const desired_height = S.usageHeight(usage.rowCount(), self.cx.viewport.height);
        self.popups[@backingInt(S.Kind.usage)].widget.chrome.setStyleInline(self.cx.allocator, .{ .height = .{ .px = desired_height }, .min_height = desired_height, .max_height = desired_height });
    }
    fn applyToolbarLayout(self: *View, row_width: f32) bool {
        const cx = self.cx;
        const usage_text = S.selectorTextWidth(cx, self.labels[4].?.getText().?.content);
        const execution_text = S.selectorTextWidth(cx, self.labels[5].?.getText().?.content);
        const model_text = self.labels[2].?.getText().?;
        const model_width = cx.text.measureTextWidth(model_text.content, model_text.font_size, model_text.font_weight, false);
        const plan = S.toolbarLayout(row_width, .{
            .model = @ceil(model_width),
            .effort = if (self.model_has_effort) S.selectorTextWidth(cx, self.labels[3].?.getText().?.content) else 0,
            .execution = execution_text,
            .usage = usage_text,
            .branded = self.model_brand.children.items.len != 0,
            .mode_visible = self.source != null and self.source.?.value.swarm_mode != null,
        });
        self.model_truncated.set(model_width > plan.model_name);
        if (self.toolbar_layout) |previous| if (std.meta.eql(previous, plan)) return false;
        self.toolbar_layout = plan;
        if (self.root.style.gap != plan.gap) self.root.setStyleInline(cx.allocator, .{ .gap = plan.gap });

        const compact = plan.compact_controls;
        self.setToolbarChip(1, compact, S.permission_width);
        self.chevrons[0].setDisplay(if (compact) .none else .flex);
        self.icons[1].setStyleInline(cx.allocator, if (compact)
            .{ .position = .relative, .inset = .{}, .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 }
        else
            S.chipIcon(.permission));

        self.button_styles[4].set(S.chip(plan.usage, 8));
        self.labels[4].?.setStyleInline(cx.allocator, S.toolbarLabel(usage_text));
        self.setToolbarChip(5, compact, plan.execution);
        self.labels[5].?.setStyleInline(cx.allocator, S.toolbarLabel(execution_text));
        const execution_children = self.buttons[5].children.items;
        execution_children[execution_children.len - 1].setDisplay(if (compact) .none else .flex);

        self.button_styles[6].set(S.modeChip(compact));
        self.buttons[6].setStyleInline(cx.allocator, .{ .justify = if (compact) .center else .start });
        self.labels[6].?.setDisplay(if (compact) .none else .flex);
        self.mode_chevron.setDisplay(if (compact) .none else .flex);

        self.button_styles[2].set(S.chip(plan.modelWidth(), 8));
        self.model_brand.setDisplay(if (plan.show_brand) .flex else .none);
        self.labels[2].?.setStyleInline(cx.allocator, S.toolbarLabel(plan.model_name));
        self.labels[3].?.setDisplay(if (plan.effort > 0) .flex else .none);
        if (plan.effort > 0) self.labels[3].?.setStyleInline(cx.allocator, S.toolbarLabel(plan.effort));
        return true;
    }

    fn setToolbarChip(self: *View, index: usize, compact: bool, width: f32) void {
        self.button_styles[index].set(if (compact) S.iconButton(8) else S.chip(width, 8));
        self.buttons[index].setStyleInline(self.cx.allocator, .{ .justify = if (compact) .center else .start });
        self.labels[index].?.setDisplay(if (compact) .none else .flex);
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        var parent: ?*ui.Node = self.root;
        while (parent) |node| : (parent = node.parent) if (node.style.display == .none) {
            self.dismiss();
            // Release a revoked snapshot even while hidden. Retain the clear
            // flag so reopening still repaints the empty projection once.
            if (self.clear_pending) if (self.source) |*old| {
                old.deinit();
                self.source = null;
            };
            return .done;
        };
        self.flush() catch {};
        // Send and Stop share one 28px slot; changing state swaps the visible
        // control in place instead of widening the composer.
        var slot_changed = false;
        const actions_width = S.trailing_width;
        if (self.trailing.style.width != .px or self.trailing.style.width.px != actions_width) {
            self.trailing.setStyleInline(self.cx.allocator, .{ .width = .{ .px = actions_width } });
            slot_changed = true;
        }
        for (self.trailing.children.items) |button| {
            if (button.style.position != .absolute or button.style.ext == null or button.style.ext.?.inset.left != .px or button.style.ext.?.inset.left.px != 0) {
                button.setStyleInline(self.cx.allocator, .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } }, .width = .{ .px = actions_width }, .height = .{ .px = 28 }, .min_width = actions_width, .min_height = 28, .flex_shrink = 0 });
                slot_changed = true;
            }
        }
        if (slot_changed) return .needs_layout;
        if (self.interaction_active) return .done;
        const row_width = self.root.globalRect().w;
        if (row_width <= 0) return .done;
        if (self.applyToolbarLayout(row_width)) return .needs_layout;
        for (self.trailing.children.items) |button| {
            const id = button.meta.ownership.meta.test_id orelse continue;
            if ((!std.mem.eql(u8, id, "ai.send") and !std.mem.eql(u8, id, "ai.stop")) or button.getOpacity() == 0) continue;
            const hovered = if (self.cx.hovered_node) |node| node == button or node.isDescendantOf(button) else false;
            button.setBackground(if (hovered) S.theme.states().hover else S.theme.popupAction());
            if (!std.mem.eql(u8, id, "ai.send")) continue;
            const disabled = if (button.behavior.interaction.a11y) |attrs| attrs.disabled else false;
            button.setOpacityRaw(if (disabled) 0.45 else 1);
            for (button.children.items) |child| {
                if (child.getIcon() != null) _ = child.setTint(if (disabled) S.theme.current().fg_2 else S.theme.current().fg_1);
            }
        }
        if (self.followup_send) |button| {
            const disabled = if (button.behavior.interaction.a11y) |attrs| attrs.disabled else false;
            const hovered = if (self.cx.hovered_node) |node| node == button or node.isDescendantOf(button) else false;
            button.setBackground(if (hovered) S.theme.states().hover else S.theme.popupAction());
            button.setOpacityRaw(if (disabled) 0.45 else 1);
            for (button.children.items) |child| if (child.getIcon() != null) {
                _ = child.setTint(if (disabled) S.theme.current().fg_2 else S.theme.current().fg_1);
            };
        }
        if (self.focus_pending) |kind| {
            self.focus_pending = null;
            const node = switch (kind) {
                .model => firstFocusableModelOption(self.model_list) orelse if (self.model_settings.style.display != .none) self.model_settings else self.model_list,
                .permission => if (self.source != null and !self.source.?.value.editable and self.source.?.value.inventory_authorized and self.source.?.value.inventory_conversation_id != null) self.inventory_revoke else self.permission_rows[if (self.source) |source| @backingInt(source.value.permission) else 0],
                .effort => self.slider.wrapper,
                .attachment => if (firstEnabled(self.attachment_disabled)) |index| self.attachment_rows[index] else self.workspace_row,
                .usage => self.buttons[4],
                .mode => self.mode_rows[@backingInt(self.swarm_mode)],
                .execution => self.execution_rows[if (self.source) |source| @as(usize, @intCast(@backingInt(source.value.execution_mode_override orelse source.value.global_execution_mode))) else 0],
            };
            self.cx.setFocus(node);
        }
        const execution_open = self.popups[@backingInt(S.Kind.execution)].widget.open.?.peek();
        if (execution_open and !self.execution_open_seen) self.execution_focus_pending = true;
        self.execution_open_seen = execution_open;
        if (self.execution_focus_pending and execution_open) {
            const viewport = self.execution_scroll.container.globalRect();
            // Popover first lays out its natural content, then applies the
            // viewport-constrained panel. Scroll only after that final geometry.
            const panel_height = S.panel(.execution, self.cx.viewport).height.?.px;
            const chrome_height = self.popups[@backingInt(S.Kind.execution)].widget.chrome.globalRect().h;
            if (@abs(chrome_height - panel_height) <= 0.5 and viewport.h <= panel_height and viewport.h > 0 and self.execution_scroll.state.viewport_height > 0 and @abs(self.execution_scroll.state.viewport_height - viewport.h) <= 0.5) {
                const selected: usize = if (self.source) |source| @as(usize, @intCast(@backingInt(source.value.execution_mode_override orelse source.value.global_execution_mode))) else 0;
                const node = self.execution_rows[selected];
                const target = node.globalRect();
                const content = self.execution_scroll.content.globalRect();
                const before = self.execution_scroll.state.scroll_y;
                ui.widgets.scrollRectIntoView(self.execution_scroll.state, self.execution_scroll.content, @max(0, target.y - content.y - 1), target.h + 2, .nearest);
                self.execution_focus_pending = false;
                self.cx.setFocus(node);
                if (before != self.execution_scroll.state.scroll_y) return .needs_layout;
            } else self.cx.scheduleRedrawAfterNs(16 * 1000000);
        }
        return .done;
    }
    fn label(self: *View, parent: *ui.Node, text_value: []const u8, style: ui.TextStyle, box: ui.BoxStyle) !*ui.Node {
        var label_style = style;
        label_style.text_overflow = .clip;
        const node = try ui.text(self.cx, "", label_style);
        try node.setTextContent(self.cx.allocator, text_value);
        node.setStyleInline(self.cx.allocator, box);
        try parent.appendChild(self.cx.allocator, node);
        return node;
    }
    fn drawRing(ctx: ui.DrawContext, raw: ?*anyopaque) anyerror!void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        const dl = ctx.display_list orelse return;
        const header = ctx.display_header orelse return;
        try dl.append(.{ .arc = .{ .header = header, .cx = 4, .cy = 4, .outer_radius = 4, .stroke_width = 1, .start_angle = 0, .end_angle = std.math.tau, .color = S.theme.current().fg_3 } });
        const source = if (self.source) |source| source.value else return;
        const usage = source.usage orelse return;
        const ratio = @min(1, @as(f32, @floatFromInt(usage.used_tokens)) / @as(f32, @floatFromInt(usage.limit_tokens)));
        if (ratio > 0) try dl.append(.{ .arc = .{ .header = header, .cx = 4, .cy = 4, .outer_radius = 4, .stroke_width = 1, .start_angle = -std.math.pi / 2.0, .end_angle = -std.math.pi / 2.0 + std.math.tau * ratio, .color = S.theme.current().accent } });
    }
    fn release(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        if (self.source) |*source| source.deinit();
        if (self.pending) |*pending| pending.deinit();
        self.filtered.deinit(self.cx.allocator);
        self.model_rows.deinit(self.cx.allocator);
        for (self.collapsed_providers.items) |id| self.cx.allocator.free(id);
        self.collapsed_providers.deinit(self.cx.allocator);
    }
    fn releaseFocus(self: *View) void {
        const focused = self.cx.focus_manager.current_focus orelse return;
        if (focused.isDescendantOf(self.root)) {
            self.cx.clearFocus();
            return;
        }
        for (self.popups[0..self.popup_count]) |popup| if (focused.isDescendantOf(popup.widget.chrome)) {
            self.cx.clearFocus();
            return;
        };
    }
};
fn firstEnabled(disabled: [attachment_kinds.len]*ui.Signal(bool)) ?usize {
    for (disabled, 0..) |signal, index| if (!signal.peek()) return index;
    return null;
}
fn firstFocusableModelOption(node: *ui.Node) ?*ui.Node {
    if (node.style.display == .none) return null;
    if (node.meta.ownership.meta.test_id) |id| {
        if (std.mem.eql(u8, id, "ai.model.option") and node.behavior.interaction.focusable) return node;
    }
    for (node.children.items) |child| {
        if (firstFocusableModelOption(child)) |found| return found;
    }
    return null;
}
fn setAsset(node: *ui.Node, name: []const u8, size: f32, tint: ui.Color) void {
    const asset = ui.icons.get(name) orelse return;
    if (asset.icon_id) |id| if (asset.pickRep(size)) |rep| node.setIcon(.{ .icon_id = id, .rep = rep, .tint = tint });
}
fn percentage(value: Usage) u64 {
    return @intFromFloat(@min(999, @floor(@as(f64, @floatFromInt(value.used_tokens)) * 100 / @as(f64, @floatFromInt(value.limit_tokens)))));
}
fn optionalKeyEql(first: ?ModelKey, second: ?ModelKey) bool {
    if (first) |key| return if (second) |other| key.eql(other) else false;
    return second == null;
}
fn controlsEql(first: Projection, second: Projection) bool {
    var one = first;
    var two = second;
    one.usage = null;
    two.usage = null;
    return projectionEql(one, two);
}
fn projectionEql(first: Projection, second: Projection) bool {
    return first.owner.eql(second.owner) and first.revision == second.revision and first.config_hash == second.config_hash and optionalKeyEql(first.current, second.current) and first.model_selection_required == second.model_selection_required and first.default_model_status == second.default_model_status and first.permission == second.permission and first.allow_auto_permission == second.allow_auto_permission and first.global_execution_mode == second.global_execution_mode and first.global_session_retention == second.global_session_retention and first.execution_mode_override == second.execution_mode_override and first.session_retention_override == second.session_retention_override and first.effort == second.effort and first.thinking == second.thinking and std.meta.eql(first.attachments, second.attachments) and WorkspaceTicket.same(first.workspace, second.workspace) and first.editable == second.editable and first.swarm_mode == second.swarm_mode and first.inventory_authorized == second.inventory_authorized and std.meta.eql(first.inventory_conversation_id, second.inventory_conversation_id) and usageEql(first.usage, second.usage);
}
fn usageEql(first: ?Usage, second: ?Usage) bool {
    const one = first orelse return second == null;
    const two = second orelse return false;
    if (one.compaction_before != two.compaction_before or one.compaction_after != two.compaction_after or one.compaction != two.compaction or one.can_compact != two.can_compact or one.used_tokens != two.used_tokens or one.limit_tokens != two.limit_tokens or one.estimated != two.estimated or one.measured_input != two.measured_input or one.request_tokens != two.request_tokens or one.redacted != two.redacted or one.parts.len != two.parts.len) return false;
    if (!std.meta.eql(one.skill_catalog, two.skill_catalog)) return false;
    for (one.parts, two.parts) |left, right| if (left.tokens != right.tokens or left.estimated != right.estimated or left.kind != right.kind or !std.mem.eql(u8, left.name, right.name)) return false;
    return true;
}
fn prepareCustomButton(button: *ui.Node, justify: ui.JustifyContent, allocator: std.mem.Allocator) void {
    // A label-less native Button retains an empty content slot. Hide that
    // slot before adding the custom row, preserving its scope and behavior.
    for (button.children.items) |child| child.setDisplay(.none);
    // Custom labels/icons already use fg_3 for unavailable choices. Keep those
    // explanations readable instead of fading them a second time as a subtree.
    // Disabled Button events and accessibility state remain owned by the widget.
    button.setStyleInline(allocator, .{ .justify = justify, .opacity = 1 });
}
fn suppressPointerFocusSurface(node: *ui.Node) void {
    if (node.meta.per_frame.hooks.slots.focus_ring_anim) |raw| {
        const state: *ui.hooks.FocusRingAnimState = @ptrCast(@alignCast(raw));
        state.surface_cx = null;
        state.focus_width = 0;
        state.focus_color = ui.Color.TRANSPARENT;
    }
}
fn repaint(node: *ui.Node, old: S.theme.Colors) void {
    node.setBackground(remap(node.getBackground(), old));
    if (node.getText()) |text_value| node.setTextColor(S.theme.remapUiInk(text_value.color, old));
    if (node.getIcon()) |icon| _ = node.setTint(S.theme.remapUiInk(icon.tint, old));
    for (node.children.items) |child| repaint(child, old);
}
fn remap(value: ui.Color, old: S.theme.Colors) ui.Color {
    const next = S.theme.current();
    if (S.theme.remapUiSurface(value, old)) |surface| return surface;
    inline for (@typeInfo(S.theme.Colors).@"struct".field_names) |field| if (ui.Color.eql(value, @field(old, field))) return @field(next, field);
    return value;
}

fn percentText(buffer: []u8, usage: Usage) ![]const u8 {
    if (usage.used_tokens > 0 and percentage(usage) == 0) return "<1%";
    return std.fmt.bufPrint(buffer, "{d}%", .{percentage(usage)});
}
const tokenText = @import("ai_token_count.zig").format;

test "composer readiness matches an unauthenticated local gateway without enabling remote endpoints" {
    var models = [_]config.AiModel{.{ .id = "local-model", .context_window = 8192, .default = true }};
    var providers = [_]config.AiProvider{.{ .name = "local", .kind = .openai_compat, .enabled = true, .endpoint = "http://127.0.0.1:3425/v1/chat/completions", .model_count = 1, .models = &models }};
    var local = try Owned.init(std.testing.allocator, .{ .owner = .{ .session = 1 }, .revision = 1, .providers = &providers });
    defer local.arena.deinit();
    try std.testing.expect(local.value.models[0].enabled);
    providers[0].endpoint = "https://example.test/v1/chat/completions";
    var remote = try Owned.init(std.testing.allocator, .{ .owner = .{ .session = 1 }, .revision = 2, .providers = &providers });
    defer remote.arena.deinit();
    try std.testing.expect(!remote.value.models[0].enabled);
}
