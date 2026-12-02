//! Standalone AI workspace page shell: conversation rail, AI content slot,
//! composer slot and a collapsible workspace/child inspection rail.
//! The module owns presentation and view state only; every action is reported
//! through Callbacks so the host can keep business state authoritative.
const std = @import("std");
const ui = @import("ui");
const T = @import("app_theme.zig");
const S = @import("ai_workspace_shell_styles.zig");
const SidebarHeader = @import("sidebar_header.zig");
const file_icons = @import("file_workspace_icons.zig");
const TextureBackend = @import("../host/frame_texture_sink.zig").Backend;

pub const InspectorTab = enum { files, members, board, graph, rounds };
pub const PreviewMode = enum { diff, source };
pub const FileKind = enum { file, directory, symlink };

pub const Conversation = struct {
    id: []const u8,
    title: []const u8,
    subtitle: []const u8 = "",
    selected: bool = false,
    pinned: bool = false,
    can_pin: bool = false,
    can_fork: bool = false,
    unsaved: bool = false,
    can_delete: bool = false,
};

pub const FileRow = struct {
    path: []const u8,
    name: []const u8 = "",
    depth: u16 = 0,
    kind: FileKind = .file,
    expanded: bool = false,
    added: u32 = 0,
    removed: u32 = 0,
    selected: bool = false,
};

pub const FilePreview = struct {
    file_name: []const u8 = "",
    path: []const u8 = "",
    diff: []const u8 = "",
    source: []const u8 = "",
};

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    show_history: ?*const fn (?*anyopaque) void = null,
    new_chat: ?*const fn (?*anyopaque) void = null,
    select_conversation: ?*const fn (?*anyopaque, []const u8) void = null,
    pin_conversation: ?*const fn (?*anyopaque, []const u8, bool) void = null,
    fork_conversation: ?*const fn (?*anyopaque, []const u8) void = null,
    delete_conversation: ?*const fn (?*anyopaque, []const u8) void = null,
    toggle_left_rail: ?*const fn (?*anyopaque, bool) void = null,
    toggle_inspector: ?*const fn (?*anyopaque, bool) void = null,
    select_inspector_tab: ?*const fn (?*anyopaque, InspectorTab) void = null,
    choose_workspace: ?*const fn (?*anyopaque) void = null,
    refresh_files: ?*const fn (?*anyopaque) void = null,
    refresh_preview: ?*const fn (?*anyopaque) void = null,
    close_preview: ?*const fn (?*anyopaque) void = null,
    select_file: ?*const fn (?*anyopaque, []const u8) void = null,
    insert_file_reference: ?*const fn (?*anyopaque, []const u8) void = null,
    choose_preview_mode: ?*const fn (?*anyopaque, PreviewMode) void = null,
    close_inspector: ?*const fn (?*anyopaque) void = null,
    search_changed: ?*const fn (?*anyopaque, []const u8) void = null,
};

pub const Config = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    /// Container that receives the retained page root.
    parent: ?*ui.Node = null,
    /// Alias for parent; either mount slot field is accepted.
    slot: ?*ui.Node = null,
    title: []const u8 = "新对话",
    scope_badge: []const u8 = "独立 AI · 读取选定会话",
    workspace_name: []const u8 = "ZeroWork",
    sessions: []const Conversation = &.{},
    files: []const FileRow = &.{},
    files_unavailable_reason: ?[]const u8 = null,
    preview_texture_backend: ?TextureBackend = null,
    preview_reference_requires_approval: bool = false,
    preview: FilePreview = .{},
    inspector_tab: InspectorTab = .files,
    inspector_open: bool = false,
    left_collapsed: bool = false,
    /// Full-window hosts reserve the native traffic-light strip here; workspace
    /// content mounts already sit below the shell title bar and leave this zero.
    top_inset: f32 = 0,
    left_inset: f32 = 0,
    callbacks: Callbacks = .{},
};

const StoredConversation = struct {
    id: []u8,
    title: []u8,
    subtitle: []u8,
    selected: bool,
    pinned: bool,
    can_pin: bool,
    can_fork: bool,
    unsaved: bool,
    can_delete: bool,
};

const StoredFile = struct {
    path: []u8,
    name: []u8,
    depth: u16,
    kind: FileKind,
    expanded: bool,
    added: u32,
    removed: u32,
    selected: bool,
};

const SessionRowState = struct {
    view: *View,
    id: []const u8,
    index: usize,
    test_id: [72]u8 = undefined,
    pin_id: [72]u8 = undefined,
    fork_id: [72]u8 = undefined,
    delete_id: [72]u8 = undefined,
    pinned: bool,

    fn togglePin(self: *SessionRowState) void {
        if (self.view.callbacks.pin_conversation) |callback| callback(self.view.callbacks.context, self.id, !self.pinned);
    }

    fn requestFork(self: *SessionRowState) void {
        if (self.view.callbacks.fork_conversation) |callback| callback(self.view.callbacks.context, self.id);
    }

    fn requestDelete(self: *SessionRowState) void {
        if (self.view.callbacks.delete_conversation) |callback| callback(self.view.callbacks.context, self.id);
    }

    fn select(self: *SessionRowState) void {
        selectConversation(self.view, self.id);
    }
};

const FileRowState = struct {
    view: *View,
    path: []const u8,
    index: usize,
    test_id: [72]u8 = undefined,

    fn select(self: *FileRowState) void {
        selectFile(self.view, self.path);
    }
};

const TabClick = struct {
    view: *View,
    tab: InspectorTab,

    fn choose(self: *TabClick) void {
        activateTab(self.view, self.tab, true);
    }
};

const PreviewModeClick = struct {
    view: *View,
    mode: PreviewMode,

    fn choose(self: *PreviewModeClick) void {
        if (self.view.callbacks.choose_preview_mode) |choose_mode|
            return choose_mode(self.view.callbacks.context, self.mode);
        set_preview_mode(self.view, self.mode);
    }
};

pub const MountConfig = Config;

pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    callbacks: Callbacks,

    root: *ui.Node = undefined,
    left_rail: *ui.Node = undefined,
    shared_header: *SidebarHeader.View = undefined,
    workspace_rail_host: ?*ui.Node = null,
    new_chat_button: *ui.Node = undefined,
    collapse_button: *ui.Node = undefined,
    expand_button: *ui.Node = undefined,
    history_button: ?*ui.Node = null,
    search_value: *ui.Signal([]const u8) = undefined,
    search_input: ui.widgets.input.InputResult = undefined,
    session_scroll: ui.widgets.ScrollAreaResult = undefined,
    session_list: *ui.Node = undefined,
    list_scope: ?*ui.Scope = null,
    selected_id: *ui.Signal(?[]const u8) = undefined,
    sessions: std.ArrayList(StoredConversation) = .empty,
    search_text: []u8 = &.{},

    center: *ui.Node = undefined,
    center_slot: *ui.Node = undefined,
    composer_slot: *ui.Node = undefined,
    title_node: *ui.Node = undefined,
    scope_badge_node: *ui.Node = undefined,
    workspace_name_node: *ui.Node = undefined,
    inspector_toggle_style: *ui.Signal(ui.BoxStyle) = undefined,
    inspector_toggle: *ui.Node = undefined,

    inspector_root: *ui.Node = undefined,
    inspector_resize: *ui.Node = undefined,
    inspector_preferred_width: f32 = S.inspector_width,
    inspector_drag_start: f32 = S.inspector_width,
    inspector_drag_restore: f32 = S.inspector_width,
    inspector_body: *ui.Node = undefined,
    tab_buttons: [5]*ui.Node = undefined,
    tab_styles: [5]*ui.Signal(ui.BoxStyle) = undefined,
    tab_pages: [5]*ui.Node = undefined,
    /// Empty-state placeholder inside each hostable page (members/board/graph/
    /// rounds); hidden while a real view is attached.
    inspector_empty_states: [5]?*ui.Node = .{ null, null, null, null, null },
    /// Real page views attached by the host through set_inspector_host.
    inspector_hosts: [5]?*ui.Node = .{ null, null, null, null, null },
    close_button: *ui.Node = undefined,

    files_page: *ui.Node = undefined,
    file_scroll: ui.widgets.ScrollAreaResult = undefined,
    file_list: *ui.Node = undefined,
    file_scope: ?*ui.Scope = null,
    files: std.ArrayList(StoredFile) = .empty,
    files_available: bool = true,
    files_notice: ?*ui.Node = null,
    workspace_picker: *ui.Node = undefined,
    workspace_can_choose: bool = false,
    refresh_files_button: ?*ui.Node = null,
    file_tree_tools: ?*ui.Node = null,
    file_tree_status: *ui.Node = undefined,
    selected_file: *ui.Signal(?[]const u8) = undefined,

    preview_box: *ui.Node = undefined,
    preview_grip: *ui.Node = undefined,
    preview_close: *ui.Node = undefined,
    preview_refresh: ?*ui.Node = null,
    preview_status: *ui.Node = undefined,
    preview_visible: bool = true,
    preview_height: f32 = S.preview_default_height,
    preview_drag_start: f32 = S.preview_default_height,
    preview_title: *ui.Node = undefined,
    preview_diff_status: *ui.Node = undefined,
    preview_diff_available: bool = false,
    preview_insert: ?*ui.Node = null,
    preview_reference_requires_approval: bool = false,
    preview_reference_available: bool = false,
    preview_placeholder: *ui.Node = undefined,
    preview_scroll: ui.widgets.ScrollAreaResult = undefined,
    preview_gutter: *ui.Node = undefined,
    preview_code: *ui.Node = undefined,
    preview_image_frame: *ui.Node = undefined,
    preview_image: *ui.Node = undefined,
    preview_texture_backend: ?TextureBackend = null,
    preview_texture: ?u32 = null,
    preview_image_size: struct { width: f32 = 0, height: f32 = 0 } = .{},
    preview_mode_styles: [2]*ui.Signal(ui.BoxStyle) = undefined,
    preview_mode_buttons: [2]*ui.Node = undefined,
    preview_name: []u8 = &.{},
    preview_path: []u8 = &.{},
    preview_diff: []u8 = &.{},
    preview_source: []u8 = &.{},
    preview_mode: PreviewMode = .diff,

    active_tab: InspectorTab = .files,
    left_collapsed: bool = false,
    inspector_open: bool = false,
    compact: bool = false,
    /// Filtering rebuilds rows from a text-input callback, so it waits for the
    /// next layout pass instead of freeing siblings mid-event.
    sessions_rebuild_pending: bool = false,
};

pub fn mount(config: Config) !*View {
    const cx = config.cx;
    const scope = config.scope;
    const self = try scope.createState(View, .{
        .cx = cx,
        .scope = scope,
        .callbacks = config.callbacks,
        .files_available = config.files_unavailable_reason == null,
        .preview_texture_backend = config.preview_texture_backend,
        .preview_reference_requires_approval = config.preview_reference_requires_approval,
        .selected_id = try scope.createSignal(?[]const u8, null),
        .selected_file = try scope.createSignal(?[]const u8, null),
    });

    const mount_parent = config.parent orelse config.slot orelse return error.MountSlotRequired;
    self.root = try ui.boxStyled(cx, S.root, .{});
    self.root.meta.ownership.meta.test_id = "ai.workspace.shell";
    if (config.top_inset != 0 or config.left_inset != 0) {
        self.root.setStyleInline(cx.allocator, .{ .padding = .{ .top = config.top_inset, .left = config.left_inset } });
    }
    try mount_parent.appendChild(cx.allocator, self.root);

    try buildLeftRail(self);
    try buildCenter(self, config);
    try buildInspector(self, config.files_unavailable_reason);
    try set_sessions(self, config.sessions);
    try set_files(self, config.files);
    try set_file_preview(self, config.preview.file_name, config.preview.path, config.preview.diff, config.preview.source);
    set_inspector_tab(self, config.inspector_tab);
    set_inspector_open(self, config.inspector_open);
    set_left_collapsed(self, config.left_collapsed);
    try applyDynamicStyles(self);

    try scope.createEffect(.{ .view = self, .publication = try cx.themeSignal(scope) }, struct {
        fn run(ctx: anytype) void {
            _ = ctx.publication.get();
            applyDynamicStyles(ctx.view) catch {};
            ctx.view.cx.requestRedraw();
        }
    }.run);
    try cx.addAfterLayoutHook(self, afterLayout);
    try scope.onCleanup(View, self, cleanup);
    return self;
}

fn buildLeftRail(self: *View) !void {
    const cx = self.cx;
    const scope = self.scope;
    self.left_rail = try ui.boxStyled(cx, S.leftRail, .{});
    self.left_rail.meta.ownership.meta.test_id = "ai.workspace.left";
    try self.root.appendChild(cx.allocator, self.left_rail);

    self.search_value = try scope.createText("", .{});
    self.shared_header = try SidebarHeader.View.mount(cx, scope, .{
        .icon = ui.icons.message_square,
        .title = "AI 对话",
        .value = self.search_value,
        .id_prefix = "ai.workspace",
        .search_label = "搜索历史对话",
        .search_placeholder = "搜索历史对话…",
        .create_label = "新建 AI 对话",
        .on_create = cx.on(View, self, newChat),
        .on_search_changed = cx.on(View, self, set_search_query),
    });
    const header = self.shared_header.root;
    header.meta.ownership.meta.test_id = "ai.workspace.left.header";
    self.shared_header.title.meta.ownership.meta.test_id = "ai.workspace.left.title";
    self.shared_header.icon.meta.ownership.meta.test_id = "ai.workspace.left.icon";
    try self.left_rail.appendChild(cx.allocator, header);
    self.new_chat_button = self.shared_header.create_button;
    self.new_chat_button.meta.ownership.meta.test_id = "ai.workspace.new";
    self.search_input = self.shared_header.search_input;
    self.search_input.input_container.meta.ownership.meta.test_id = "ai.workspace.search.input";

    self.collapse_button = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = ui.icons.panel_left_close,
        .icon_size = 14,
        .a11y_label = "收起 AI 对话栏",
        .base_style = S.iconButton(),
        .on_click = cx.on(View, self, toggle_left_rail),
    }).mount(scope, cx);
    self.collapse_button.meta.ownership.meta.test_id = "ai.workspace.collapse";
    try header.appendChild(cx.allocator, self.collapse_button);

    self.session_scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical }).mount(scope, cx);
    self.session_scroll.container.setStyleInline(cx.allocator, S.listViewport(cx.tokens));
    self.session_scroll.container.meta.ownership.meta.test_id = "ai.workspace.sessions";
    self.session_scroll.content.setStyleInline(cx.allocator, S.listContent(cx.tokens));
    @import("ai_card_scroll.zig").containVertical(self.session_scroll);
    try self.left_rail.appendChild(cx.allocator, self.session_scroll.container);
    self.session_list = self.session_scroll.content;
    if (self.callbacks.show_history != null) {
        const history = try ui.widgets.Button(.{
            .variant = .ghost,
            .label = "全部历史对话",
            .icon_asset = ui.icons.clock,
            .icon_size = 14,
            .a11y_label = "查看全部历史对话",
            .base_style = @import("sidebar_styles.zig").footer(),
            .on_click = cx.on(View, self, showHistory),
        }).mount(scope, cx);
        history.meta.ownership.meta.test_id = "ai.workspace.history";
        history.setDisplay(.none);
        self.history_button = history;
        try self.left_rail.appendChild(cx.allocator, history);
    }
}

fn buildCenter(self: *View, config: Config) !void {
    const cx = self.cx;
    const scope = self.scope;
    self.center = try ui.boxStyled(cx, S.centerPane, .{});
    self.center.meta.ownership.meta.test_id = "ai.workspace.center";
    try self.root.appendChild(cx.allocator, self.center);

    const header = try ui.boxStyled(cx, S.centerHeader, .{});
    header.meta.ownership.meta.test_id = "ai.workspace.center.header";
    try self.center.appendChild(cx.allocator, header);

    self.expand_button = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = ui.icons.panel_left_open,
        .icon_size = 15,
        .a11y_label = "展开 AI 对话栏",
        .base_style = S.iconButton(),
        .on_click = cx.on(View, self, toggle_left_rail),
    }).mount(scope, cx);
    self.expand_button.meta.ownership.meta.test_id = "ai.workspace.expand";
    self.expand_button.setDisplay(.none);
    try header.appendChild(cx.allocator, self.expand_button);

    self.title_node = try ui.textStyled(cx, S.title, config.title);
    self.title_node.meta.ownership.meta.test_id = "ai.workspace.title";
    self.title_node.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .min_width = 0, .max_width = 280, .flex_shrink = 1 });
    try header.appendChild(cx.allocator, self.title_node);

    const badge = try ui.boxStyled(cx, S.scopeBadge, .{});
    badge.meta.ownership.meta.test_id = "ai.workspace.scope";
    try header.appendChild(cx.allocator, badge);
    try badge.appendChild(cx.allocator, try T.icon(cx, ui.icons.sparkles, "accent_ink", .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 }));
    self.scope_badge_node = try ui.textStyled(cx, S.scopeBadgeText, config.scope_badge);
    self.scope_badge_node.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .min_width = 0, .max_width = 220 });
    try badge.appendChild(cx.allocator, self.scope_badge_node);

    try header.appendChild(cx.allocator, try ui.spacer(cx));

    const workspace = try ui.boxStyled(cx, S.workspacePill, .{});
    self.workspace_picker = workspace;
    if (self.callbacks.choose_workspace != null) {
        workspace.behavior.interaction.a11y = .{ .role = .button, .label = "选择本地工作区", .disabled = true };
        _ = ui.clickable(workspace, cx.on(View, self, chooseWorkspace));
    }
    workspace.meta.ownership.meta.test_id = "ai.workspace.workspace";
    if (!self.files_available) workspace.setDisplay(.none);
    try header.appendChild(cx.allocator, workspace);
    try workspace.appendChild(cx.allocator, try T.icon(cx, ui.icons.folder, "fg_2", .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }));
    self.workspace_name_node = try ui.textStyled(cx, S.workspaceText, config.workspace_name);
    self.workspace_name_node.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .min_width = 0, .max_width = 130 });
    try workspace.appendChild(cx.allocator, self.workspace_name_node);
    try workspace.appendChild(cx.allocator, try T.icon(cx, ui.icons.chevron_down, "fg_3", .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 }));
    for (workspace.children.items) |node| node.setHitTestVisible(false);

    self.inspector_toggle_style = try scope.createSignal(ui.BoxStyle, S.inspectorToggle(false));
    self.inspector_toggle = try ui.widgets.Button(.{
        .label = "检查器",
        .variant = .ghost,
        .icon_asset = ui.icons.panel_right,
        .icon_size = 14,
        .a11y_label = "打开或关闭检查器",
        .base_style = self.inspector_toggle_style,
        .on_click = cx.on(View, self, toggle_inspector),
    }).mount(scope, cx);
    self.inspector_toggle.meta.ownership.meta.test_id = "ai.workspace.inspector.toggle";
    try header.appendChild(cx.allocator, self.inspector_toggle);

    self.center_slot = try ui.boxStyled(cx, S.centerSlot, .{});
    self.center_slot.meta.ownership.meta.test_id = "ai.workspace.center.slot";
    try self.center.appendChild(cx.allocator, self.center_slot);

    self.composer_slot = try ui.boxStyled(cx, S.composerSlot, .{});
    self.composer_slot.meta.ownership.meta.test_id = "ai.workspace.composer";
    try self.center.appendChild(cx.allocator, self.composer_slot);
}

fn buildInspector(self: *View, files_unavailable_reason: ?[]const u8) !void {
    const cx = self.cx;
    const scope = self.scope;
    try buildInspectorResize(self);
    self.inspector_root = try ui.boxStyled(cx, S.inspector, .{});
    self.inspector_root.meta.ownership.meta.test_id = "ai.workspace.inspector";
    self.inspector_root.setDisplay(.none);
    try self.root.appendChild(cx.allocator, self.inspector_root);

    const header = try ui.boxStyled(cx, S.inspectorHeader, .{});
    header.meta.ownership.meta.test_id = "ai.workspace.inspector.header";
    try self.inspector_root.appendChild(cx.allocator, header);

    try header.appendChild(cx.allocator, try T.icon(cx, ui.icons.panel_right, "accent_ink", .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 }));
    try header.appendChild(cx.allocator, try ui.textStyled(cx, S.railTitle, "检查器"));
    try header.appendChild(cx.allocator, try ui.spacer(cx));

    self.close_button = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = ui.icons.x,
        .icon_size = 14,
        .a11y_label = "关闭检查器",
        .base_style = S.iconButton(),
        .on_click = cx.on(View, self, close_inspector),
    }).mount(scope, cx);
    self.close_button.meta.ownership.meta.test_id = "ai.workspace.inspector.close";
    try header.appendChild(cx.allocator, self.close_button);

    const tab_track = try ui.boxStyled(cx, S.inspectorTabs, .{});
    tab_track.meta.ownership.meta.test_id = "ai.workspace.inspector.tabs";
    try self.inspector_root.appendChild(cx.allocator, tab_track);
    const labels = [_][]const u8{ "文件", "成员", "留言板", "关系图", "轮次" };
    const test_ids = [_][]const u8{
        "ai.workspace.inspector.tab.files",
        "ai.workspace.inspector.tab.members",
        "ai.workspace.inspector.tab.board",
        "ai.workspace.inspector.tab.graph",
        "ai.workspace.inspector.tab.rounds",
    };
    inline for (labels, 0..) |label, index| {
        const style = try scope.createSignal(ui.BoxStyle, S.tabButton(false));
        self.tab_styles[index] = style;
        const state = try scope.createState(TabClick, .{ .view = self, .tab = @fromBackingInt(@intCast(index)) });
        const button = try ui.widgets.Button(.{
            .label = label,
            .variant = .ghost,
            .base_style = style,
            .on_click = cx.on(TabClick, state, TabClick.choose),
        }).mount(scope, cx);
        button.meta.ownership.meta.test_id = test_ids[index];
        self.tab_buttons[index] = button;
        try tab_track.appendChild(cx.allocator, button);
    }
    self.inspector_body = try ui.boxStyled(cx, S.inspectorBody, .{});
    self.inspector_body.meta.ownership.meta.test_id = "ai.workspace.inspector.body";
    try self.inspector_root.appendChild(cx.allocator, self.inspector_body);

    self.files_page = try buildFilesPage(self);
    if (files_unavailable_reason) |reason| {
        self.file_scroll.container.setDisplay(.none);
        if (self.file_tree_tools) |tools| tools.setDisplay(.none);
        set_preview_visible(self, false);
        self.files_notice = try buildEmptyPage(self, "未选择工作区", reason, ui.icons.folder, "ai.workspace.files.unavailable");
        try self.files_page.appendChild(cx.allocator, self.files_notice.?);
    }
    self.tab_pages[0] = self.files_page;
    self.tab_pages[1] = try buildInspectorHostPage(self, 1, "暂无子智能体", "创建多智能体任务后，成员会显示在这里。", ui.icons.users, "ai.workspace.empty.members");
    self.tab_pages[2] = try buildInspectorHostPage(self, 2, "暂无留言", "子智能体之间的共享留言会显示在这里。", ui.icons.message_square, "ai.workspace.empty.board");
    self.tab_pages[3] = try buildInspectorHostPage(self, 3, "暂无关系图", "启动子智能体后，协调者与成员关系会显示在这里。", ui.icons.network, "ai.workspace.empty.graph");
    self.tab_pages[4] = try buildInspectorHostPage(self, 4, "暂无轮次", "Boost 模式下的实现、挑战、修复与终验会显示在这里。", ui.icons.list_ordered, "ai.workspace.empty.rounds");
    for (self.tab_pages) |page| {
        page.setDisplay(.none);
        try self.inspector_body.appendChild(cx.allocator, page);
    }
    self.tab_pages[0].setDisplay(.flex);
}

fn buildFilesPage(self: *View) !*ui.Node {
    const cx = self.cx;
    const page = try ui.boxStyled(cx, S.filesPage, .{});
    page.meta.ownership.meta.test_id = "ai.workspace.files.page";

    if (self.callbacks.refresh_files != null) {
        const tools = try ui.box(cx, S.previewTools(), .{});
        const title = try ui.textStyled(cx, S.previewTitle, "本地文件");
        title.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try tools.appendChild(cx.allocator, title);
        const refresh = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = true,
            .icon_asset = ui.icons.refresh_cw,
            .icon_size = 14,
            .a11y_label = "刷新文件列表",
            .base_style = S.iconButton(),
            .on_click = cx.on(View, self, refreshFiles),
        }).mount(self.scope, cx);
        refresh.meta.ownership.meta.test_id = "ai.workspace.files.refresh";
        try tools.appendChild(cx.allocator, refresh);
        try page.appendChild(cx.allocator, tools);
        self.refresh_files_button = refresh;
        self.file_tree_tools = tools;
    }
    self.file_tree_status = try ui.textStyled(cx, S.railEmpty, "");
    self.file_tree_status.setStyleInline(cx.allocator, S.previewStatus());
    self.file_tree_status.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
    self.file_tree_status.meta.ownership.meta.test_id = "ai.workspace.files.status";
    self.file_tree_status.setDisplay(.none);
    try page.appendChild(cx.allocator, self.file_tree_status);

    self.file_scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical }).mount(self.scope, cx);
    self.file_scroll.container.setStyleInline(cx.allocator, S.fileTreeViewport(cx.tokens));
    self.file_scroll.container.meta.ownership.meta.test_id = "ai.workspace.files";
    self.file_scroll.content.setStyleInline(cx.allocator, S.fileTreeContent(cx.tokens));
    @import("ai_card_scroll.zig").containVertical(self.file_scroll);
    try page.appendChild(cx.allocator, self.file_scroll.container);
    self.file_list = self.file_scroll.content;

    self.preview_grip = try ui.box(cx, S.previewGrip(), .{});
    self.preview_grip.meta.ownership.meta.test_id = "ai.workspace.preview.resize";
    try self.preview_grip.appendChild(cx.allocator, try ui.boxStyled(cx, S.previewGripMark, .{}));
    try page.appendChild(cx.allocator, self.preview_grip);
    _ = try ui.interaction.drag.Binding.attach(self.scope, cx, self.preview_grip, .{ .axis = .vertical, .activation_distance = 1, .active_cursor = .ns_resize }, dragPreview, self);

    self.preview_box = try ui.boxStyled(cx, S.preview, .{});
    self.preview_box.meta.ownership.meta.test_id = "ai.workspace.preview";
    try page.appendChild(cx.allocator, self.preview_box);

    const preview_header = try ui.boxStyled(cx, S.previewHeader, .{});
    try self.preview_box.appendChild(cx.allocator, preview_header);
    try preview_header.appendChild(cx.allocator, try T.icon(cx, ui.icons.file_diff, "fg_2", .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }));
    self.preview_title = try ui.textStyled(cx, S.previewTitle, "未选择文件");
    self.preview_title.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
    try preview_header.appendChild(cx.allocator, self.preview_title);

    const insert = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = ui.icons.at_sign,
        .icon_size = 14,
        .a11y_label = "引用到对话",
        .base_style = S.iconButton(),
        .on_click = cx.on(View, self, insertFileReference),
    }).mount(self.scope, cx);
    insert.meta.ownership.meta.test_id = "ai.workspace.preview.insert";
    try preview_header.appendChild(cx.allocator, insert);
    self.preview_insert = insert;
    if (self.callbacks.insert_file_reference == null or self.preview_reference_requires_approval) insert.setDisplay(.none);
    if (self.callbacks.refresh_preview != null) {
        const refresh = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = true,
            .icon_asset = ui.icons.refresh_cw,
            .icon_size = 14,
            .a11y_label = "刷新文件预览",
            .base_style = S.iconButton(),
            .on_click = cx.on(View, self, refreshPreview),
        }).mount(self.scope, cx);
        refresh.meta.ownership.meta.test_id = "ai.workspace.preview.refresh";
        self.preview_refresh = refresh;
        try preview_header.appendChild(cx.allocator, refresh);
    }

    const segment = try ui.boxStyled(cx, S.previewSegment, .{});
    try preview_header.appendChild(cx.allocator, segment);
    self.preview_mode_styles[0] = try self.scope.createSignal(ui.BoxStyle, S.previewSegmentButton(true));
    self.preview_mode_styles[1] = try self.scope.createSignal(ui.BoxStyle, S.previewSegmentButton(false));
    const mode_labels = [_][]const u8{ "Diff", "源码" };
    const mode_ids = [_][]const u8{ "ai.workspace.preview.diff", "ai.workspace.preview.source" };
    inline for (mode_labels, 0..) |label, index| {
        const state = try self.scope.createState(PreviewModeClick, .{ .view = self, .mode = @fromBackingInt(@intCast(index)) });
        const button = try ui.widgets.Button(.{
            .label = label,
            .variant = .ghost,
            .base_style = self.preview_mode_styles[index],
            .on_click = cx.on(PreviewModeClick, state, PreviewModeClick.choose),
        }).mount(self.scope, cx);
        button.meta.ownership.meta.test_id = mode_ids[index];
        self.preview_mode_buttons[index] = button;
        try segment.appendChild(cx.allocator, button);
    }

    self.preview_close = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = ui.icons.x,
        .icon_size = 14,
        .a11y_label = "关闭文件预览",
        .base_style = S.iconButton(),
        .on_click = cx.on(View, self, closePreview),
    }).mount(self.scope, cx);
    self.preview_close.meta.ownership.meta.test_id = "ai.workspace.preview.close";
    try preview_header.appendChild(cx.allocator, self.preview_close);

    self.preview_status = try ui.textStyled(cx, S.railEmpty, "");
    self.preview_status.setStyleInline(cx.allocator, S.previewStatus());
    self.preview_status.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
    self.preview_status.meta.ownership.meta.test_id = "ai.workspace.preview.status";
    self.preview_status.setDisplay(.none);
    try self.preview_box.appendChild(cx.allocator, self.preview_status);

    self.preview_diff_status = try ui.textStyled(cx, S.railEmpty, "");
    self.preview_diff_status.meta.ownership.meta.test_id = "ai.workspace.preview.diff.status";
    self.preview_diff_status.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
    self.preview_diff_status.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0, .padding = .{ .left = 10, .right = 10, .top = 4, .bottom = 6 } });
    self.preview_diff_status.setDisplay(.none);
    try self.preview_box.appendChild(cx.allocator, self.preview_diff_status);
    if (self.callbacks.choose_preview_mode != null) segment.setDisplay(.none);

    const body = try ui.boxStyled(cx, S.previewBody, .{});
    try self.preview_box.appendChild(cx.allocator, body);
    self.preview_placeholder = try ui.textStyled(cx, S.previewPlaceholder, "选择文件后，在此查看源码与差异。");
    self.preview_placeholder.meta.ownership.meta.test_id = "ai.workspace.preview.placeholder";
    self.preview_placeholder.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .padding = .{ .left = 16, .right = 16 } });
    try body.appendChild(cx.allocator, self.preview_placeholder);

    self.preview_scroll = try ui.widgets.ScrollArea(.{ .direction = .both, .rubber_band_x = false, .rubber_band_y = false }).mount(self.scope, cx);
    self.preview_scroll.container.setStyleInline(cx.allocator, S.previewScroll(cx.tokens));
    self.preview_scroll.container.setDisplay(.none);
    try body.appendChild(cx.allocator, self.preview_scroll.container);
    self.preview_scroll.content.setStyleInline(cx.allocator, S.previewContent(cx.tokens));
    const gutter_box = try ui.box(cx, .{ .width = .{ .px = 32 }, .height = .{ .fit = .{} }, .flex_shrink = 0, .padding = .{ .left = 2, .right = 4, .top = 6, .bottom = 6 } }, .{});
    self.preview_gutter = try ui.textStyled(cx, S.previewGutter, "");
    self.preview_gutter.setStyleInline(cx.allocator, .{ .width = .{ .px = 26 } });
    try gutter_box.appendChild(cx.allocator, self.preview_gutter);
    try self.preview_scroll.content.appendChild(cx.allocator, gutter_box);
    const code_box = try ui.box(cx, .{ .width = .{ .fit = .{} }, .height = .{ .fit = .{} }, .flex_shrink = 0, .padding = .{ .left = 2, .right = 10, .top = 6, .bottom = 6 } }, .{});
    self.preview_code = try ui.textStyled(cx, S.previewCode, "");
    try code_box.appendChild(cx.allocator, self.preview_code);
    try self.preview_scroll.content.appendChild(cx.allocator, code_box);

    self.preview_image_frame = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .align_items = .center, .justify = .center, .padding = ui.Padding.all(8) }, .{});
    self.preview_image_frame.setDisplay(.none);
    try body.appendChild(cx.allocator, self.preview_image_frame);
    self.preview_image = try ui.box(cx, .{ .width = .{ .px = 1 }, .height = .{ .px = 1 }, .flex_shrink = 0 }, .{});
    self.preview_image.meta.ownership.meta.test_id = "ai.workspace.preview.image";
    try self.preview_image_frame.appendChild(cx.allocator, self.preview_image);
    return page;
}

/// Hostable inspector page: a plain container with the empty placeholder as
/// its first child. The real view is appended by set_inspector_host and the
/// placeholder is hidden while it is mounted.
fn buildInspectorHostPage(self: *View, index: usize, title_text: []const u8, detail: []const u8, icon: ui.SvgAsset, test_id: []const u8) !*ui.Node {
    const cx = self.cx;
    const page = try ui.boxStyled(cx, S.inspectorPage, .{});
    page.meta.ownership.meta.test_id = switch (index) {
        1 => "ai.workspace.inspector.page.members",
        2 => "ai.workspace.inspector.page.board",
        3 => "ai.workspace.inspector.page.graph",
        else => "ai.workspace.inspector.page.rounds",
    };
    const empty = try buildEmptyPage(self, title_text, detail, icon, test_id);
    self.inspector_empty_states[index] = empty;
    try page.appendChild(cx.allocator, empty);
    return page;
}

fn buildEmptyPage(self: *View, title_text: []const u8, detail: []const u8, icon: ui.SvgAsset, test_id: []const u8) !*ui.Node {
    const cx = self.cx;
    const page = try ui.boxStyled(cx, S.emptyState, .{});
    page.meta.ownership.meta.test_id = test_id;
    try page.appendChild(cx.allocator, try T.icon(cx, icon, "fg_3", .{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .flex_shrink = 0 }));
    const title = try ui.textStyled(cx, S.emptyTitle, title_text);
    title.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
    try page.appendChild(cx.allocator, title);
    const detail_node = try ui.textStyled(cx, S.emptyText, detail);
    detail_node.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
    try page.appendChild(cx.allocator, detail_node);
    return page;
}

pub fn set_sessions(self: *View, sessions: []const Conversation) !void {
    // The host projects on layout; do not recreate focused rows or lose scroll
    // on every frame when the authoritative conversation snapshot is unchanged.
    if (self.list_scope != null and self.sessions.items.len == sessions.len) unchanged: {
        for (self.sessions.items, sessions) |stored, incoming| {
            if (stored.selected != incoming.selected or stored.pinned != incoming.pinned or
                stored.can_pin != incoming.can_pin or stored.can_fork != incoming.can_fork or
                stored.unsaved != incoming.unsaved or stored.can_delete != incoming.can_delete or
                !std.mem.eql(u8, stored.id, incoming.id) or
                !std.mem.eql(u8, stored.title, incoming.title) or
                !std.mem.eql(u8, stored.subtitle, incoming.subtitle)) break :unchanged;
        }
        return;
    }

    var next: std.ArrayList(StoredConversation) = .empty;
    errdefer {
        for (next.items) |item| freeStoredConversation(self.cx.allocator, item);
        next.deinit(self.cx.allocator);
    }
    try next.ensureTotalCapacity(self.cx.allocator, sessions.len);
    for (sessions) |conversation| {
        next.appendAssumeCapacity(try storeConversation(self.cx.allocator, conversation));
    }

    clearSessionRows(self);
    self.selected_id.set(null); // the signal borrows an ID from the old rows
    freeSessions(self);
    self.sessions = next;
    next = .empty;

    var selected: ?[]const u8 = null;
    for (self.sessions.items) |item| {
        if (!item.selected) continue;
        selected = item.id;
        break;
    }
    self.selected_id.set(selected);
    try buildSessionRows(self);
    self.cx.requestRedraw();
}

fn showHistory(self: *View) void {
    if (self.callbacks.show_history) |f| f(self.callbacks.context);
}
fn chooseWorkspace(self: *View) void {
    if (!self.workspace_can_choose) return;
    if (self.callbacks.choose_workspace) |f| f(self.callbacks.context);
}
fn refreshFiles(self: *View) void {
    if (self.callbacks.refresh_files) |f| f(self.callbacks.context);
}
fn refreshPreview(self: *View) void {
    if (self.callbacks.refresh_preview) |f| f(self.callbacks.context);
}
fn closePreview(self: *View) void {
    if (self.callbacks.close_preview) |f| {
        f(self.callbacks.context);
    } else {
        dismiss_preview(self) catch {};
    }
}

pub fn set_preview_visible(self: *View, visible: bool) void {
    self.preview_visible = visible;
    self.preview_box.setDisplay(if (visible) .flex else .none);
    self.preview_grip.setDisplay(if (visible) .flex else .none);
    self.cx.requestRedraw();
}

pub fn dismiss_preview(self: *View) !void {
    try set_file_preview(self, "", "", "", "");
    try show_preview_status(self, "");
    if (self.preview_refresh) |button| button.setDisplay(.none);
    set_preview_visible(self, false);
}

pub fn show_preview_status(self: *View, notice: []const u8) !void {
    try setStatus(self, self.preview_status, notice);
}

pub fn show_file_tree_status(self: *View, notice: []const u8) !void {
    try setStatus(self, self.file_tree_status, notice);
}

fn setStatus(self: *View, node: *ui.Node, notice: []const u8) !void {
    if (node.getText()) |old| if (std.mem.eql(u8, old.content, notice)) return;
    try node.setTextContent(self.cx.allocator, notice);
    node.setDisplay(if (notice.len == 0) .none else .flex);
    self.cx.requestRedraw();
}

pub fn start_preview(self: *View, path: []const u8) !void {
    try set_file_preview(self, std.fs.path.basename(path), path, "", "");
    set_preview_visible(self, true);
}

fn previewMaxHeight(self: *const View) f32 {
    const rect = self.files_page.globalRect();
    return if (rect.h > 0) @max(72, rect.h - 118) else S.preview_default_height;
}

fn applyPreviewHeight(self: *View) bool {
    if (!self.preview_box.isDisplayedInTree()) return false;
    const maximum = previewMaxHeight(self);
    const height: ui.Sizing = .{ .px = std.math.clamp(self.preview_height, @min(126, maximum), maximum) };
    if (std.meta.eql(self.preview_box.style.height, height)) return false;
    self.preview_box.setStyleInline(self.cx.allocator, .{ .height = height });
    return true;
}

fn dragPreview(event: ui.interaction.drag.Event, raw: *anyopaque) void {
    const self: *View = @ptrCast(@alignCast(raw));
    switch (event.phase) {
        .start => {
            self.preview_drag_start = self.preview_box.globalRect().h;
            resizePreview(self, event.delta.y);
        },
        .move, .end => resizePreview(self, event.delta.y),
        .cancel => {},
    }
}

fn resizePreview(self: *View, delta_y: f32) void {
    const maximum = previewMaxHeight(self);
    self.preview_height = std.math.clamp(self.preview_drag_start - delta_y, @min(126, maximum), maximum);
    if (applyPreviewHeight(self)) self.cx.requestRedraw();
}

/// No cached file name, body or selection may survive a scope handoff.
pub fn bind_files(self: *View, name: ?[]const u8, can_choose: bool) !void {
    if (self.files_available) {
        try dismiss_preview(self);
        try set_files(self, &.{});
    }
    self.selected_file.set(null);
    self.files_available = name != null;
    self.workspace_can_choose = can_choose and self.callbacks.choose_workspace != null;
    self.workspace_picker.setCursor(if (self.workspace_can_choose) .pointer else .default);
    self.workspace_picker.setFocusable(self.workspace_can_choose);
    if (self.workspace_picker.behavior.interaction.a11y) |*attrs| attrs.disabled = !self.workspace_can_choose;
    self.workspace_picker.setDisplay(if (can_choose or name != null) .flex else .none);
    try set_workspace_name(self, name orelse "选择工作区");
    self.file_scroll.container.setDisplay(if (name != null) .flex else .none);
    if (self.file_tree_tools) |tools| tools.setDisplay(if (name != null) .flex else .none);
    try show_file_tree_status(self, "");
    set_preview_visible(self, false);
    if (self.files_notice) |n| n.setDisplay(if (name == null) .flex else .none);
    set_preview_mode(self, .source);
    if (self.preview_mode_buttons[0].parent) |segment| segment.setDisplay(.none);
    try self.preview_placeholder.setTextContent(self.cx.allocator, "选择文本或图片查看内容。");
    self.cx.requestRedraw();
}
pub fn preview_notice(self: *View, text: []const u8) !void {
    try set_file_preview(self, "", "", "", "");
    try show_preview_status(self, "");
    try self.preview_placeholder.setTextContent(self.cx.allocator, text);
    set_preview_visible(self, true);
}

pub fn set_files(self: *View, files: []const FileRow) !void {
    if (!self.files_available) return;
    var previous_selection: ?[]u8 = null;
    if (self.selected_file.peek()) |value| previous_selection = try self.cx.allocator.dupe(u8, value);
    defer if (previous_selection) |value| self.cx.allocator.free(value);

    var next: std.ArrayList(StoredFile) = .empty;
    errdefer {
        for (next.items) |item| freeStoredFile(self.cx.allocator, item);
        next.deinit(self.cx.allocator);
    }
    try next.ensureTotalCapacity(self.cx.allocator, files.len);
    for (files) |row| {
        next.appendAssumeCapacity(try storeFile(self.cx.allocator, row));
    }

    clearFileRows(self);
    self.selected_file.set(null); // drop borrowed storage before freeing it
    freeFiles(self);
    self.files = next;
    next = .empty; // Ownership transferred even if mounting the new rows fails.

    var selected: ?[]const u8 = null;
    for (self.files.items) |item| {
        if (!item.selected) continue;
        selected = item.path;
        break;
    }
    if (selected == null) if (previous_selection) |value| {
        if (findFile(self, value)) |match| selected = match;
    };
    self.selected_file.set(selected);
    try buildFileRows(self);
    self.cx.requestRedraw();
}

fn fitsBothRails(self: *const View, width: f32) bool {
    const left = if (self.workspace_rail_host == null) S.left_width + S.column_gap else 0;
    return width >= left + S.inspector_min_width + S.center_min_width + S.column_gap;
}

/// The host owns the window-height slot; the page keeps the same live rail,
/// scope and controls while moving between a whole tab and a group pane.
pub fn set_workspace_rail_host(self: *View, host: ?*ui.Node) bool {
    if (self.workspace_rail_host == host) return false;
    if (host) |slot| {
        slot.appendChild(self.cx.allocator, self.left_rail) catch return false;
    } else {
        self.root.insertChildBefore(self.cx.allocator, self.left_rail, self.center) catch return false;
    }
    self.workspace_rail_host = host;
    applyWorkspaceRailStyle(self);
    self.cx.requestRedraw();
    return true;
}

fn applyWorkspaceRailStyle(self: *View) void {
    const external = self.workspace_rail_host != null;
    self.left_rail.setStyleInline(self.cx.allocator, .{
        .width = if (external) .fill() else .{ .px = S.left_width },
        .padding = .{ .left = S.rail_padding, .right = S.rail_padding, .top = if (external) 55 else 8, .bottom = 10 },
        .gap = if (external) 12 else 10,
    });
    // Original host-sidebar title controls use a 24pt header below the native
    // traffic lights. Internal group rails retain their compact page header.
    const header = self.left_rail.children.items[0];
    header.setStyleInline(self.cx.allocator, .{ .height = .{ .px = 24 } });
    const controls = if (external) self.left_rail else header;
    if (self.collapse_button.parent != controls) controls.appendChild(self.cx.allocator, self.collapse_button) catch {};
    self.collapse_button.setStyleInline(self.cx.allocator, .{
        .position = if (external) .absolute else .relative,
        .inset = if (external) .{ .top = .{ .px = 6 }, .right = .{ .px = 10 } } else .{},
        .width = .{ .px = 24 },
        .height = .{ .px = 24 },
    });
}

pub fn set_left_collapsed(self: *View, collapsed: bool) void {
    const w = self.root.globalRect().w;
    if (!collapsed and self.inspector_open and w > 0 and !fitsBothRails(self, w)) set_inspector_open(self, false);
    self.left_collapsed = collapsed;
    self.left_rail.setDisplay(if (collapsed) .none else .flex);
    self.expand_button.setDisplay(if (collapsed) .flex else .none);
    self.cx.requestRedraw();
}

pub fn set_inspector_open(self: *View, open: bool) void {
    const w = self.root.globalRect().w;
    if (open and !self.left_collapsed and w > 0 and !fitsBothRails(self, w)) set_left_collapsed(self, true);
    self.inspector_open = open;
    self.inspector_root.setDisplay(if (open) .flex else .none);
    if (!open) setInspectorResizeVisible(self, false);
    applyInspectorToggleStyle(self);
    self.cx.requestRedraw();
}

pub fn set_inspector_tab(self: *View, tab: InspectorTab) void {
    self.active_tab = tab;
    const active_index = @backingInt(tab);
    for (self.tab_pages, 0..) |page, index| {
        page.setDisplay(if (index == active_index) .flex else .none);
    }
    applyTabStyles(self) catch {};
    self.inspector_body.markLayoutDirty();
    self.cx.requestRedraw();
}

/// Returns the container node of an inspector page. Hosts build their real
/// view directly inside it; the empty placeholder remains its first child so
/// it can be restored when the host is detached.
pub fn inspector_page(self: *View, tab: InspectorTab) *ui.Node {
    return self.tab_pages[@backingInt(tab)];
}

/// Attaches an externally built real view to the members, board, graph or
/// rounds page. The page's empty placeholder is hidden while the host is
/// mounted. Passing null detaches the previous host without destroying it and
/// restores the empty state. The caller keeps ownership of the host node.
pub fn set_inspector_host(self: *View, tab: InspectorTab, node: ?*ui.Node) !void {
    const index = @backingInt(tab);
    if (index == 0) return error.InspectorTabHasNoHost;
    const page = self.tab_pages[index];
    if (node) |host| {
        if (page.isDescendantOf(host)) return error.InvalidInspectorHost;
    }
    const previous = self.inspector_hosts[index];
    if (node) |host| {
        // Keep tab bookkeeping coherent when the same real view is moved from
        // another inspector page.
        for (self.inspector_hosts, 0..) |slot, slot_index| {
            const other = slot orelse continue;
            if (slot_index == index or other != host) continue;
            self.inspector_hosts[slot_index] = null;
            if (self.inspector_empty_states[slot_index]) |empty| empty.setDisplay(.flex);
        }
        try page.appendChild(self.cx.allocator, host);
        host.setStyleInline(self.cx.allocator, S.inspectorHost(self.cx.tokens));
        host.setDisplay(.flex);
        self.inspector_hosts[index] = host;
    } else {
        self.inspector_hosts[index] = null;
    }
    if (previous) |old| {
        const same = if (node) |host| old == host else false;
        if (!same and old.parent == page) self.cx.detachChildRetained(page, old);
    }
    if (self.inspector_empty_states[index]) |empty| {
        empty.setDisplay(if (self.inspector_hosts[index] == null) .flex else .none);
    }
    page.markLayoutDirty();
    self.inspector_body.markLayoutDirty();
    self.cx.requestRedraw();
}

pub fn set_title(self: *View, value: []const u8) !void {
    try self.title_node.setTextContent(self.cx.allocator, value);
}

pub fn set_scope_badge(self: *View, value: []const u8) !void {
    try self.scope_badge_node.setTextContent(self.cx.allocator, value);
}

pub fn set_workspace_name(self: *View, value: []const u8) !void {
    try self.workspace_name_node.setTextContent(self.cx.allocator, value);
}

pub fn set_file_preview(self: *View, file_name: []const u8, path: []const u8, diff: []const u8, source: []const u8) !void {
    if (!self.files_available) return;
    if (self.preview_reference_requires_approval) set_preview_reference_available(self, false);
    if (self.callbacks.choose_preview_mode != null) set_preview_diff_offer(self, false);
    if (self.preview_texture != null) {
        self.preview_image_frame.setDisplay(.none);
        self.preview_image.setImage(null);
        releasePreviewTexture(self);
    }
    try replaceBytes(self.cx.allocator, &self.preview_name, file_name);
    try replaceBytes(self.cx.allocator, &self.preview_path, path);
    try replaceBytes(self.cx.allocator, &self.preview_diff, diff);
    try replaceBytes(self.cx.allocator, &self.preview_source, source);

    const shown_name = if (self.preview_name.len != 0) self.preview_name else if (self.preview_path.len != 0) std.fs.path.basename(self.preview_path) else "";
    try self.preview_title.setTextContent(self.cx.allocator, if (shown_name.len != 0) shown_name else "未选择文件");
    const has_file = shown_name.len != 0;
    if (self.preview_refresh) |button| button.setDisplay(if (self.preview_path.len != 0) .flex else .none);
    self.preview_placeholder.setDisplay(if (has_file) .none else .flex);
    self.preview_scroll.container.setDisplay(if (has_file) .flex else .none);
    self.selected_file.set(if (has_file) findFile(self, self.preview_path) else null);
    try updatePreviewText(self);
    self.cx.requestRedraw();
}

/// Run only on the UI thread for the currently authorized preview.
pub fn set_preview_diff_offer(self: *View, available: bool) void {
    if (self.callbacks.choose_preview_mode == null or self.preview_diff_available == available) return;
    self.preview_diff_available = available;
    if (self.preview_mode_buttons[0].parent) |segment| segment.setDisplay(if (available) .flex else .none);
    if (!available) show_preview_diff_status(self, "") catch {};
}

pub fn show_preview_diff_status(self: *View, note: []const u8) !void {
    try replaceBytes(self.cx.allocator, &self.preview_diff, "");
    try self.preview_diff_status.setTextContent(self.cx.allocator, note);
    self.preview_diff_status.setDisplay(if (note.len == 0) .none else .flex);
    set_preview_mode(self, .source);
    self.cx.requestRedraw();
}

pub fn show_verified_preview_diff(self: *View, note: []const u8, text: []const u8) !void {
    if (!self.preview_diff_available or self.preview_path.len == 0) return;
    try replaceBytes(self.cx.allocator, &self.preview_diff, text);
    try self.preview_diff_status.setTextContent(self.cx.allocator, note);
    self.preview_diff_status.setDisplay(.flex);
    set_preview_mode(self, .diff);
    try updatePreviewText(self);
    self.cx.requestRedraw();
}

pub fn set_preview_reference_available(self: *View, eligible: bool) void {
    self.preview_reference_available = eligible and self.callbacks.insert_file_reference != null;
    if (self.preview_insert) |insert| insert.setDisplay(if (self.preview_reference_available) .flex else .none);
}

/// The mounted page owns one GPU texture, never the worker's pixel buffer.
pub fn set_image_preview(self: *View, path: []const u8, width: u32, height: u32, rgba: []const u8) !void {
    if (!self.files_available) return;
    const backend = self.preview_texture_backend orelse return error.ImagePreviewUnavailable;
    const texture = try backend.create(backend.context, width, height);
    errdefer backend.release(backend.context, texture);
    try backend.update(backend.context, texture, rgba);
    try set_file_preview(self, std.fs.path.basename(path), path, "", "");
    self.preview_texture = texture;
    self.preview_image_size = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) };
    self.preview_scroll.container.setDisplay(.none);
    self.preview_image.setImage(.{ .texture_id = texture });
    self.preview_image_frame.setDisplay(.flex);
    self.cx.requestRedraw();
}

fn releasePreviewTexture(self: *View) void {
    const texture = self.preview_texture orelse return;
    self.preview_texture = null;
    if (self.preview_texture_backend) |backend| backend.release(backend.context, texture);
}

fn layoutPreviewImage(self: *View) bool {
    if (self.preview_texture == null or !self.preview_image_frame.isDisplayedInTree()) return false;
    const frame = self.preview_image_frame.globalRect();
    const size = self.preview_image_size;
    const scale = @min(1, @min(@max(1, frame.w - 16) / size.width, @max(1, frame.h - 16) / size.height));
    const width = @max(1, size.width * scale);
    const height = @max(1, size.height * scale);
    const actual = self.preview_image.globalRect();
    if (@abs(actual.w - width) < 0.1 and @abs(actual.h - height) < 0.1) return false;
    self.preview_image.setStyleInline(self.cx.allocator, .{ .width = .{ .px = width }, .height = .{ .px = height } });
    return true;
}

pub fn set_preview_mode(self: *View, mode: PreviewMode) void {
    if (self.preview_mode == mode) return;
    self.preview_mode = mode;
    applyPreviewModeStyles(self) catch {};
    updatePreviewText(self) catch {};
    self.cx.requestRedraw();
}

pub fn toggle_preview_mode(self: *View) void {
    set_preview_mode(self, if (self.preview_mode == .diff) .source else .diff);
}

fn updatePreviewText(self: *View) !void {
    const text = if (self.preview_mode == .diff) self.preview_diff else self.preview_source;
    const fallback = if (self.preview_mode == .diff) "此文件没有可显示的差异。" else "此文件暂无内容。";
    try self.preview_code.setTextContent(self.cx.allocator, if (text.len != 0) text else fallback);
    if (self.preview_mode == .source and text.len != 0) {
        const numbers = try lineNumbers(self.cx.allocator, text);
        defer self.cx.allocator.free(numbers);
        try self.preview_gutter.setTextContent(self.cx.allocator, numbers);
        self.preview_gutter.setDisplay(.flex);
    } else {
        self.preview_gutter.setDisplay(.none);
    }
}

fn applyDynamicStyles(self: *View) !void {
    applyWorkspaceRailStyle(self);
    try applyTabStyles(self);
    try applyPreviewModeStyles(self);
    applyInspectorToggleStyle(self);
    self.cx.requestRedraw();
}

fn applyTabStyles(self: *View) !void {
    const active_index = @backingInt(self.active_tab);
    inline for (self.tab_styles, 0..) |style, index| {
        const active = index == active_index;
        style.set(S.tabButton(active));
        recolorButtonContents(self.tab_buttons[index], if (active) T.current().fg_1 else T.current().fg_2);
    }
}

fn applyPreviewModeStyles(self: *View) !void {
    inline for (self.preview_mode_styles, 0..) |style, index| {
        const active = index == @backingInt(self.preview_mode);
        style.set(S.previewSegmentButton(active));
        recolorButtonContents(self.preview_mode_buttons[index], if (active) T.current().fg_1 else T.current().fg_2);
    }
}

fn applyInspectorToggleStyle(self: *View) void {
    self.inspector_toggle_style.set(S.inspectorToggle(self.inspector_open));
    recolorButtonContents(self.inspector_toggle, if (self.inspector_open) T.current().accent_ink else T.current().fg_2);
}

fn buildSessionRows(self: *View) !void {
    const cx = self.cx;
    const scope = try self.scope.childScope();
    self.list_scope = scope;
    var visible: usize = 0;
    for (self.sessions.items, 0..) |*conversation, index| {
        if (!sessionMatches(conversation, self.search_text)) continue;
        const state = try scope.createState(SessionRowState, .{ .view = self, .id = conversation.id, .index = index, .pinned = conversation.pinned });
        const row = try ui.boxStyled(cx, S.sessionRow, .{});
        const select = try ui.box(cx, .{ .width = .fill(), .min_width = 0, .flex = 1, .direction = .row, .align_items = .center, .gap = 7 }, .{});
        select.meta.ownership.meta.test_id = std.fmt.bufPrint(&state.test_id, "ai.workspace.session.{d}", .{index}) catch "ai.workspace.session";
        select.behavior.interaction.a11y = .{ .role = .button, .label = conversation.title };
        select.setFocusable(true);
        try row.appendChild(cx.allocator, select);
        const hovered = try ui.hooks.useHover(scope, row);
        try scope.createEffect(.{ .cx = cx, .row = row, .hovered = hovered, .selected = self.selected_id, .id = conversation.id, .publication = try cx.themeSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.publication.get();
                const selected = if (ctx.selected.get()) |value| std.mem.eql(u8, value, ctx.id) else false;
                ctx.row.setStyleInline(ctx.cx.allocator, S.sessionRowBackground(selected, ctx.hovered.get()));
                ctx.cx.requestRedraw();
            }
        }.run);
        _ = ui.clickable(select, cx.on(SessionRowState, state, SessionRowState.select));
        try select.appendChild(cx.allocator, try T.icon(cx, ui.icons.message_square, "fg_2", .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }));
        const labels = try ui.box(cx, .{ .width = .fill(), .min_width = 0, .flex = 1, .direction = .column, .gap = 1 }, .{});
        try select.appendChild(cx.allocator, labels);
        const title = try ui.textStyled(cx, S.sessionTitle, conversation.title);
        title.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try labels.appendChild(cx.allocator, title);
        if (conversation.subtitle.len != 0) {
            const subtitle = try ui.textStyled(cx, S.sessionSubtitle, conversation.subtitle);
            subtitle.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
            try labels.appendChild(cx.allocator, subtitle);
        }
        if (!conversation.unsaved) {
            const actions = try ui.box(cx, @import("sidebar_styles.zig").groupTrailing(), .{});
            try row.appendChild(cx.allocator, actions);
            if (conversation.can_pin and self.callbacks.pin_conversation != null) {
                const label = if (conversation.pinned) "取消置顶" else "置顶会话";
                const id = try std.fmt.bufPrint(&state.pin_id, "ai.workspace.session.pin.{d}", .{index});
                try mountSessionAction(cx, scope, actions, id, label, ui.icons.get(if (conversation.pinned) "pin-off" else "pin").?, true, cx.on(SessionRowState, state, SessionRowState.togglePin));
            }
            if (self.callbacks.fork_conversation != null) {
                const label = if (conversation.can_fork) "复制为独立会话，不切换当前对话" else "尚无可复制的已完成对话";
                const id = try std.fmt.bufPrint(&state.fork_id, "ai.workspace.session.fork.{d}", .{index});
                try mountSessionAction(cx, scope, actions, id, label, ui.icons.get("copy").?, conversation.can_fork, cx.on(SessionRowState, state, SessionRowState.requestFork));
            }
            if (self.callbacks.delete_conversation != null) {
                const label = if (conversation.can_delete) "删除会话" else "此会话暂不可删除，请先结束并解绑或处理未确认事项";
                const id = try std.fmt.bufPrint(&state.delete_id, "ai.workspace.session.delete.{d}", .{index});
                try mountSessionAction(cx, scope, actions, id, label, ui.icons.get("trash-2").?, conversation.can_delete, cx.on(SessionRowState, state, SessionRowState.requestDelete));
            }
        }
        try self.session_list.appendChild(cx.allocator, row);
        visible += 1;
    }
    if (visible == 0) {
        const empty = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .padding = .{ .left = 8, .right = 8, .top = 12, .bottom = 4 } }, .{});
        empty.meta.ownership.meta.test_id = "ai.workspace.sessions.empty";
        const label = try ui.textStyled(cx, S.railEmpty, if (self.search_text.len == 0) "暂无对话。新建一个 AI 对话，开始处理当前工作区。" else "没有匹配的对话，换一个关键词试试。");
        label.setStyleInline(cx.allocator, .{ .width = .fill(), .min_height = 0 });
        try empty.appendChild(cx.allocator, label);
        try self.session_list.appendChild(cx.allocator, empty);
    } else {}
    ui.widgets.setScrollY(self.session_scroll.state, self.session_scroll.content, 0);
}

fn mountSessionAction(cx: *ui.Cx, scope: *ui.Scope, row: *ui.Node, id: []const u8, label: []const u8, asset: ui.SvgAsset, enabled: bool, on_click: ui.HandlerRef) !void {
    const layout = ui.BoxStyle{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .flex_shrink = 0 };
    const action = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = asset,
        .icon_size = 13,
        .disabled = !enabled,
        .a11y_label = label,
        .base_style = layout,
        .on_click = on_click,
    }).mount(scope, cx);
    action.meta.ownership.meta.test_id = id;
    const hint = try @import("control_hint.zig").mount(cx, scope, action, label, .{ .id = "ai.workspace.session.action.hint", .layout = layout });
    try row.appendChild(cx.allocator, hint.wrapper);
}

fn buildFileRows(self: *View) !void {
    const cx = self.cx;
    const scope = try self.scope.childScope();
    self.file_scope = scope;
    if (self.files.items.len == 0) {
        const empty = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .padding = .{ .left = 8, .right = 8, .top = 14, .bottom = 6 } }, .{});
        empty.meta.ownership.meta.test_id = "ai.workspace.files.empty";
        const label = try ui.textStyled(cx, S.railEmpty, "暂无工作区文件。打开本地工作区后，文件会显示在这里。");
        label.setStyleInline(cx.allocator, .{ .width = .fill(), .min_height = 0 });
        try empty.appendChild(cx.allocator, label);
        try self.file_list.appendChild(cx.allocator, empty);
    } else {}
    for (self.files.items, 0..) |*item, index| {
        const state = try scope.createState(FileRowState, .{ .view = self, .path = item.path, .index = index });
        const row = try ui.box(cx, S.fileRow(item.depth), .{});
        row.meta.ownership.meta.test_id = std.fmt.bufPrint(&state.test_id, "ai.workspace.file.{d}", .{index}) catch "ai.workspace.file";
        row.behavior.interaction.a11y = .{ .role = .button, .label = item.name };
        row.setFocusable(true);
        const hovered = try ui.hooks.useHover(scope, row);
        try scope.createEffect(.{ .cx = cx, .row = row, .hovered = hovered, .selected = self.selected_file, .path = item.path, .publication = try cx.themeSignal(scope) }, struct {
            fn run(ctx: anytype) void {
                _ = ctx.publication.get();
                const selected = if (ctx.selected.get()) |value| std.mem.eql(u8, value, ctx.path) else false;
                ctx.row.setStyleInline(ctx.cx.allocator, S.fileRowBackground(selected, ctx.hovered.get()));
                ctx.cx.requestRedraw();
            }
        }.run);
        _ = ui.clickable(row, cx.on(FileRowState, state, FileRowState.select));

        if (item.kind == .directory) {
            try row.appendChild(cx.allocator, try T.icon(cx, if (item.expanded) ui.icons.chevron_down else ui.icons.chevron_right, "fg_3", .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 }));
        } else {
            const spacer = try ui.box(cx, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 }, .{});
            try row.appendChild(cx.allocator, spacer);
        }
        const icon_asset: ui.SvgAsset = switch (item.kind) {
            .directory => if (item.expanded) ui.icons.folder_open else ui.icons.folder,
            .symlink => ui.icons.link,
            .file => file_icons.asset(item.path),
        };
        const icon_tint = switch (item.kind) {
            .directory => T.current().accent,
            .symlink => T.current().fg_2,
            .file => file_icons.color(item.path),
        };
        try row.appendChild(cx.allocator, try ui.iconTint(cx, icon_asset, icon_tint, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 }));
        const name = if (item.kind == .directory)
            try ui.textStyled(cx, S.fileRowDirectoryName, item.name)
        else
            try ui.textStyled(cx, S.fileRowName, item.name);
        name.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        try row.appendChild(cx.allocator, name);
        if (item.added != 0) {
            const added = try ui.textStyled(cx, S.fileAdd, "");
            var buffer: [16]u8 = undefined;
            try added.setTextContent(cx.allocator, try std.fmt.bufPrint(&buffer, "+{d}", .{item.added}));
            added.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .flex_shrink = 0 });
            try row.appendChild(cx.allocator, added);
        }
        if (item.removed != 0) {
            const removed = try ui.textStyled(cx, S.fileRemove, "");
            var buffer: [16]u8 = undefined;
            try removed.setTextContent(cx.allocator, try std.fmt.bufPrint(&buffer, "−{d}", .{item.removed}));
            removed.setStyleInline(cx.allocator, .{ .width = .{ .fit = .{} }, .flex_shrink = 0 });
            try row.appendChild(cx.allocator, removed);
        }
        try self.file_list.appendChild(cx.allocator, row);
    }
    ui.widgets.setScrollY(self.file_scroll.state, self.file_scroll.content, 0);
}

fn clearSessionRows(self: *View) void {
    clearRows(self, &self.session_list, &self.list_scope);
}

fn clearFileRows(self: *View) void {
    clearRows(self, &self.file_list, &self.file_scope);
}

fn clearRows(self: *View, list: **ui.Node, child_scope: *?*ui.Scope) void {
    if (child_scope.*) |scope| {
        scope.dispose();
        child_scope.* = null;
    }
    const node = list.*;
    if (self.cx.focused_node) |focused| if (focused.isDescendantOf(node)) self.cx.clearFocus();
    if (self.cx.pressed_node) |pressed| if (pressed.isDescendantOf(node)) self.cx.cancelPointerInteractions(.explicit);
    while (node.children.items.len != 0) {
        const child = node.children.items[0];
        self.cx.detachChild(node, child);
        self.cx.destroyDetached(child);
    }
}

pub fn toggle_left_rail(self: *View) void {
    const next = !self.left_collapsed;
    set_left_collapsed(self, next);
    if (self.callbacks.toggle_left_rail) |callback| callback(self.callbacks.context, next);
}

pub fn toggle_inspector(self: *View) void {
    const next = !self.inspector_open;
    set_inspector_open(self, next);
    if (self.callbacks.toggle_inspector) |callback| callback(self.callbacks.context, next);
}

pub fn close_inspector(self: *View) void {
    set_inspector_open(self, false);
    if (self.callbacks.close_inspector) |callback| callback(self.callbacks.context);
}

fn newChat(self: *View) void {
    if (self.callbacks.new_chat) |callback| callback(self.callbacks.context);
}

fn selectConversation(self: *View, id: []const u8) void {
    // Historical previews/restore confirmations must not mark a row current
    // before the host's actual binding has been changed.
    if (self.callbacks.select_conversation) |callback| callback(self.callbacks.context, id);
}

fn selectFile(self: *View, path: []const u8) void {
    self.selected_file.set(path);
    self.cx.requestRedraw();
    if (self.callbacks.select_file) |callback| callback(self.callbacks.context, path);
}

fn insertFileReference(self: *View) void {
    if (self.preview_path.len == 0) return;
    if (self.preview_reference_requires_approval and !self.preview_reference_available) return;
    if (self.callbacks.insert_file_reference) |callback| callback(self.callbacks.context, self.preview_path);
}

/// Host entry point for restoring or clearing the rail filter. The native
/// Input reports user keystrokes through the same path.
pub fn set_search_query(self: *View, value: []const u8) void {
    if (!std.mem.eql(u8, self.search_value.peek(), value)) self.shared_header.setQuery(value);
    replaceBytes(self.cx.allocator, &self.search_text, value) catch return;
    self.sessions_rebuild_pending = true;
    self.cx.requestRedraw();
    if (self.callbacks.search_changed) |callback| callback(self.callbacks.context, value);
}

fn activateTab(self: *View, tab: InspectorTab, notify: bool) void {
    set_inspector_tab(self, tab);
    if (notify) if (self.callbacks.select_inspector_tab) |callback| callback(self.callbacks.context, tab);
}

fn buildInspectorResize(self: *View) !void {
    const cx = self.cx;
    const scope = self.scope;
    const grip = try ui.box(cx, S.inspectorResize(), .{});
    self.inspector_resize = grip;
    grip.meta.ownership.meta.test_id = "ai.workspace.inspector.resize";
    grip.behavior.interaction.a11y = .{ .role = .separator, .label = "调整检查器宽度（左右方向键）" };
    grip.behavior.events.on_key_down = inspectorResizeKey;
    grip.behavior.events.key_context = self;
    grip.setDisplay(.none);
    try self.root.appendChild(cx.allocator, grip);
    _ = try ui.interaction.drag.Binding.attach(scope, cx, grip, .{ .axis = .horizontal, .activation_distance = 1, .active_cursor = .ew_resize }, inspectorResizeDrag, self);
    const hint = try ui.box(cx, .{ .width = .{ .px = 4 }, .height = .{ .px = 28 }, .border = .{ .radius = 2 } }, .{});
    hint.setHitTestVisible(false);
    try grip.appendChild(cx.allocator, hint);
    const hover = try ui.hooks.useHover(scope, grip);
    const focus = try ui.hooks.useFocusState(scope, cx, grip);
    try scope.createEffect(.{ .hint = hint, .hover = hover, .focus = focus.visible, .palette = try cx.themeSignal(scope) }, struct {
        fn run(ctx: anytype) void {
            _ = ctx.palette.get();
            const focused = ctx.focus.get();
            const hovered = ctx.hover.get();
            ctx.hint.setBackground(if (focused) T.current().accent_ink else if (hovered) T.current().fg_3 else ui.Color.TRANSPARENT);
        }
    }.run);
}

fn setInspectorResizeVisible(self: *View, shown: bool) void {
    if (!shown and self.cx.focus_manager.getFocused() == self.inspector_resize) {
        if (self.center.style.display != .none) self.cx.setFocus(self.inspector_toggle) else self.cx.clearFocus();
    }
    self.inspector_resize.setFocusable(shown);
    self.inspector_resize.setDisplay(if (shown) .flex else .none);
}

fn inspectorMaximum(self: *const View, width: f32) f32 {
    const left_room = if (self.left_collapsed or self.workspace_rail_host != null) @as(f32, 0) else S.left_width + S.column_gap;
    return @min(S.inspector_max_width, @max(0, width - S.center_min_width - S.column_gap - left_room));
}

fn setInspectorWidth(self: *View, requested: f32) void {
    if (self.inspector_resize.style.display == .none or !std.math.isFinite(requested)) return;
    const maximum = inspectorMaximum(self, self.root.globalRect().w - self.root.style.padding.horizontal());
    if (maximum < S.inspector_min_width) return;
    self.inspector_preferred_width = std.math.clamp(requested, S.inspector_min_width, maximum);
    self.cx.requestRedraw();
}

fn inspectorResizeKey(key: ui.events.KeyCode, modifiers: ui.events.Modifiers, raw: ?*anyopaque) ui.events.EventResult {
    const self: *View = @ptrCast(@alignCast(raw orelse return .ignored));
    if (modifiers.ctrl or modifiers.alt or modifiers.super) return .ignored;
    const step: f32 = if (modifiers.shift) 48 else 16;
    const width = self.inspector_root.globalRect().w;
    setInspectorWidth(self, switch (key) {
        .left => width + step,
        .right => width - step,
        .home => S.inspector_min_width,
        .end => S.inspector_max_width,
        else => return .ignored,
    });
    return .handled;
}

fn inspectorResizeDrag(event: ui.interaction.drag.Event, raw: *anyopaque) void {
    const self: *View = @ptrCast(@alignCast(raw));
    switch (event.phase) {
        .start => {
            self.inspector_drag_start = self.inspector_root.globalRect().w;
            self.inspector_drag_restore = self.inspector_preferred_width;
        },
        .move => setInspectorWidth(self, self.inspector_drag_start - event.delta.x),
        .end => {},
        .cancel => {
            self.inspector_preferred_width = self.inspector_drag_restore;
            self.cx.requestRedraw();
        },
    }
}

fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
    const self: *View = @ptrCast(@alignCast(raw));
    var relayout = layoutPreviewImage(self);
    if (applyPreviewHeight(self)) relayout = true;
    if (self.sessions_rebuild_pending) {
        self.sessions_rebuild_pending = false;
        clearSessionRows(self);
        buildSessionRows(self) catch {};
        relayout = true;
    }
    // A retained inactive tab can still have geometry from before its
    // resize/detachment. Do not persist a collapse based on that geometry.
    if (!self.root.isDisplayedInTree()) return if (relayout) .needs_layout else .done;
    const width = self.root.globalRect().w - self.root.style.padding.horizontal();
    if (width <= 0) return if (relayout) .needs_layout else .done;
    // A whole-window tab's measured pane can be one frame behind the
    // window or the hosted rail. Its viewport excludes neither rail.
    // Group panes keep using their own local width.
    const layout_width = if (self.workspace_rail_host != null and self.cx.viewport.width > 0)
        self.cx.viewport.width - 2 * @import("shell_styles.zig").outer - self.root.style.padding.horizontal()
    else
        width;
    const compact = layout_width < S.compact_width;
    if (compact != self.compact) {
        self.compact = compact;
        if (compact) {
            if (!self.left_collapsed) set_left_collapsed(self, true);
            if (self.inspector_open) set_inspector_open(self, false);
            relayout = true;
        }
    }
    // A wide window can show both rails. At intermediate widths the user's
    // last requested rail takes precedence; do not clip the opposite edge.
    if (self.inspector_open and !self.left_collapsed and !fitsBothRails(self, width)) {
        set_left_collapsed(self, true);
        relayout = true;
    }
    // A small group pane need not be wide enough for even one rail next to
    // the conversation. Its rail temporarily takes the full slot, with its
    // own visible close/collapse button; the draft and transcript stay mounted.
    const left_alone = self.workspace_rail_host == null and !self.left_collapsed and width < S.left_width + S.column_gap + S.center_min_width;
    const inspector_max = inspectorMaximum(self, width);
    const right_alone = self.inspector_open and inspector_max < S.inspector_min_width;
    const show_center = !left_alone and !right_alone;
    if ((self.center.style.display != .none) != show_center) {
        self.center.setDisplay(if (show_center) .flex else .none);
        relayout = true;
    }
    const resize_visible = show_center and self.inspector_open and inspector_max > S.inspector_min_width + 0.5;
    if ((self.inspector_resize.style.display != .none) != resize_visible) {
        setInspectorResizeVisible(self, resize_visible);
        relayout = true;
    }
    const left_w: ui.Sizing = if (self.workspace_rail_host != null) .fill() else .{ .px = if (left_alone) width else S.left_width };
    const right_w: ui.Sizing = .{ .px = if (right_alone) width else std.math.clamp(self.inspector_preferred_width, S.inspector_min_width, @max(S.inspector_min_width, inspector_max)) };
    if (!std.meta.eql(self.left_rail.style.width, left_w)) {
        self.left_rail.setStyle(self.cx.allocator, .width, left_w);
        relayout = true;
    }
    if (!std.meta.eql(self.inspector_root.style.width, right_w)) {
        self.inspector_root.setStyle(self.cx.allocator, .width, right_w);
        relayout = true;
    }
    return if (relayout) .needs_layout else .done;
}

fn cleanup(self: *View) void {
    self.cx.removeAfterLayoutHook(self);
    releasePreviewTexture(self);
    freeSessions(self);
    freeFiles(self);
    freeBytes(self.cx.allocator, &self.search_text);
    freeBytes(self.cx.allocator, &self.preview_name);
    freeBytes(self.cx.allocator, &self.preview_path);
    freeBytes(self.cx.allocator, &self.preview_diff);
    freeBytes(self.cx.allocator, &self.preview_source);
}

fn storeConversation(allocator: std.mem.Allocator, source: Conversation) !StoredConversation {
    var id = try dupeOrEmpty(allocator, source.id);
    errdefer freeBytes(allocator, &id);
    var title = try dupeOrEmpty(allocator, source.title);
    errdefer freeBytes(allocator, &title);
    var subtitle = try dupeOrEmpty(allocator, source.subtitle);
    errdefer freeBytes(allocator, &subtitle);
    return .{ .id = id, .title = title, .subtitle = subtitle, .selected = source.selected, .pinned = source.pinned, .can_pin = source.can_pin, .can_fork = source.can_fork, .unsaved = source.unsaved, .can_delete = source.can_delete };
}

fn storeFile(allocator: std.mem.Allocator, source: FileRow) !StoredFile {
    var path = try dupeOrEmpty(allocator, source.path);
    errdefer freeBytes(allocator, &path);
    const effective_name = if (source.name.len != 0) source.name else std.fs.path.basename(source.path);
    var name = try dupeOrEmpty(allocator, effective_name);
    errdefer freeBytes(allocator, &name);
    return .{ .path = path, .name = name, .depth = source.depth, .kind = source.kind, .expanded = source.expanded, .added = source.added, .removed = source.removed, .selected = source.selected };
}

fn freeStoredConversation(allocator: std.mem.Allocator, item: StoredConversation) void {
    var id = item.id;
    var title = item.title;
    var subtitle = item.subtitle;
    freeBytes(allocator, &id);
    freeBytes(allocator, &title);
    freeBytes(allocator, &subtitle);
}

fn freeStoredFile(allocator: std.mem.Allocator, item: StoredFile) void {
    var path = item.path;
    var name = item.name;
    freeBytes(allocator, &path);
    freeBytes(allocator, &name);
}

fn freeSessions(self: *View) void {
    for (self.sessions.items) |item| freeStoredConversation(self.cx.allocator, item);
    self.sessions.deinit(self.cx.allocator);
    self.sessions = .empty;
}

fn freeFiles(self: *View) void {
    for (self.files.items) |item| freeStoredFile(self.cx.allocator, item);
    self.files.deinit(self.cx.allocator);
    self.files = .empty;
}

fn findFile(self: *View, path: []const u8) ?[]const u8 {
    for (self.files.items) |item| if (std.mem.eql(u8, item.path, path)) return item.path;
    return null;
}

fn sessionMatches(conversation: *const StoredConversation, query: []const u8) bool {
    return containsIgnoreCase(conversation.title, query) or containsIgnoreCase(conversation.subtitle, query);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        var index: usize = 0;
        while (index < needle.len) : (index += 1) {
            if (std.ascii.toLower(haystack[start + index]) != std.ascii.toLower(needle[index])) break;
        }
        if (index == needle.len) return true;
    }
    return false;
}

fn replaceBytes(allocator: std.mem.Allocator, destination: *[]u8, value: []const u8) !void {
    const copy = try dupeOrEmpty(allocator, value);
    freeBytes(allocator, destination);
    destination.* = copy;
}

fn dupeOrEmpty(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    if (value.len == 0) return emptyBytes();
    return allocator.dupe(u8, value);
}

fn emptyBytes() []u8 {
    return @constCast(&[_]u8{});
}

fn freeBytes(allocator: std.mem.Allocator, bytes: *[]u8) void {
    if (bytes.len != 0) allocator.free(bytes.*);
    bytes.* = emptyBytes();
}

fn recolorButtonContents(node: *ui.Node, color: ui.Color) void {
    if (node.getText() != null) {
        node.setTextColor(color);
        return;
    }
    if (node.getIcon() != null) {
        _ = node.setTint(color);
        return;
    }
    for (node.children.items) |child| recolorButtonContents(child, color);
}

fn lineNumbers(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var count: usize = 1;
    for (text) |byte| if (byte == '\n') {
        count += 1;
    };
    if (text.len != 0 and text[text.len - 1] == '\n') count -= 1;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.ensureTotalCapacity(allocator, count * 4);
    var buffer: [24]u8 = undefined;
    for (0..count) |index| {
        const line = try std.fmt.bufPrint(&buffer, "{d}\n", .{index + 1});
        try output.appendSlice(allocator, line);
    }
    return output.toOwnedSlice(allocator);
}
