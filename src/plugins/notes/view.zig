//! Native notes presentation. The same renderer may be reparented within its
//! window; the document lease and the active Textarea outlive that handoff.
const std = @import("std");
const ui = @import("ui");
const contract = @import("../../host/plugin_ui_contract.zig");
const identity = @import("../../host/identity.zig");
const icons = @import("../../ui/file_workspace_icons.zig");
const scoped_modal = @import("../../ui/scoped_modal.zig");
const FileSheet = @import("../../platform/file_sheet.zig").Sheet;
const model = @import("model.zig");
const local_files = @import("local_files.zig");
const md_file_io = @import("../markdown_file/file_io.zig");
const Store = @import("store.zig").Store;
const sessions = @import("document_sessions.zig");
const editor = @import("editor.zig");
const rich_projection = @import("rich_projection.zig");
const code_highlight = @import("code_highlight.zig");
const math_expression = @import("math_expression.zig");
const math_native = @import("math_native.zig");
const inline_text = @import("inline_text_native.zig");
const mermaid_native = @import("mermaid_native.zig");
const markdown_document = @import("markdown_document.zig");
const search_view = @import("editor_search.zig");
const editor_settings = @import("editor_settings.zig");
const management = @import("editor_management.zig");
const editor_images = @import("editor_images.zig");
const editor_clipboard = @import("editor_clipboard.zig");
const document_export = @import("document_export.zig");
const ExportBubble = @import("../../ui/export_bubble.zig");
const system_integration = @import("../../platform/system_integration.zig");
const notification_host_mod = @import("../../host/notification_host.zig");
const assets = @import("assets.zig");
const frames = @import("../../host/frame_texture_sink.zig");
const queries = @import("queries.zig");
const S = @import("styles.zig");
const terminal_search = @import("../../ui/terminal_search.zig");
const sidebar_header = @import("../../ui/sidebar_header.zig");
const web_editor_mod = @import("web_surface.zig");
const PluginWindowHost = @import("../../ui/plugin_window_host.zig").Host;

const Directory = search_view.Directory;
const Create = union(enum) { library, folder: Directory, note: Directory };
const SearchSelection = struct {
    revision: u64,
    source: bool,
    editing: bool,
    anchor: u32,
    caret: u32,
};
const SearchOrigin = struct { key: ?model.NoteKey, scroll: f32, editor_scroll: ?f32, selection: ?SearchSelection };
const TreeNote = struct { key: model.NoteKey, folder: ?model.FolderId, title: []const u8, read_only: bool };
const TreeMetadata = struct {
    const Library = struct { record: std.json.Parsed(model.Library), notes: []const TreeNote };
    arena: std.heap.ArenaAllocator,
    libraries: []const Library = &.{},

    fn load(allocator: std.mem.Allocator, store: *Store) !*TreeMetadata {
        const self = try allocator.create(TreeMetadata);
        self.* = .{ .arena = .init(allocator) };
        errdefer self.deinit(allocator);
        const a = self.arena.allocator();
        const ids = try store.listLibraryIds(a, .active);
        const libraries = try a.alloc(Library, ids.len);
        for (ids, 0..) |id, index| {
            libraries[index] = .{ .record = try store.loadLibrary(a, id, .active), .notes = &.{} };
            self.libraries = libraries[0 .. index + 1];
            const summaries = try store.listNoteSummaries(a, id, .active);
            const notes = try a.alloc(TreeNote, summaries.len);
            for (notes, summaries) |*note, summary| note.* = .{ .key = .{ .library_id = id, .note_id = summary.id }, .folder = summary.folder_id, .title = summary.title, .read_only = summary.read_only };
            libraries[index].notes = notes;
        }
        return self;
    }

    fn deinit(self: *TreeMetadata, allocator: std.mem.Allocator) void {
        for (self.libraries) |library| library.record.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }
};
const MoreMenu = struct { button: *ui.Node, open: *ui.Signal(bool), wrapper: *ui.Node };
const Card = enum { none, tree, outline, search };
const BodyMode = struct { key: model.NoteKey, read_only: bool, source: bool, can_lock: bool };
const ActiveLocalFile = struct {
    note_id: model.NoteId,
    file_path: []u8,
    title: []u8,
    draft: []u8,
    stamp: md_file_io.FileStamp,
    read_only: bool = false,
    dirty: bool = false,
    conflict: bool = false,
    revision: u64 = 1,

    fn deinit(self: *ActiveLocalFile, a: std.mem.Allocator) void {
        a.free(self.file_path);
        a.free(self.title);
        a.free(self.draft);
    }
};
/// Rendering can keep unchanged physical lines while a new whole-document
/// grammar is pending. This mapping never authorizes source commands or hits.
const PendingPresentation = struct {
    const Change = struct { first: usize, removed_lines: usize, inserted_lines: usize, code: bool };
    base_revision: ?u64 = null,
    revision: ?u64 = null,
    changes: std.ArrayList(Change) = .empty,

    fn clear(self: *PendingPresentation) void {
        self.base_revision = null;
        self.revision = null;
        self.changes.clearRetainingCapacity();
    }
};
const PresentedLine = struct { tree: *const markdown_document.Parsed, index: usize, edited: bool = false, code: bool = false };
/// Viewport resource record, not a parallel document or a hidden reader.
const ImageSlot = struct {
    offset: usize,
    raw: []u8,
    visible: ?*VisibleImage = null,
    size: ?struct { width: f32, height: f32 } = null,
};
const VisibleImage = struct {
    index: usize,
    node: *ui.Node,
    scope: *ui.Scope,
    image: *editor_images.Image,
};
const EditorRow = struct { node: *ui.Node, scope: *ui.Scope, image_revision: ?u64 = null };
const RenderCounts = struct { layouts: usize = 0, parses: usize = 0, mounts: usize = 0, decodes: usize = 0, redraws: usize = 0 };
const ImportFeedback = union(enum) { idle, running, failed: anyerror };
const ImportNotice = struct { root: *ui.Node, message: *ui.Node, retry: *ui.Node, cancel_label: *ui.Signal([]const u8) };
const NativeTextarea = ui.widgets.input.TextareaState;
const NativeTransactions = NativeTextarea.Transactions;
const CanvasHit = union(enum) { task: rich_projection.TaskGlyph, link: rich_projection.LinkTarget, image: u32 };
const CanvasPress = struct { input_id: u32, revision: u64, hit: CanvasHit, x: f32, y: f32 };
const TableMeasurements = struct {
    table: usize,
    revision: u64,
    theme: u32,
    font_size: f32,
    preferred: [256]f32 = undefined,
    floors: [256]f32 = @splat(0),
    count: usize = 0,
};
const MathPreview = struct {
    // Retain a bounded projection for this exact native editor revision; no
    // hidden editor, full second AST, SVG asset, raster, or persisted cache.
    const capacity = 32;
    revision: ?u64 = null,
    font_px: f32 = 0,
    prepared: [capacity]NativeTextarea.Projection.Block = undefined,
    attempted: [capacity]usize = undefined,
    prepared_count: usize = 0,
    attempted_count: usize = 0,

    fn clear(self: *MathPreview, allocator: std.mem.Allocator) bool {
        const had_presentation = self.prepared_count > 0;
        for (self.prepared[0..self.prepared_count]) |block| allocator.free(block.commands);
        self.revision = null;
        self.prepared_count = 0;
        self.attempted_count = 0;
        return had_presentation;
    }
};
const MermaidPreview = struct {
    const capacity = 16;
    const Key = struct { revision: u64, width: f32, font_px: f32, theme: u32 };
    key: ?Key = null,
    prepared: [capacity]NativeTextarea.Projection.Block = undefined,
    attempted: [capacity]usize = undefined,
    prepared_count: usize = 0,
    attempted_count: usize = 0,

    fn clear(self: *MermaidPreview, allocator: std.mem.Allocator) bool {
        const changed = self.prepared_count > 0;
        for (self.prepared[0..self.prepared_count]) |block| allocator.free(block.commands);
        self.* = .{};
        return changed;
    }
};
const NativeBlocks = struct {
    revision: ?u64 = null,
    count: usize = 0,
    blocks: [MathPreview.capacity + MermaidPreview.capacity]NativeTextarea.Projection.Block = undefined,
};
const InlineGeometry = NativeTextarea.Projection.InlineGeometry;
const InlineMathPreview = struct {
    const capacity = 24;
    const Key = struct { revision: u64, width: f32, size: f32, theme: u32 };
    key: ?Key = null,
    items: [capacity]NativeTextarea.Projection.Inline = undefined,
    arenas: [capacity]*std.heap.ArenaAllocator = undefined,
    attempted: [capacity]usize = undefined,
    count: usize = 0,
    attempted_count: usize = 0,

    fn clear(self: *InlineMathPreview, allocator: std.mem.Allocator) bool {
        const changed = self.count != 0;
        for (self.arenas[0..self.count]) |arena| {
            arena.deinit();
            allocator.destroy(arena);
        }
        self.key = null;
        self.count = 0;
        self.attempted_count = 0;
        return changed;
    }
};
const CanvasMove = struct { lease: sessions.Lease, revision: u64, source: usize, target: usize };
const CodeControl = enum { copy, wrap, fold };
const FoldedCode = struct { start: usize, body_start: usize, end: usize };
const CodeHeader = struct {
    view: *View,
    start: usize = 0,
    revision: u64 = 0,
    root: *ui.Node = undefined,
    language: *ui.Node = undefined,
    fold: *ui.Node = undefined,
    wrap: *ui.Node = undefined,
    wrap_style: *ui.Signal(ui.BoxStyle),
    controls: [3]CodeHeaderControl = undefined,
};
const CodeHeaderControl = struct {
    header: *CodeHeader,
    action: CodeControl,
    fn run(self: *CodeHeaderControl) void {
        self.header.view.enqueue(.{ .code_control = .{ .start = self.header.start, .revision = self.header.revision, .action = self.action } });
    }
};
const SaveWorker = struct {
    store: *Store,
    packet: sessions.Commit,
    refresh_tree: bool,
    result: sessions.Receipt = undefined,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn run(self: *SaveWorker) void {
        self.result = self.packet.run(self.store);
        self.done.store(true, .release);
    }
};
const ExportRequest = struct { format: document_export.Format, key: ?model.NoteKey = null };
const Action = union(enum) {
    select_note: model.NoteKey,
    focus_editor: model.NoteKey,
    select_directory: Directory,
    append_block,
    end_block,
    toggle_source,
    toggle_reading_mode,
    copy_note_reference,
    preview_editor_image,
    export_document: ExportRequest,
    toggle_read_only,
    wait_to_lock,
    cancel_import_and_lock,
    create: Create,
    manage: management.Request,
    browse_tree,
    toggle_tree,
    toggle_outline,
    dismiss_card,
    jump_to_heading: struct { key: model.NoteKey, revision: u64, offset: usize },
    jump_to_web_heading: struct { key: model.NoteKey, block_index: usize, byte_offset: usize },
    find_document,
    undo: bool,
    search,
    search_back,
    search_hit: queries.SourceRef,
    source_ref: queries.SourceRef,
    /// Toggle `**` / `*` / `~~` / `` ` `` around the current editor selection.
    format_inline: editor.InlineMark,
    /// Insert `[label](url)` around the current editor selection.
    insert_link,
    toggle_task_marker: struct { lease: sessions.Lease, revision: u64, byte: usize, marker_len: usize, checked: bool },
    /// Insert a block skeleton (heading, list, table, …) at the caret.
    insert_block: editor.BlockKind,
    copy_code_block,
    toggle_code_wrap,
    code_control: struct { start: usize, revision: u64, action: CodeControl },
    move_canvas_block: CanvasMove,
    /// Open the insert-block menu from the editor toolbar.
    open_insert_menu,
    /// Insert a block from the inline `/` slash command palette.
    slash_insert: editor.BlockKind,
};

const SlashSpec = struct {
    kind: editor.BlockKind,
    label: []const u8,
    alias: []const u8,
    alt_alias: []const u8,
    hint: []const u8,
};

const slash_specs = [_]SlashSpec{
    .{ .kind = .heading1, .label = "标题 1", .alias = "h1", .alt_alias = "heading1", .hint = "#" },
    .{ .kind = .heading2, .label = "标题 2", .alias = "h2", .alt_alias = "heading2", .hint = "##" },
    .{ .kind = .heading3, .label = "标题 3", .alias = "h3", .alt_alias = "heading3", .hint = "###" },
    .{ .kind = .bullet, .label = "无序列表", .alias = "list", .alt_alias = "bullet", .hint = "-" },
    .{ .kind = .ordered, .label = "有序列表", .alias = "num", .alt_alias = "ordered", .hint = "1." },
    .{ .kind = .task, .label = "任务列表", .alias = "todo", .alt_alias = "task", .hint = "[]" },
    .{ .kind = .quote, .label = "引用", .alias = "quote", .alt_alias = "blockquote", .hint = ">" },
    .{ .kind = .code, .label = "代码块", .alias = "code", .alt_alias = "fence", .hint = "```" },
    .{ .kind = .table, .label = "表格", .alias = "table", .alt_alias = "grid", .hint = "|" },
    .{ .kind = .divider, .label = "分隔线", .alias = "hr", .alt_alias = "divider", .hint = "---" },
};

fn slashSpecIcon(kind: editor.BlockKind) ui.SvgAsset {
    return switch (kind) {
        .heading1 => ui.icons.heading_1,
        .heading2 => ui.icons.heading_2,
        .heading3 => ui.icons.heading_3,
        .bullet => ui.icons.list,
        .ordered => ui.icons.list_ordered,
        .task => ui.icons.square_check,
        .quote => ui.icons.quote,
        .code => ui.icons.code_xml,
        .table => ui.icons.table,
        .divider => ui.icons.minus,
    };
}

const SlashPalette = struct {
    root: *ui.Node,
    rows: [slash_specs.len]*ui.Node = undefined,
    matches: [slash_specs.len]usize = undefined,
    match_count: usize = 0,
    selected: usize = 0,
    open: bool = false,
    query_start: usize = 0,
    query_end: usize = 0,
    revision: u64 = 0,
    dismissed_revision: ?u64 = null,
    dismissed_start: ?usize = null,
};

const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    store: *Store,
    documents: *sessions.Sessions,
    owner: identity.SessionHandle,
    save_feedback: ?ui.Handler(?[]const u8),
    save_notice: bool = false,
    focus_content: ?contract.ContentFocus,
    root: *ui.Node = undefined,
    main: *ui.Node = undefined,
    tree: *ui.Node = undefined,
    tree_content: *ui.Node = undefined,
    tree_geometry_refresh: bool = true,
    body: *ui.Node = undefined,
    body_content: *ui.Node = undefined,
    body_scroll: ui.widgets.ScrollAreaResult = undefined,
    body_mode: ?BodyMode = null,
    image_resources: ?*ui.Node = null,
    image_slots: []ImageSlot = &.{},
    viewport_images: std.ArrayList(*VisibleImage) = .empty,
    editing_row: ?EditorRow = null,
    canvas_handle: ?*ui.Node = null,
    canvas_source: ?usize = null,
    canvas_drag: ?CanvasMove = null,
    canvas_press: ?CanvasPress = null,
    render_counts: RenderCounts = .{},
    syntax_cache: rich_projection.SyntaxCache = .{},
    pending_presentation: PendingPresentation = .{},
    typing_context: ?struct { revision: u64, base_revision: ?u64, index: usize, start: usize, top: bool, isolated: bool, code: bool, heading_level: u8, fence_candidate: bool } = null,
    typing_line: ?struct { revision: u64, index: usize, parsed: markdown_document.Parsed } = null,
    code_context: code_highlight.Context = .{},
    code_palette: ?struct { bg: u24, fg: u24, ink: code_highlight.Palette } = null,
    // Adjacent tables share the viewport. Keep a small ring so alternating
    // paint and hit tests don't repeatedly measure both tables' bodies.
    table_measurements: [4]?TableMeasurements = @splat(null),
    next_table_measurement: usize = 0,
    math_preview: MathPreview = .{},
    mermaid_preview: MermaidPreview = .{},
    native_blocks: NativeBlocks = .{},
    inline_math: InlineMathPreview = .{},
    syntax_poll_timer: ?u64 = null,
    refresh_find_source: bool = false,
    reconcile_pending_import: bool = false,
    body_generation_seen: ?u64 = null,
    read_revision_seen: ?u64 = null,
    search: *search_view.Search = undefined,
    search_button: *ui.Node = undefined,
    search_back_button: *ui.Node = undefined,
    settings: *editor_settings.Settings = undefined,
    manager: *management.Manager = undefined,
    texture_backend: ?frames.Backend = null,
    images: std.ArrayList(*editor_images.Image) = .empty,
    line_images: std.ArrayList(ui.widgets.input.TextareaLineImage) = .empty,
    image_poll_timer: ?u64 = null,
    image_button: *ui.Node = undefined,
    format_buttons: [5]*ui.Node = undefined,
    code_buttons: [2]*ui.Node = undefined,
    wrap_code: bool = true,
    folded_codes: std.ArrayList(FoldedCode) = .empty,
    unwrapped_codes: std.ArrayList(usize) = .empty,
    code_headers: std.ArrayList(*CodeHeader) = .empty,
    code_theme: u32 = 0,
    insert_menu: MoreMenu = undefined,
    image_disabled: *ui.Signal(bool),
    image_open: *ui.Signal(bool),
    image_modal_dialog: *ui.Node = undefined,
    image_modal_node: *ui.Node = undefined,
    viewed_image: ?*editor_images.Image = null,
    editor_image: ?struct { scope: *ui.Scope, image: *editor_images.Image, pending: bool = true } = null,
    image_picker: ?struct { sheet: FileSheet, lease: sessions.Lease } = null,
    export_picker: ?struct { sheet: FileSheet, snapshot: document_export.Snapshot, format: document_export.Format } = null,
    export_job: ?*document_export.Job = null,
    export_bubble: ?*ExportBubble.View = null,
    last_export_format: document_export.Format = .pdf,
    last_export_target: ?model.NoteKey = null,
    last_export_destination: ?[]u8 = null,
    export_button: *ui.Node = undefined,
    export_status: *ui.Node = undefined,
    import_notice: ?ImportNotice = null,
    import_input: ?struct { lease: sessions.Lease, input: editor_images.ImportInput } = null,
    import_ticket: ?sessions.ImportTicket = null,
    import_waiting_for_editor: bool = false,
    import_job: ?*editor_images.Import = null,
    import_timer: ?u64 = null,
    import_feedback: ImportFeedback = .idle,
    directory_shield: *ui.Node = undefined,
    toggle: *ui.Node = undefined,
    path_slot: *ui.Node = undefined,
    path_button: *ui.Node = undefined,
    path_row: *ui.Node = undefined,
    path_max_width: f32 = 0,
    path_button_gap: ?f32 = null,
    path_library: *ui.Node = undefined,
    path_library_icon: *ui.Node = undefined,
    path_folders: *ui.Node = undefined,
    path_leaf: *ui.Node = undefined,
    path_folder_group: *ui.Node = undefined,
    outline_button: *ui.Node = undefined,
    outline_hint: *ui.Node = undefined,
    outline_card: *ui.Node = undefined,
    outline_rows: *ui.Node = undefined,
    outline_scope: ?*ui.Scope = null,
    outline_dirty: bool = false,
    card: Card = .none,
    layout_height: f32 = 0,
    layout_body_width: f32 = 0,
    find_button: *ui.Node = undefined,
    source_button: *ui.Node = undefined,
    reading_button: *ui.Node = undefined,
    recent_button: *ui.Node = undefined,
    document_menu: *ui.Node = undefined,
    find_model: terminal_search.Model,
    find_view: terminal_search.View = undefined,
    find_reveal: bool = false,
    find_theme: u32 = 0,
    toolbar: *ui.Node = undefined,
    copy_reference_button: *ui.Node = undefined,
    directory_header: *ui.Node = undefined,
    tree_header: *sidebar_header.View = undefined,
    workspace_rail_host: ?*ui.Node = null,
    tree_query: *ui.Signal([]const u8),
    directory_add: *ui.Node = undefined,
    tree_scroll: ui.widgets.ScrollAreaResult = undefined,
    tree_selection: ?*ui.Node = null,
    focus_tree: bool = false,
    floating_header: ?FloatingHeader = null,
    lock: *ui.Node = undefined,
    unlock: *ui.Node = undefined,
    lock_choice: *ui.Signal(bool),
    edit_disabled: *ui.Signal(bool),
    lock_status: *ui.Node = undefined,
    lock_mode: ?sessions.SaveMode = null,
    lock_failure: ?sessions.SaveMode = null,
    lock_after_import: bool = false,
    lock_focus: ?ui.hit.NodeHandle = null,
    banner: *ui.Node = undefined,
    error_text: *ui.Node = undefined,
    retry: *ui.Node = undefined,
    save_banner: bool = false,
    body_scope: ?*ui.Scope = null,
    tree_scope: ?*ui.Scope = null,
    tree_actions: std.ArrayList(*TreeActions) = .empty,
    collapsed_branches: std.ArrayList(Directory) = .empty,
    name_open: *ui.Signal(bool),
    name_title: *ui.Signal([]const u8),
    name_value: *ui.Signal([]const u8),
    name_input: *ui.Node = undefined,
    name_error: *ui.Node = undefined,
    create_request: ?Create = null,
    focus_name: bool = false,
    active: bool = false,
    disposed: bool = false,
    compact: ?bool = null,
    tree_preference: ?bool = null,
    tree_open: bool = false,
    tree_dirty: bool = true,
    tree_filter_dirty: bool = false,
    tree_metadata: ?*TreeMetadata = null,
    body_dirty: bool = true,
    committed_dirty: bool = false,
    layout_dirty: bool = true,
    focus_pending: bool = false,
    saved_focus: ?ui.hit.NodeHandle = null,
    presentation_focus: ?ui.hit.NodeHandle = null,
    directory: ?Directory = null,
    directory_selected: bool = false,
    key: ?model.NoteKey = null,
    lease: ?sessions.Lease = null,
    occupied: ?identity.SessionHandle = null,
    editing: bool = false,
    reading_caret: ?usize = null,
    source_mode: bool = false,
    reading_mode: bool = false,
    selection_bar: ?*ui.Node = null,
    slash_palette: ?*SlashPalette = null,
    editor_offset: ?usize = null,
    input: ?ui.widgets.input.TextareaResult = null,
    title: ?ui.widgets.EditableTextResult = null,
    title_value: ?*ui.Signal([]const u8) = null,
    title_label: ?*ui.Node = null,
    timestamp_labels: ?[2]*ui.Node = null,
    timestamps_seen: ?model.Timestamps = null,
    title_width: f32 = 0,
    title_invalid: bool = false,
    title_rejected: bool = false,
    title_dirty: bool = false,
    search_open: bool = false,
    search_origin: ?SearchOrigin = null,
    search_selection_restore: ?SearchSelection = null,
    source_range: ?struct { revision: u64, range: queries.Range } = null,
    scroll_restore: ?f32 = null,
    editor_scroll_restore: ?f32 = null,
    save_timer: ?u64 = null,
    save_deadline_ns: ?i128 = null,
    save_worker: ?*SaveWorker = null,
    save_poll_timer: ?u64 = null,
    save_queued: bool = false,
    pending: ?Action = null,
    restore_pending: bool = true,
    web_editor: ?*web_editor_mod.Surface = null,
    web_sidebar_editor: ?*web_editor_mod.Surface = null,
    web_slot: ?*ui.Node = null,
    web_cards_backdrop: ?*ui.Node = null,
    web_sidebar_card: ?*ui.Node = null,
    web_content_card: ?*ui.Node = null,
    web_sidebar_open: bool = true,
    web_sidebar_overlay: bool = false,
    web_sidebar_width: f32 = S.directory_width,
    web_sidebar_ready_seen: bool = false,
    web_sidebar_theme_dirty: bool = true,
    web_sidebar_workspace_dirty: bool = true,
    floating_sidebar_open: bool = false,
    floating_sidebar_motion: web_editor_mod.Motion = .{},
    web_doc_session_id: u64 = 0,
    web_loaded_key: ?model.NoteKey = null,
    web_loaded_generation: ?u64 = null,
    web_loaded_read_only: ?bool = null,
    web_loaded_source: ?bool = null,
    web_ime_composing: bool = false,
    web_active_code: bool = false,
    web_code_wrap: bool = true,
    web_code_folded: bool = false,
    web_theme_version: u32 = 0,
    web_notes_prefs_version: u64 = 0,
    web_theme_compact: ?bool = null,
    web_theme_density: ?@TypeOf(S.theme.density()) = null,
    web_theme_window_active: ?bool = null,
    web_theme_pad_x: f32 = -1,
    web_focus_requested: bool = false,
    web_ready_seen: bool = false,
    web_dirty_pending: bool = false,
    flushing_web: bool = false,
    web_insert_byte: ?usize = null,
    web_workspace_dirty: bool = true,
    web_bg_floating: ?bool = null,
    web_material_transparency: f32 = -1,
    web_material_blur: f32 = -1,
    web_surface_style: ?S.theme.SurfaceStyle = null,
    web_increase_contrast: ?bool = null,
    web_outline: std.ArrayList(web_editor_mod.OwnedOutlineHeading) = .empty,
    floating_motion: web_editor_mod.Motion = .{},
    reveal_in_finder: ?*const fn ([]const u8) bool = null,
    active_local: ?ActiveLocalFile = null,

    fn syncHostTabPresentation(self: *View, title: []const u8, details: []const u8) void {
        if (PluginWindowHost.forCx(self.cx)) |win_host| {
            win_host.application.workspace.setOwnerTabPresentation(self.owner, title, details);
        }
    }

    fn freeActiveLocal(self: *View) void {
        if (self.active_local) |*local| {
            local.deinit(self.cx.allocator);
            self.active_local = null;
            if (self.web_editor) |web| {
                web.sendRawJson("{\"type\":\"external_conflict_clear\"}") catch {};
            }
        }
    }

    fn pushWebSaveStatus(self: *View, status: []const u8) void {
        const web = self.web_editor orelse return;
        const Payload = struct {
            type: []const u8 = "save_status",
            status: []const u8,
        };
        const json = std.json.Stringify.valueAlloc(self.cx.allocator, Payload{ .status = status }, .{}) catch return;
        defer self.cx.allocator.free(json);
        web.sendRawJson(json) catch {};
    }

    fn pushWebConflictBanner(self: *View, message: []const u8) void {
        const web = self.web_editor orelse return;
        const Payload = struct {
            type: []const u8 = "external_conflict",
            message: []const u8,
        };
        const json = std.json.Stringify.valueAlloc(self.cx.allocator, Payload{ .message = message }, .{}) catch return;
        defer self.cx.allocator.free(json);
        web.sendRawJson(json) catch {};
    }

    fn clearWebConflictBanner(self: *View) void {
        const web = self.web_editor orelse return;
        web.sendRawJson("{\"type\":\"external_conflict_clear\"}") catch {};
    }

    fn saveActiveLocal(self: *View, force: bool) !void {
        const local = if (self.active_local) |*l| l else return;
        if (local.read_only) return error.FileReadOnly;
        self.pushWebSaveStatus("saving");
        const next_stamp = md_file_io.saveFileAtomic(
            self.store.io,
            self.cx.allocator,
            local.file_path,
            local.draft,
            local.stamp,
            force,
        ) catch |err| {
            if (err == error.ExternalConflict) {
                local.conflict = true;
                self.pushWebConflictBanner("磁盘上的文件已被外部修改，请选择重新加载或覆盖保存");
                self.pushWebSaveStatus("error");
            } else {
                self.pushWebSaveStatus("error");
                self.postWebToast("保存失败，请检查文件权限或磁盘空间", true);
            }
            return err;
        };
        local.stamp = next_stamp;
        local.dirty = false;
        local.conflict = false;
        local.revision = self.store.bumpLocalFileRevision(local.note_id) catch local.revision + 1;
        self.clearWebConflictBanner();
        self.pushWebSaveStatus("clean");
        self.postWebToast("已保存", false);
        self.web_workspace_dirty = true;
    }

    fn reloadActiveLocal(self: *View, notify: bool) void {
        const local = if (self.active_local) |*l| l else return;
        const loaded = md_file_io.loadFile(self.store.io, self.cx.allocator, local.file_path) catch {
            if (notify) self.postWebToast("重新加载文件失败", true);
            return;
        };
        self.cx.allocator.free(local.draft);
        local.draft = loaded.body;
        local.stamp = loaded.stamp;
        local.read_only = loaded.read_only;
        local.dirty = false;
        local.conflict = false;
        self.read_revision_seen = (self.read_revision_seen orelse 1) +% 1;
        self.web_loaded_generation = null;
        self.clearWebConflictBanner();
        self.body_dirty = true;
        self.web_workspace_dirty = true;
        if (notify) self.postWebToast("已重新加载磁盘版本", false);
        self.redraw();
    }

    fn checkActiveLocalDiskChange(self: *View) void {
        if (self.active_local == null) return;
        if (self.web_editor != null) {
            self.flushWebDraftSync();
            if (self.disposed) return;
        }
        const local = if (self.active_local) |*l| l else return;
        const changed = md_file_io.checkExternalChange(self.store.io, self.cx.allocator, local.file_path, local.stamp) catch return;
        if (!changed) return;
        if (!local.dirty) {
            self.reloadActiveLocal(false);
            self.postWebToast("检测到外部修改，已自动刷新", false);
        } else {
            local.conflict = true;
            self.pushWebConflictBanner("磁盘上的文件已被外部修改，请选择重新加载或覆盖保存");
        }
    }

    fn importLocalFileToLibrary(self: *View, maybe_note_id: ?[]const u8, requested_library_id: ?[]const u8) void {
        if (self.web_editor != null) {
            self.flushWebDraftSync();
            if (self.disposed) return;
        }
        const a = self.cx.allocator;
        const target_nid: model.NoteId = if (maybe_note_id) |raw|
            (model.NoteId.parse(raw) catch return)
        else if (self.active_local) |local|
            local.note_id
        else
            return;

        var owned_body: ?[]u8 = null;
        defer if (owned_body) |b| a.free(b);
        var owned_path: ?[]u8 = null;
        defer if (owned_path) |p| a.free(p);

        var body_md: []const u8 = "";
        var title_source: []const u8 = "";
        if (self.active_local) |local| {
            if (local.note_id.eql(target_nid)) {
                body_md = local.draft;
                title_source = local.title;
            }
        }
        if (title_source.len == 0) {
            const path = self.store.resolveLocalFilePath(a, target_nid) catch {
                self.postWebToast("无法定位本地文件", true);
                return;
            };
            owned_path = path;
            const loaded = md_file_io.loadFile(self.store.io, a, path) catch {
                self.postWebToast("读取本地文件失败", true);
                return;
            };
            owned_body = loaded.body;
            body_md = loaded.body;
            title_source = std.fs.path.basename(path);
        }
        if (body_md.len > @import("store.zig").max_note_bytes) {
            self.postWebToast("收录失败：文档超过笔记库单篇大小上限", true);
            return;
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var lib_id: ?model.LibraryId = null;
        if (requested_library_id) |raw| {
            if (model.LibraryId.parse(raw)) |parsed| {
                if (!local_files.isLocalLibrary(parsed)) lib_id = parsed;
            } else |_| {}
        }
        if (lib_id == null) {
            const ids = self.store.listLibraryIds(aa, .active) catch &.{};
            if (ids.len != 0) {
                lib_id = ids[0];
            } else {
                lib_id = self.store.createLibrary("外部导入") catch {
                    self.postWebToast("创建「外部导入」笔记库失败", true);
                    return;
                };
            }
        }
        const ext = std.fs.path.extension(title_source);
        const raw_title = if (ext.len != 0 and title_source.len > ext.len)
            title_source[0 .. title_source.len - ext.len]
        else
            title_source;
        var title_buf: [model.max_title * 4]u8 = undefined;
        const note_title = local_files.titleFromPath(raw_title, &title_buf);
        const key = self.store.createNote(lib_id.?, null, note_title) catch {
            self.postWebToast("收录失败：无法创建笔记", true);
            return;
        };
        _ = self.store.changeNote(key, 1, .{ .save = .{ .title = note_title, .body_md = body_md } }) catch {
            self.postWebToast("收录失败：无法写入正文", true);
            return;
        };
        self.tree_dirty = true;
        self.web_workspace_dirty = true;
        self.pushWebWorkspaceState();
        self.postWebToast("已收录到笔记库", false);
        self.redraw();
    }

    fn selectNote(self: *View, key: model.NoteKey) !void {
        if (std.meta.eql(self.key, @as(?model.NoteKey, key)) and self.occupied == null) return;
        try self.finishInput();
        if (self.active_local) |*local| {
            if (self.web_editor != null) {
                self.flushWebDraftSync();
                if (self.disposed) return;
            }
            if (local.dirty) {
                try self.saveActiveLocal(false);
            }
        } else {
            try self.flushDraft();
        }

        if (local_files.isLocalLibrary(key.library_id)) {
            const a = self.cx.allocator;
            const file_path = try self.store.resolveLocalFilePath(a, key.note_id);
            errdefer a.free(file_path);
            const loaded = try md_file_io.loadFile(self.store.io, a, file_path);
            errdefer a.free(loaded.body);
            var title_buf: [model.max_title * 4]u8 = undefined;
            const title = try a.dupe(u8, local_files.titleFromPath(file_path, &title_buf));
            errdefer a.free(title);
            var revision: u64 = 1;
            if (self.store.loadLocalLibraryState(a)) |parsed| {
                defer parsed.deinit();
                if (parsed.value.entryIndex(key.note_id)) |idx| {
                    revision = parsed.value.entries[idx].revision;
                }
            } else |_| {}
            if (self.lease) |old| try self.documents.release(old);
            self.lease = null;
            self.freeActiveLocal();
            self.active_local = .{
                .note_id = key.note_id,
                .file_path = file_path,
                .title = title,
                .draft = loaded.body,
                .stamp = loaded.stamp,
                .read_only = loaded.read_only,
                .dirty = false,
                .conflict = false,
                .revision = revision,
            };
            self.cancelImagePicker();
            self.cancelExportPicker();
            if (self.export_job == null) self.setExportStatus(null);
            self.body_generation_seen = null;
            self.read_revision_seen = (self.read_revision_seen orelse 0) +% 1;
            self.web_insert_byte = null;
            self.clearImportInput();
            self.import_feedback = .idle;
            self.syncImportFeedback();
            self.occupied = null;
            self.lock_failure = null;
            self.scroll_restore = 0;
            self.key = key;
            self.showCard(.none);
            self.directory = null;
            self.directory_selected = false;
            self.editing = !loaded.read_only;
            self.reading_caret = null;
            self.editor_offset = 0;
            self.source_mode = false;
            self.reading_mode = false;
            self.source_range = null;
            self.title_invalid = false;
            self.title_rejected = false;
            self.title_dirty = false;
            self.body_dirty = true;
            self.tree_dirty = true;
            self.web_workspace_dirty = true;
            self.focus_pending = true;
            self.clearError();
            self.syncHostTabPresentation(title, file_path);
            self.store.rememberNote(key) catch |err| std.log.warn("remember Note: {s}", .{@errorName(err)});
            return;
        }

        // Load and acquire the next lease before releasing the existing view.
        // A read or save failure leaves the original editor mounted.
        var committed = try self.store.loadNote(self.cx.allocator, key, .active);
        defer committed.deinit();
        var library = try self.store.loadLibrary(self.cx.allocator, key.library_id, .active);
        defer library.deinit();
        const folder = committed.value.folder_id;
        const depth = library.value.folderDepth(folder) orelse return error.Unavailable;
        const access = try self.documents.open(key, self.owner);
        const next_lease: ?sessions.Lease = switch (access) {
            .lease => |lease| lease,
            .occupied => null,
        };
        errdefer if (next_lease) |lease| self.documents.release(lease) catch {};
        if (self.lease) |old| try self.documents.release(old);
        self.freeActiveLocal();
        self.syncHostTabPresentation("我的笔记", "我的笔记");
        self.cancelImagePicker();
        self.cancelExportPicker();
        if (self.export_job == null) self.setExportStatus(null);
        self.lease = next_lease;
        self.body_generation_seen = null;
        self.read_revision_seen = null;
        self.web_insert_byte = null;
        self.clearImportInput();
        self.import_feedback = .idle;
        self.syncImportFeedback();
        self.occupied = switch (access) {
            .lease => null,
            .occupied => |owner| owner,
        };
        self.lock_failure = null;
        if (!std.meta.eql(self.key, @as(?model.NoteKey, key))) self.scroll_restore = 0;
        self.key = key;
        self.showCard(.none);
        self.directory = .{ .library = key.library_id, .folder = folder, .depth = depth };
        self.directory_selected = false;
        self.expandDirectoryPath(library.value, folder);
        self.editing = false;
        self.reading_caret = null;
        self.editor_offset = if (next_lease) |lease| (try self.documents.state(lease)).selection.head else 0;
        self.source_mode = false;
        self.reading_mode = false;
        self.source_range = null;
        self.title_invalid = false;
        self.title_rejected = false;
        self.title_dirty = false;
        self.body_dirty = true;
        self.tree_dirty = true;
        self.focus_pending = true;
        self.clearError();
        if (self.compact == true) {
            self.tree_preference = false;
            self.layout_dirty = true;
        }
        // Opening a writable Note exposes its actual editing surface at once.
        self.editing = self.lease != null and !committed.value.read_only;
        self.store.rememberNote(key) catch |err| std.log.warn("remember Note: {s}", .{@errorName(err)});
    }

    fn beginEditing(self: *View, offset: usize) !void {
        try self.finishInput();
        const lease = self.lease orelse return;
        if ((try self.documents.snapshot(lease)).read_only) return;
        self.editor_offset = offset;
        self.reading_caret = null;
        self.editing = true;
        self.source_mode = false;
        self.reading_mode = false;
        self.focus_pending = true;
        self.body_dirty = true;
        self.redraw();
    }

    fn perform(self: *View, action: Action) !void {
        switch (action) {
            .select_note => |key| {
                try self.selectNote(key);
                if (self.card == .tree) {
                    self.showCard(.none);
                    self.focusDocument();
                }
            },
            .focus_editor => |key| {
                if (self.documents.ownerFor(key)) |owner| {
                    const callback = self.focus_content orelse return error.DocumentInUse;
                    if (!callback.focus(callback.context, owner)) return error.DocumentInUse;
                } else {
                    try self.selectNote(key);
                    self.focusDocument();
                }
            },
            .select_directory => |directory| {
                self.directory = directory;
                self.directory_selected = true;
                self.tree_dirty = true;
                if (self.card == .tree) {
                    if (self.collapsedIndex(directory)) |index| _ = self.collapsed_branches.swapRemove(index);
                    self.cx.setFocus(self.path_button);
                    if (self.key == null) try self.updateBreadcrumb();
                }
                if (self.key == null) self.body_dirty = true;
            },
            .append_block => {
                if (self.web_editor != null) {
                    self.focusDocument();
                    return;
                }
                const lease = self.lease orelse return;
                try self.beginEditing((try self.documents.snapshot(lease)).body_md.len);
            },
            .end_block => {
                try self.finishInput();
                self.editing = false;
                if (self.web_editor) |web| web.releaseFocus();
                self.cx.setFocus(self.root);
                self.syncDocumentTools();
            },
            .toggle_source => {
                if (self.key == null) return;
                try self.finishInput();
                self.showCard(.none);
                if (self.web_editor) |web| {
                    self.source_mode = !self.source_mode;
                    if (self.source_mode) self.reading_mode = false;
                    if (self.body_mode) |*mode| mode.source = self.source_mode;
                    if (self.body_mode) |mode| self.applyDocumentPermission(mode);
                    const effective_ro = (if (self.body_mode) |m| m.read_only else false) or self.reading_mode;
                    web.setMode(.{
                        .mode = if (self.source_mode) "source" else "rich",
                        .read_only = effective_ro,
                        .compact = self.compact == true,
                    }) catch {};
                    self.web_loaded_source = self.source_mode;
                    self.web_loaded_read_only = effective_ro;
                    self.syncDocumentTools();
                    self.focusDocument();
                    self.redraw();
                    return;
                }
                if (self.editing_row != null) {
                    const input = self.input.?;
                    self.source_mode = !self.source_mode;
                    if (self.source_mode) self.reading_mode = false;
                    if (self.body_mode) |*mode| mode.source = self.source_mode;
                    if (self.source_mode) {
                        self.suspendSyntax();
                        self.cancelImagePoll();
                        for (self.images.items) |image| image.pause();
                        _ = try input.state.setLineImages(&.{});
                    }
                    if (self.body_mode) |mode| self.applyDocumentPermission(mode);
                    input.state.invalidateProjection();
                    self.syncDocumentTools();
                    self.cx.setFocus(input.input);
                    return;
                }
                const offset = if (self.input) |input| input.state.cursor.offset else null;
                self.source_mode = !self.source_mode;
                if (self.source_mode) self.reading_mode = false;
                self.editing = false;
                if (self.source_mode) self.editor_offset = offset else self.reading_caret = offset;
                self.focus_pending = true;
                self.body_dirty = true;
            },
            .toggle_reading_mode => {
                if (self.key == null) return;
                try self.finishInput();
                self.showCard(.none);
                self.reading_mode = !self.reading_mode;
                if (self.reading_mode and self.source_mode) {
                    self.source_mode = false;
                    if (self.body_mode) |*mode| mode.source = false;
                }
                if (self.body_mode) |mode| self.applyDocumentPermission(mode);
                if (self.web_editor) |web| {
                    const effective_ro = (if (self.body_mode) |m| m.read_only else false) or self.reading_mode;
                    web.setMode(.{
                        .mode = if (self.source_mode) "source" else "rich",
                        .read_only = effective_ro,
                        .compact = self.compact == true,
                    }) catch {};
                    self.web_loaded_read_only = effective_ro;
                    self.web_loaded_source = self.source_mode;
                }
                if (self.input) |input| {
                    input.state.invalidateProjection();
                    self.cx.setFocus(input.input);
                }
                self.syncDocumentTools();
                self.redraw();
            },
            .copy_note_reference => {
                const key = self.key orelse return;
                const lease = self.lease orelse return;
                try self.copyReference(key, (try self.documents.snapshot(lease)).title);
            },
            .preview_editor_image => try self.previewEditorImage(),
            .export_document => |request| {
                if (request.key == null or !std.meta.eql(self.key, request.key)) return error.RevisionChanged;
                try self.chooseExport(request.format);
            },
            .toggle_read_only => {
                if (self.lock_mode != null) return;
                if (self.import_ticket != null or self.import_waiting_for_editor) {
                    self.lock_choice.set(true);
                } else {
                    try self.commitReadOnly();
                }
            },
            .wait_to_lock => {
                self.lock_choice.set(false);
                if (self.import_ticket == null and !self.import_waiting_for_editor) return self.commitReadOnly();
                self.lock_after_import = true;
                if (self.import_feedback == .failed) self.retryImport();
            },
            .cancel_import_and_lock => {
                self.lock_choice.set(false);
                self.cancelImport();
                try self.commitReadOnly();
            },
            .create => |request| self.openCreate(request),
            .manage => |request| {
                if (request == .recent) self.showCard(.none);
                if (request == .move or request == .delete) {
                    try self.finishInput();
                    try self.flushDraft();
                }
                try self.manager.show(request);
            },
            .browse_tree => {
                if (self.workspace_rail_host != null) {
                    self.tree_preference = true;
                    self.showCard(.none);
                    self.focus_tree = true;
                    self.layout_dirty = true;
                } else if (self.floating_header == null and self.treePinned()) {
                    self.showCard(.none);
                    self.focus_tree = true;
                } else {
                    self.showCard(if (self.card == .tree) .none else .tree);
                    self.focus_tree = self.card == .tree;
                }
            },
            .toggle_tree => {
                if (self.web_editor) |web| {
                    if (self.floating_header != null) {
                        self.setFloatingSidebarOpenImpl(!self.floating_sidebar_open);
                    } else {
                        web.execCommand("toggle_sidebar", null) catch {};
                    }
                    return;
                }
                if (self.floating_header != null) {
                    try self.perform(.browse_tree);
                } else {
                    self.tree_preference = !self.treePinned();
                    self.showCard(.none);
                    self.layout_dirty = true;
                }
            },
            .toggle_outline => {
                if (self.card == .outline) return self.showCard(.none);
                if (self.key == null) return;
                try self.rebuildOutline();
                self.showCard(.outline);
            },
            .dismiss_card => {
                if (self.card == .none and self.floating_header == null) {
                    self.tree_preference = false;
                    self.layout_dirty = true;
                    return;
                }
                self.showCard(.none);
                self.focusDocument();
            },
            .jump_to_heading => |target| {
                if (self.card != .outline or !std.meta.eql(self.key orelse return, target.key)) return;
                try self.finishInput();
                const input = self.input orelse return;
                if (self.outline_dirty or self.body_dirty or input.state.doc.revision != target.revision) return;
                if (self.compact == true) self.showCard(.none);
                _ = self.revealEditorRange(.{ .start = target.offset, .end = target.offset }, true);
                self.focusDocument();
            },
            .jump_to_web_heading => |target| {
                if (self.card != .outline or !std.meta.eql(self.key orelse return, target.key)) return;
                try self.finishInput();
                const web = self.web_editor orelse return;
                if (self.compact == true) self.showCard(.none);
                web.jumpToHeading(target.block_index, target.byte_offset) catch {};
                self.focusDocument();
            },
            .find_document => try self.openDocumentFind(),
            .undo => |redo| {
                const lease = self.lease orelse return;
                const saved = try self.documents.state(lease);
                if (saved.read_only) return;
                if (self.web_editor) |web| {
                    if (self.reading_mode or self.web_ime_composing) return;
                    web.execCommand(if (redo) "redo" else "undo", null) catch {};
                    self.focusDocument();
                    return;
                }
                if (self.input) |input| {
                    // A hidden image can commit while a retained widget still
                    // paints the previous revision. Undo the canonical note,
                    // never apply its offsets to a stale native buffer.
                    if (!self.body_dirty or self.body_generation_seen == saved.body_generation) return self.applyHistory(input.state, redo);
                }
                const changed = if (redo) try self.documents.redo(saved.stamp) else try self.documents.undo(saved.stamp);
                if (changed) {
                    const landed = try self.documents.state(lease);
                    self.afterDocumentChange(landed.body_generation);
                    self.body_dirty = true;
                }
            },
            .search => {
                if (self.search_open) {
                    self.search.focus();
                    return;
                }
                try self.finishInput();
                try self.flushDraft();
                if (self.search_origin == null) {
                    const document_scroll = if (self.input) |input| input.state.vl_state else null;
                    self.search_origin = .{
                        .key = self.key,
                        .scroll = self.body_scroll.state.scroll_y,
                        .editor_scroll = if (document_scroll) |list| list.scroll_state.scroll_y else null,
                        .selection = self.searchSelection(),
                    };
                    self.search.setDirectory(self.directory);
                }
                self.showSearch(true);
                self.search.focus();
            },
            .search_back => {
                const origin = self.search_origin orelse return;
                if (origin.key) |key| {
                    try self.selectNote(key);
                    self.scroll_restore = origin.scroll;
                    self.editor_scroll_restore = origin.editor_scroll;
                    if (origin.selection) |selection| try self.restoreSearchSelection(selection);
                } else {
                    try self.finishInput();
                    if (self.lease) |lease| try self.documents.release(lease);
                    self.lease = null;
                    self.key = null;
                    self.occupied = null;
                    self.editing = false;
                    self.body_dirty = true;
                }
                self.search_origin = null;
                self.showSearch(false);
                self.focusDocument();
            },
            .search_hit => |source| {
                try self.selectSource(source);
                self.showSearch(false);
                self.focusDocument();
            },
            .source_ref => |source| {
                try self.selectSource(source);
                self.search_origin = null;
                self.showSearch(false);
            },
            .format_inline => |mark| {
                if (self.web_editor) |web| {
                    if (self.reading_mode or self.web_ime_composing) return;
                    const lease = self.lease orelse return;
                    if ((try self.documents.state(lease)).read_only) return;
                    const cmd = switch (mark) {
                        .bold => "bold",
                        .italic => "italic",
                        .strikethrough => "strike",
                        .code => "inline_code",
                    };
                    web.execCommand(cmd, null) catch {};
                    self.focusDocument();
                    return;
                }
                const input = self.input orelse return;
                if (self.source_mode or input.state.imeIsComposing()) return;
                const lease = self.lease orelse return;
                if ((try self.documents.state(lease)).read_only) return;
                const body = input.state.getText();
                var sel_start: usize = undefined;
                var sel_end: usize = undefined;
                if (input.state.cursor.selection()) |sel| {
                    sel_start = sel.start;
                    sel_end = sel.end;
                } else {
                    sel_start = input.state.cursor.offset;
                    sel_end = sel_start;
                }
                const edit = try editor.toggleInlineMarkEdit(self.cx.allocator, body, sel_start, sel_end, mark);
                defer self.cx.allocator.free(edit.replacement);
                try input.state.replaceRangeWithSelection(edit.start, edit.end, edit.replacement, .{
                    .anchor = edit.start + edit.sel_start,
                    .head = edit.start + edit.sel_end,
                });
            },
            .insert_link => {
                if (self.web_editor) |web| {
                    if (self.reading_mode or self.web_ime_composing) return;
                    const lease = self.lease orelse return;
                    if ((try self.documents.state(lease)).read_only) return;
                    web.execCommand("link", null) catch {};
                    self.focusDocument();
                    return;
                }
                const input = self.input orelse return;
                if (self.source_mode or input.state.imeIsComposing()) return;
                const lease = self.lease orelse return;
                if ((try self.documents.state(lease)).read_only) return;
                const body = input.state.getText();
                var sel_start: usize = undefined;
                var sel_end: usize = undefined;
                if (input.state.cursor.selection()) |sel| {
                    sel_start = sel.start;
                    sel_end = sel.end;
                } else {
                    sel_start = input.state.cursor.offset;
                    sel_end = sel_start;
                }
                const url = blk: {
                    var clip = (editor_clipboard.read(self.cx) catch null) orelse break :blk try self.cx.allocator.dupe(u8, "https://");
                    defer clip.deinit();
                    const text = switch (clip.input) {
                        .clipboard => |v| v,
                        .file => |v| v,
                    };
                    if (std.mem.indexOf(u8, text, "://") != null) break :blk try self.cx.allocator.dupe(u8, text);
                    break :blk try self.cx.allocator.dupe(u8, "https://");
                };
                defer self.cx.allocator.free(url);
                const edit = try editor.insertLinkEdit(self.cx.allocator, body, sel_start, sel_end, url);
                defer self.cx.allocator.free(edit.replacement);
                try input.state.replaceRangeWithSelection(edit.start, edit.end, edit.replacement, .{
                    .anchor = edit.start + edit.sel_start,
                    .head = edit.start + edit.sel_end,
                });
            },
            .toggle_task_marker => |task| {
                if (!std.meta.eql(self.lease, @as(?sessions.Lease, task.lease))) return;
                const input = self.input orelse return;
                if (input.state.read_only or input.state.imeIsComposing() or self.source_mode or input.state.doc.revision != task.revision) return;
                const body = input.state.getText();
                if (task.byte > body.len or (task.marker_len != 2 and task.marker_len != 3) or body.len - task.byte < task.marker_len) return;
                const marker = body[task.byte..][0..task.marker_len];
                if (marker[0] != '[' or marker[marker.len - 1] != ']') return;
                if (marker.len == 3 and !(marker[1] == ' ' or marker[1] == 'x' or marker[1] == 'X')) return;
                if ((marker.len == 3 and marker[1] != ' ') != task.checked) return;
                const caret = input.state.cursor.offset;
                const anchor = input.state.cursor.anchor orelse caret;
                try input.state.replaceRangeWithSelection(task.byte + 1, task.byte + marker.len - 1, if (task.checked) " " else "x", .{
                    .anchor = anchor + @intFromBool(marker.len == 2 and anchor > task.byte + 1),
                    .head = caret + @intFromBool(marker.len == 2 and caret > task.byte + 1),
                });
            },
            .insert_block => |kind| {
                self.insert_menu.open.set(false);
                if (self.web_editor) |web| {
                    if (self.reading_mode or self.web_ime_composing) return;
                    const lease = self.lease orelse return;
                    if ((try self.documents.state(lease)).read_only) return;
                    const cmd = switch (kind) {
                        .heading1 => "h1",
                        .heading2 => "h2",
                        .heading3 => "h3",
                        .bullet => "bullet_list",
                        .ordered => "ordered_list",
                        .task => "task_list",
                        .quote => "quote",
                        .code => "code_block",
                        .table => "table",
                        .divider => "hr",
                    };
                    web.execCommand(cmd, null) catch {};
                    self.focusDocument();
                    return;
                }
                const input = self.input orelse return;
                if (self.source_mode) return;
                const lease = self.lease orelse return;
                if ((try self.documents.state(lease)).read_only) return;
                const snippet = editor.blockSnippet(kind);
                const caret = input.state.cursor.offset;
                const body = input.state.getText();
                // Start the block on its own line: prepend a newline unless the
                // caret already sits at the beginning of a line.
                const at_line_start = caret == 0 or (caret <= body.len and body[caret - 1] == '\n');
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(self.cx.allocator);
                if (!at_line_start) try buf.append(self.cx.allocator, '\n');
                try buf.appendSlice(self.cx.allocator, snippet.text);
                const lead: usize = if (at_line_start) 0 else 1;
                const target = caret + lead + snippet.caret;
                try input.state.replaceRangeWithSelection(caret, caret, buf.items, .{ .anchor = target, .head = target });
                self.cx.setFocus(input.input);
            },
            .copy_code_block => {
                if (self.web_editor) |web| {
                    web.execCommand("copy_code", null) catch {};
                    return;
                }
                const code = self.activeCode() orelse return;
                const allocator = self.cx.allocator;
                const text = try rich_projection.copyCodeBlock(allocator, code.tree, code.source, code.index);
                defer allocator.free(text);
                if (!ui.platform_services.clipboardSetText(self.cx.system_sdk, text)) return error.ClipboardUnavailable;
            },
            .toggle_code_wrap => {
                if (self.web_editor) |web| {
                    web.execCommand("toggle_code_wrap", null) catch {};
                    return;
                }
                _ = self.activeCode() orelse return;
                self.wrap_code = !self.wrap_code;
                const input = self.input.?;
                input.state.invalidateProjection();
                self.redraw();
            },
            .code_control => |target| {
                const input = self.input orelse return;
                if (input.state.doc.revision != target.revision or input.state.imeIsComposing()) return;
                const tree = self.syntax_cache.get(target.revision) orelse return;
                const index = rich_projection.codeAncestor(tree, target.start) orelse return;
                if (tree.nodes[index].range.start != target.start) return;
                switch (target.action) {
                    .copy => {
                        const text = try rich_projection.copyCodeBlock(self.cx.allocator, tree, input.state.getText(), index);
                        defer self.cx.allocator.free(text);
                        if (!ui.platform_services.clipboardSetText(self.cx.system_sdk, text)) return error.ClipboardUnavailable;
                    },
                    .wrap, .fold => {
                        if (target.action == .fold) {
                            if (self.foldedCode(target.start)) |slot| {
                                _ = self.folded_codes.orderedRemove(slot);
                            } else {
                                const first = tree.lineAt(target.start) orelse return;
                                const body_start = if (first + 1 < tree.lines.len) tree.lines[first + 1].raw.start else tree.nodes[index].range.end;
                                try self.folded_codes.append(self.cx.allocator, .{ .start = target.start, .body_start = body_start, .end = tree.nodes[index].range.end });
                                _ = input.state.setAccessibilitySelection(@intCast(target.start), @intCast(target.start));
                                self.cx.setFocus(self.root);
                            }
                        } else if (std.mem.indexOfScalar(usize, self.unwrapped_codes.items, target.start)) |slot| {
                            _ = self.unwrapped_codes.orderedRemove(slot);
                        } else try self.unwrapped_codes.append(self.cx.allocator, target.start);
                        input.state.invalidateProjection();
                        self.redraw();
                    },
                }
            },
            .move_canvas_block => |move| try self.moveCanvasBlock(move),
            .open_insert_menu => self.insert_menu.open.set(!self.insert_menu.open.peek()),
            .slash_insert => |kind| {
                const palette = self.slash_palette orelse return;
                const input = self.input orelse return;
                if (self.source_mode or self.reading_mode or input.state.read_only or input.state.imeIsComposing()) return;
                if (input.state.doc.revision != palette.revision) return;
                const body = input.state.getText();
                if (palette.query_start > palette.query_end or palette.query_end > body.len) return;
                const snippet = editor.blockSnippet(kind);
                const target = palette.query_start + snippet.caret;
                try input.state.replaceRangeWithSelection(palette.query_start, palette.query_end, snippet.text, .{ .anchor = target, .head = target });
                palette.open = false;
                palette.root.setDisplay(.none);
                self.cx.setFocus(input.input);
            },
        }
    }

    fn showSearch(self: *View, shown: bool) void {
        if (shown) self.showCard(.none);
        self.search_open = shown;
        self.main.setDisplay(if (shown) .none else .flex);
        self.syncToolbarVisibility();
        self.search.root.setDisplay(if (shown) .flex else .none);
        self.search.setActive(self.active and shown);
        if (shown) {
            self.cancelImagePoll();
            self.suspendSyntax();
            for (self.images.items) |image| image.pause();
        }
        self.syncDocumentTools();
        self.layout_dirty = true;
    }

    fn syncToolbarVisibility(self: *View) void {
        if (self.floating_header) |slots| {
            const display: @TypeOf(self.toolbar.style.display) = if (self.search_open) .none else .flex;
            slots.document.setDisplay(display);
            self.path_slot.setDisplay(display);
            slots.separator.setDisplay(display);
        }
    }

    fn treePinned(self: *const View) bool {
        return self.tree_preference orelse (self.compact != true);
    }

    fn showCard(self: *View, card: Card) void {
        if (self.card == card) return;
        if (self.card == .outline and self.source_mode) self.suspendSyntax();
        if (self.card == .search) {
            if (self.find_view.input_result.state.imeIsComposing()) self.find_view.input_result.state.cancelImeComposition();
            self.find_model.close();
            self.find_model.composing = false;
            self.find_reveal = false;
        }
        self.card = card;
        switch (card) {
            .tree => self.cx.setFocus(self.path_button),
            .outline => self.cx.setFocus(self.outline_button),
            else => {},
        }
        self.layout_dirty = true;
        self.redraw();
    }

    fn currentBody(self: *View) ![]const u8 {
        if (self.lease) |lease| return (try self.documents.snapshot(lease)).body_md;
        if (self.input) |input| return input.state.getText();
        return "";
    }

    fn rebuildOutline(self: *View) !void {
        const a = self.cx.allocator;
        const scope = try self.replaceContent(self.outline_rows, &self.outline_scope);
        if (self.web_editor != null) {
            try self.appendWebOutlineRows(scope);
            if (self.outline_rows.children.items.len == 0) {
                const empty = try ui.text(self.cx, "此文档没有标题", S.text(12, 400, S.theme.current().fg_2));
                S.theme.bindInk(empty, "fg_2");
                empty.setStyleInline(a, .{ .height = .{ .px = S.outline_row_height }, .padding = .{ .left = 8, .top = 5 } });
                try self.outline_rows.appendChild(a, empty);
            }
            self.outline_dirty = false;
            self.layout_dirty = true;
            return;
        }
        const tree = if (self.input) |input| self.syntax_cache.get(input.state.doc.revision) else null;
        if (tree) |parsed| try self.appendOutlineRows(scope, parsed);
        if (self.outline_rows.children.items.len == 0) {
            const unavailable = if (self.input) |input| self.syntax_cache.fallback_revision == input.state.doc.revision else false;
            const status = if (tree != null) "此文档没有标题" else if (unavailable) "无法生成此文档的目录" else "正在生成目录…";
            const empty = try ui.text(self.cx, status, S.text(12, 400, S.theme.current().fg_2));
            S.theme.bindInk(empty, "fg_2");
            empty.setStyleInline(a, .{ .height = .{ .px = S.outline_row_height }, .padding = .{ .left = 8, .top = 5 } });
            try self.outline_rows.appendChild(a, empty);
        }
        self.outline_dirty = false;
        self.layout_dirty = true;
    }

    fn appendWebOutlineRows(self: *View, scope: *ui.Scope) !void {
        const a = self.cx.allocator;
        const key = self.key orelse return;
        var display_buf: std.ArrayList(u8) = .empty;
        defer display_buf.deinit(a);
        for (self.web_outline.items) |h| {
            if (h.text.len == 0) continue;
            display_buf.clearRetainingCapacity();
            if (h.number.len != 0) {
                try display_buf.appendSlice(a, h.number);
                try display_buf.appendSlice(a, "  ");
            }
            try display_buf.appendSlice(a, h.text);
            const click = try scope.createState(Click, .{ .view = self, .action = .{ .jump_to_web_heading = .{
                .key = key,
                .block_index = h.block_index,
                .byte_offset = h.byte_offset,
            } } });
            const lvl = @max(@as(u8, 1), @min(@as(u8, 6), h.level));
            const row = try ui.widgets.Button(.{
                .variant = .ghost,
                .a11y_label = try scope.createText(display_buf.items, .{}),
                .base_style = ui.BoxStyle{
                    .width = .fill(),
                    .height = .{ .px = S.outline_row_height },
                    .justify = .start,
                    .padding = .{ .left = 8 + 10 * @as(f32, @floatFromInt(lvl - 1)), .right = 8 },
                    .border = .{ .radius = 6 },
                    .flex_shrink = 0,
                    .overflow_hidden = true,
                },
                .on_click = self.cx.on(Click, click, Click.invoke),
            }).mount(scope, self.cx);
            row.meta.ownership.meta.test_id = "notes.outline.heading";
            var style = S.text(12.5, if (lvl <= 2) 550 else 400, S.theme.current().fg_1);
            style.text_overflow = .ellipsis;
            style.selectable = false;
            const label = try ui.text(self.cx, "", style);
            try label.setTextContent(a, display_buf.items);
            S.theme.bindInk(label, "fg_1");
            label.setStyleInline(a, .{ .width = .fill(), .min_width = 0 });
            try row.appendChild(a, label);
            try self.outline_rows.appendChild(a, row);
        }
    }

    fn appendOutlineRows(self: *View, scope: *ui.Scope, tree: *const markdown_document.Parsed) !void {
        const a = self.cx.allocator;
        const input = self.input.?;
        const body = input.state.getText();
        var title: std.ArrayList(u8) = .empty;
        defer title.deinit(a);
        var i: usize = 0;
        while (i < tree.lines.len) {
            const first = tree.lines[i];
            i += 1;
            const id = first.block orelse continue;
            const heading = tree.nodes[id];
            if (heading.kind != .heading) continue;
            title.clearRetainingCapacity();
            var line = first;
            while (true) {
                // Parser-resolved visible ranges omit container prefixes, closing
                // ATX hashes and Setext underlines. Keep inline source intact.
                if (line.role != .heading_underline) {
                    const part = std.mem.trim(u8, line.visible.text(body), " \t");
                    if (part.len != 0) {
                        if (title.items.len != 0) try title.append(a, ' ');
                        try title.appendSlice(a, part);
                    }
                }
                if (i == tree.lines.len or tree.lines[i].block != id) break;
                line = tree.lines[i];
                i += 1;
            }
            if (title.items.len == 0) continue;
            const click = try scope.createState(Click, .{ .view = self, .action = .{ .jump_to_heading = .{
                .key = self.key.?,
                .revision = input.state.doc.revision,
                .offset = heading.range.start,
            } } });
            const row = try ui.widgets.Button(.{
                .variant = .ghost,
                .a11y_label = try scope.createText(title.items, .{}),
                .base_style = ui.BoxStyle{
                    .width = .fill(),
                    .height = .{ .px = S.outline_row_height },
                    .justify = .start,
                    .padding = .{ .left = 8 + 10 * @as(f32, @floatFromInt(heading.heading_level - 1)), .right = 8 },
                    .border = .{ .radius = 6 },
                    .flex_shrink = 0,
                    .overflow_hidden = true,
                },
                .on_click = self.cx.on(Click, click, Click.invoke),
            }).mount(scope, self.cx);
            row.meta.ownership.meta.test_id = "notes.outline.heading";
            var style = S.text(12.5, if (heading.heading_level <= 2) 550 else 400, S.theme.current().fg_1);
            style.text_overflow = .ellipsis;
            style.selectable = false;
            const label = try ui.text(self.cx, "", style);
            try label.setTextContent(a, title.items);
            S.theme.bindInk(label, "fg_1");
            label.setStyleInline(a, .{ .width = .fill(), .min_width = 0 });
            try row.appendChild(a, label);
            try self.outline_rows.appendChild(a, row);
        }
    }

    fn openDocumentFind(self: *View) !void {
        if (self.key == null) return;
        if (self.card != .search) {
            try self.finishInput();
            self.flushWebDraftSync();
            if (self.disposed) return;
            try self.find_model.setSource(try self.currentBody());
            self.find_model.open = true;
            self.showCard(.search);
            self.find_view.root.setDisplay(.flex);
            self.findChanged();
        }
        self.find_view.focus();
    }

    fn findChanged(self: *View) void {
        self.find_view.refresh();
        self.find_theme = self.cx.theme_version;
        self.find_reveal = true;
        if (self.web_editor) |web| {
            web.find(self.find_model.query.items, true, "update") catch {};
        }
        self.redraw();
    }

    fn findQuery(raw: ?*anyopaque, _: []const u8) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.findChanged();
    }

    fn findNext(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        if (self.web_editor) |web| {
            web.find(self.find_model.query.items, true, "next") catch {};
            self.redraw();
            return;
        }
        self.find_model.next();
        self.find_view.refresh();
        self.find_theme = self.cx.theme_version;
        self.find_reveal = true;
        self.redraw();
    }

    fn findPrevious(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        if (self.web_editor) |web| {
            web.find(self.find_model.query.items, true, "prev") catch {};
            self.redraw();
            return;
        }
        self.find_model.previous();
        self.find_view.refresh();
        self.find_theme = self.cx.theme_version;
        self.find_reveal = true;
        self.redraw();
    }

    fn findClose(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.find_model.external_counts = null;
        if (self.web_editor) |web| {
            web.find("", false, "clear") catch {};
        }
        self.enqueue(.dismiss_card);
    }

    fn currentFindMatch(self: *const View) ?terminal_search.Model.Match {
        if (self.card != .search) return null;
        return self.find_model.match(self.find_model.currentIndex() orelse return null);
    }

    fn revealEditorRange(self: *View, range: terminal_search.Model.Match, align_top: bool) bool {
        const input = self.input orelse return false;
        const a11y = input.input.behavior.interaction.a11y orelse return false;
        const text = a11y.editable_text orelse return false;
        const start: u32 = @intCast(range.start);
        const end: u32 = @intCast(range.end);
        _ = input.state.setAccessibilitySelection(start, end);
        if (text.scroll_into_view) |scroll| _ = scroll(text.context, start, end, align_top);
        return true;
    }

    fn searchSelection(self: *View) ?SearchSelection {
        const input = self.input orelse return null;
        const lease = self.lease orelse return null;
        const document = self.documents.state(lease) catch return null;
        if (self.body_generation_seen != document.body_generation) return null;
        return .{
            .revision = document.stamp.base_revision,
            .source = self.source_mode,
            .editing = self.editing,
            .anchor = @intCast(input.state.cursor.anchor orelse input.state.cursor.offset),
            .caret = @intCast(input.state.cursor.offset),
        };
    }

    fn restoreSearchSelection(self: *View, selection: SearchSelection) !void {
        const lease = self.lease orelse return;
        const document = try self.documents.snapshot(lease);
        if (document.stamp.base_revision != selection.revision or document.dirty) return;
        if (self.body_dirty or self.input == null or self.source_mode != selection.source or self.editing != selection.editing) {
            self.editing = selection.editing;
            self.source_mode = selection.source;
            self.focus_pending = true;
            self.body_dirty = true;
        }
        self.search_selection_restore = selection;
    }

    fn searchBack(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        self.enqueue(.search_back);
    }

    fn searchOpen(raw: *anyopaque, source: queries.SourceRef) void {
        const self: *View = @ptrCast(@alignCast(raw));
        self.enqueue(.{ .search_hit = source });
    }

    fn selectSource(self: *View, source: queries.SourceRef) !void {
        const resolver: queries.Queries = .{ .store = self.store };
        const resolved = try resolver.resolveSource(self.cx.allocator, source, null);
        if (resolved.state == .deleted) {
            try self.manager.show(.recent);
            self.setBanner("笔记已删除", false);
            return;
        }
        try self.selectNote(source.key);
        const draft_dirty = if (self.lease) |lease| (try self.documents.snapshot(lease)).dirty else false;
        if (resolved.state == .current and !draft_dirty) {
            self.source_range = .{ .revision = source.revision, .range = resolved.range.? };
            if (self.input == null and self.web_editor == null) self.body_dirty = true;
        } else {
            self.source_range = null;
            if (!draft_dirty) self.scroll_restore = 0;
            self.setBanner("内容已更新", false);
        }
        self.redraw();
    }

    fn enqueue(self: *View, action: Action) void {
        if (!self.active or self.disposed) return;
        // A deferred export click must not silently move to a note
        // selected after the event but before the AppKit sheet opens.
        self.pending = switch (action) {
            .export_document => |request| .{ .export_document = .{ .format = request.format, .key = self.key orelse return } },
            else => action,
        };
        self.redraw();
    }

    fn redraw(self: *View) void {
        if (!self.active or self.disposed) return;
        self.render_counts.redraws += 1;
        self.cx.requestRedraw();
    }

    fn refreshCommitted(self: *View) !void {
        if (self.web_ime_composing) return;
        if (self.input) |input| if (input.state.imeIsComposing()) return;
        if (self.title) |title| if (title.state.imeIsComposing()) return;
        if (self.title_invalid or self.title_rejected) return;
        if (self.web_dirty_pending) {
            self.flushWebDraftSync();
            if (self.disposed) return;
        }
        if (self.active_local != null) {
            self.checkActiveLocalDiskChange();
            self.committed_dirty = false;
            return;
        }
        if (self.lease) |lease| {
            const before = try self.documents.state(lease);
            if (before.saving != null) return;
            if (self.input) |input| if (self.body_generation_seen == before.body_generation and input.state.doc.totalLength() == before.body_len) {
                try self.documents.setSelection(before.stamp, .{
                    .anchor = input.state.cursor.anchor orelse input.state.cursor.offset,
                    .head = input.state.cursor.offset,
                });
            };
            const refreshed = try self.documents.refreshCommitted(lease);
            const current = try self.documents.state(lease);
            if (refreshed or self.body_generation_seen != current.body_generation) {
                self.body_dirty = true;
                self.outline_dirty = true;
                self.source_range = null;
                try self.find_model.setSource((try self.documents.snapshot(lease)).body_md);
                self.find_view.refresh();
            }
        } else if (self.key != null) {
            self.body_dirty = true;
            self.outline_dirty = true;
        }
        self.committed_dirty = false;
    }

    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed) return .done;
        if (!self.active) {
            if (self.web_editor) |web| web.detach();
            if (self.web_sidebar_editor) |sw| sw.detach();
            return .done;
        }
        self.render_counts.layouts += 1;
        if (self.pending) |pending| {
            self.pending = null;
            self.perform(pending) catch |err| self.showError(err);
        }
        if (self.restore_pending) {
            self.restore_pending = false;
            if (self.key == null and self.directory == null and !self.search_open and self.pending == null) {
                if (self.store.openingNote()) |key| self.selectNote(key) catch |err| self.showError(err);
            }
        }
        self.pollImagePicker();
        self.pollDocumentExport();
        if (self.committed_dirty) self.refreshCommitted() catch |err| {
            self.committed_dirty = false;
            self.showError(err);
        };
        const measured_width = self.root.globalRect().w;
        var width = if (measured_width > 0) measured_width else self.cx.viewport.width;
        if (measured_width > 0) if (self.workspace_rail_host) |host| {
            // An inactive slot has zero layout bounds during the first
            // activation pass; its retained width still belongs to this page.
            const rail_width = if (host.style.width == .px) host.style.width.px else host.globalRect().w;
            width += rail_width + S.directory_gap;
        };
        const compact = width < S.compact_width;
        var changed = self.manager.tick();
        if (self.fitImageViewer()) changed = true;
        const height = self.root.globalRect().h;
        const main_width = self.main.globalRect().w;
        if (self.compact != compact or self.layout_dirty or height != self.layout_height or @abs(main_width - self.layout_body_width) >= 0.5) {
            self.layout_height = height;
            self.layout_body_width = main_width;
            self.applyLayout(compact);
            changed = true;
        }
        if (self.web_editor == null) {
            if (self.tree_dirty or self.tree_filter_dirty) {
                const refresh = self.tree_dirty;
                self.tree_dirty = false;
                self.tree_filter_dirty = false;
                self.rebuildTree(refresh) catch |err| self.showError(err);
                changed = true;
            } else if (self.tree_geometry_refresh and self.tree_open and self.tree_content.globalRect().w > 0) {
                self.tree_geometry_refresh = false;
                // Moving content from a hidden tab can restore the scroll viewport
                // while leaving its retained rows with zero layout bounds.
                if (self.tree_content.children.items.len != 0 and self.tree_content.children.items[0].globalRect().h <= 0) {
                    self.rebuildTree(false) catch |err| self.showError(err);
                    changed = true;
                }
            }
        } else {
            self.tree_dirty = false;
            self.tree_filter_dirty = false;
            self.tree_geometry_refresh = false;
        }
        if (self.refresh_find_source) {
            self.refresh_find_source = false;
            if (self.web_editor != null) {
                if (self.currentBody()) |body| self.find_model.setSource(body) catch {} else |_| {}
            } else if (self.input) |input| {
                self.find_model.setSource(input.state.getText()) catch {};
            }
            self.find_view.refresh();
        }
        if (self.reconcile_pending_import) {
            self.reconcile_pending_import = false;
            if (self.import_ticket != null) if (self.lease) |lease| {
                if (self.documents.state(lease)) |landed| {
                    if (landed.pending_import == null) self.cancelImport();
                } else |_| {}
            };
        }
        if (self.web_editor == null and self.updateTreeActions()) changed = true;
        if (self.card == .tree and self.fitTreeCard()) changed = true;
        if (self.tree_open and self.focus_tree and self.tree_scroll.container.globalRect().h > 0) {
            self.focus_tree = false;
            self.revealTreeSelection();
            changed = true;
        }
        if (!self.search_open and self.fitPath()) changed = true;
        const refresh_outline = self.card == .outline and (self.outline_dirty or self.body_dirty);
        if (self.search_open) {
            if (self.search.restoreScroll()) changed = true;
        } else if (self.body_dirty) {
            self.body_dirty = false;
            self.rebuildBody() catch |err| self.showError(err);
            changed = true;
        } else {
            if (self.scroll_restore) |offset| {
                self.scroll_restore = null;
                ui.widgets.scroll_area.setScrollY(self.body_scroll.state, self.body_scroll.content, offset);
                changed = true;
            } else if (self.editor_scroll_restore) |offset| {
                self.editor_scroll_restore = null;
                if (self.input) |input| if (input.state.vl_state) |list| {
                    ui.widgets.scroll_area.setScrollY(list.scroll_state, list.content_node, offset);
                    changed = true;
                };
            } else if (self.find_reveal) {
                self.find_reveal = false;
                if (self.currentFindMatch()) |hit| {
                    if (self.revealEditorRange(hit, false)) changed = true;
                }
            } else if (self.revealSource()) changed = true;
        }
        if (refresh_outline) {
            self.outline_dirty = false;
            self.rebuildOutline() catch |err| self.showError(err);
            changed = true;
        }
        if (!self.search_open and self.timestamp_labels != null) if (self.lease) |lease| {
            if (self.documents.snapshot(lease)) |document| {
                if (self.updateTimestamps(document.timestamps) catch false) changed = true;
            } else |_| {}
        };
        if (self.card == .search) {
            self.find_view.fitPane(self.main.globalRect().w);
            if (self.find_theme != self.cx.theme_version) {
                self.find_theme = self.cx.theme_version;
                self.find_view.retheme();
            }
        }
        if (!self.search_open) if (self.search_selection_restore) |selection| {
            self.search_selection_restore = null;
            if (self.input) |input| _ = input.state.setAccessibilitySelection(selection.anchor, selection.caret);
        };
        if (!self.search_open) if (self.editing_row) |row| {
            const input = self.input.?;
            const scroll = self.body_scroll;
            const top = row.node.globalRect().y - scroll.content.globalRect().y;
            const available = scroll.container.globalRect().h - top - self.body.style.padding.bottom;
            input.state.setMarkdownOptions(self.markdownOptions());
            var canvas_changed = self.refreshSyntax(input.state) catch false;
            if (self.refreshNativeBlocks(input.state)) canvas_changed = true;
            canvas_changed = self.refreshInlineMath(input.state) or canvas_changed;
            canvas_changed = input.fitContent(available) or canvas_changed;
            if (canvas_changed) {
                // Textarea's before-render traversal has already run. The
                // current layout can consume the dirty bits without rebinding
                // rows or placing the caret. Wake one subsequent scene frame
                // for this change; stable projections need no polling.
                self.cx.scheduleRedrawAfterNs(1);
                changed = true;
            }
        };
        if (self.input) |input| if (input.state.tokens != self.cx.tokens) {
            input.state.tokens = self.cx.tokens;
            input.state.dirty = true;
            input.input.markLayoutDirty();
            changed = true;
        };
        if (self.title) |title| {
            if (title.state.tokens != self.cx.tokens) {
                title.state.tokens = self.cx.tokens;
                title.state.dirty = true;
                if (title.state.text_display_node) |text| text.setTextColor(S.theme.current().fg_1);
            }
            const width_for_title = self.bodyWidth();
            if (@abs(self.title_width - width_for_title) > 0.01) {
                self.title_width = width_for_title;
                title.setWrapWidth(width_for_title);
                changed = true;
            }
            title.setMetrics(if (compact) 24 else 28, 1.25);
        }
        if (self.syncCodeTools()) changed = true;
        if (self.syncCodeHeaders() catch false) changed = true;
        if (self.syncSlashPalette()) changed = true;
        if (self.syncSelectionBar()) changed = true;
        if (self.updateCanvasHandle()) changed = true;
        if (self.focus_name) {
            self.focus_name = false;
            self.cx.setFocus(self.name_input);
        }
        if (self.presentation_focus) |handle| {
            self.presentation_focus = null;
            if (self.cx.focus_manager.getFocused() == null) {
                if (self.cx.node_registry.resolve(handle, null)) |node| {
                    if (node.isDisplayedInTree()) self.cx.setFocus(node);
                }
            }
        }
        if (self.import_waiting_for_editor and (self.input != null or self.web_editor != null)) {
            self.import_waiting_for_editor = false;
            self.startImport() catch |err| self.importFailed(err);
        }
        if (self.web_editor == null and !self.search_open and !self.source_mode) {
            const visible_images = self.updateEditorImageBlocks() catch |err| blk: {
                self.showError(err);
                break :blk false;
            };
            if (visible_images) changed = true;
            if (self.updateImages()) changed = true;
            if (self.syncEditorLineImages() catch |err| blk: {
                self.showError(err);
                break :blk false;
            }) changed = true;
        }
        self.syncWebEditor(compact);
        return if (changed) .needs_layout else .done;
    }

    fn applyLayout(self: *View, compact: bool) void {
        if (self.web_editor != null) {
            self.compact = compact;
            self.layout_dirty = false;
            self.tree_open = false;
            self.saved_focus = null;
            self.tree.setDisplay(.none);
            self.directory_header.setDisplay(.none);
            self.directory_shield.setDisplay(.none);
            self.outline_card.setDisplay(.none);
            self.find_view.root.setDisplay(.none);
            self.toolbar.setDisplay(.none);
            self.toggle.setDisplay(.none);
            self.body_scroll.container.setDisplay(.none);
            if (self.web_slot) |slot| slot.setDisplay(.flex);
            return;
        }
        const floating = self.floating_header != null;
        const hosted = self.workspace_rail_host != null and !floating;
        const was_covered = self.saved_focus != null or (!hosted and !floating and self.compact == true and self.tree_open);
        self.compact = compact;
        self.layout_dirty = false;
        const tree_popup = self.card == .tree;
        const pinned_tree = !floating and !tree_popup and self.treePinned() and (!compact or self.card == .none);
        self.tree_open = tree_popup or pinned_tree;
        const covered = !hosted and compact and pinned_tree;
        if (covered and !was_covered) {
            if (self.cx.focus_manager.getFocused()) |focused| {
                if (focused.isDescendantOf(self.main) or focused.isDescendantOf(self.search.root)) self.saved_focus = self.cx.node_registry.handleFor(focused);
            }
            self.cx.setFocus(self.toggle);
        } else if (was_covered and !covered) {
            if (self.saved_focus) |handle| if (self.card == .none) {
                if (self.cx.node_registry.resolve(handle, null)) |node| self.cx.setFocus(node);
            };
            self.saved_focus = null;
        }
        const a = self.cx.allocator;
        const toolbar_height = if (floating) 0 else S.toolbar_height;
        const body_height = @max(0, self.layout_height - toolbar_height);
        if (tree_popup) {
            const height = @max(0, body_height - 2 * S.floating_card_top);
            const left = @max(24, self.path_slot.globalRect().x - self.root.globalRect().x);
            var tree_style = S.floatingCard(300, @min(height, 352), .{
                .top = .{ .px = toolbar_height + S.floating_card_top },
                .left = .{ .px = left },
            });
            tree_style.padding = .{ .top = 8 };
            self.tree.setStyleInline(a, tree_style);
        } else if (hosted) {
            self.tree.setStyleInline(a, S.workspaceNavigation());
        } else {
            var tree_style = S.navigation(compact);
            tree_style.padding = .{};
            self.tree.setStyleInline(a, tree_style);
        }
        if (self.card == .outline) {
            const rows: f32 = @floatFromInt(self.outline_rows.children.items.len);
            const content_height = S.outline_header_height + 2 * S.outline_padding +
                rows * S.outline_row_height + @max(0, rows - 1) * S.outline_row_gap;
            const available_height = @max(0, body_height - 2 * S.outline_vertical_inset);
            const outline_height = @min(content_height, @min(S.outline_max_height, available_height));
            // 目录卡片始终悬浮在内容区右缘，不参与排版，不挤压正文和工具栏；
            // 目录树固定显示时右移避让，保持与树并列。
            const outline = S.floatingCard(S.outline_width, outline_height, .{
                .top = .{ .px = toolbar_height + (body_height - outline_height) / 2 },
                .right = .{ .px = 0 },
            });
            self.outline_card.setStyleInline(a, outline);
        }
        self.tree_header.root.setDisplay(if (hosted and !tree_popup) .flex else .none);
        self.directory_header.setDisplay(if (!hosted and !floating and !tree_popup) .flex else .none);
        self.directory_header.setStyleInline(a, .{
            .height = .{ .px = S.directory_header_height },
            .gap = 6,
            .padding = .{ .left = 16, .right = 8 },
        });
        // These two live Buttons change geometry *after* mounting as the rail
        // moves. Keep their inline silhouette, hit region and clip together.
        const rail_radius: f32 = if (hosted) 8 else 14;
        const rail_button: ui.BoxStyle = .{
            .width = .{ .px = if (hosted) 24 else 28 },
            .height = .{ .px = if (hosted) 24 else 28 },
            .border = .{ .radius = rail_radius },
            .hit_shape = .{ .rounded_rect = rail_radius },
            .clip_shape = .{ .rounded_rect = rail_radius },
        };
        self.directory_add.setStyleInline(a, rail_button);
        self.tree_scroll.container.setStyleInline(a, .{ .padding = if (hosted) .{} else .{ .left = 8, .right = 8, .bottom = 8 } });
        self.tree.setDisplay(if (self.tree_open) .flex else .none);
        if (!self.tree_open) if (self.cx.focus_manager.getFocused()) |focused| {
            if (focused.isDescendantOf(self.tree)) self.focusDocument();
        };
        self.outline_card.setDisplay(if (self.card == .outline) .flex else .none);
        self.find_view.root.setDisplay(if (self.card == .search) .flex else .none);
        self.tree_geometry_refresh = self.tree_open;
        // Button retains an empty label slot. Remove its extra child gap on
        // the page, and retain the existing floating header's style snapshot.
        if (self.path_button_gap == null) self.path_button_gap = self.path_button.style.gap;
        self.path_button.setStyleInline(a, .{ .gap = if (floating) self.path_button_gap.? else 0 });
        if (self.floating_header == null) {
            // A hosted rail's toggle moves to the fixed title bar, so it is
            // hidden here; every other presentation keeps it on its own header.
            const toggle_parent = if (hosted and pinned_tree) self.tree else if (pinned_tree) self.directory_header else self.toolbar;
            if (self.toggle.parent != toggle_parent) toggle_parent.appendChild(a, self.toggle) catch |err| self.showError(err);
            self.toggle.setStyleInline(a, rail_button.merge(.{
                .position = if (hosted and pinned_tree) .absolute else .relative,
                .inset = if (hosted and pinned_tree) .{ .top = .{ .px = 6 }, .right = .{ .px = 10 } } else .{},
                .z_index = 3,
            }));
            self.toolbar.setStyle(a, .padding, .{ .left = S.floating_header_padding, .right = 8 });
        }
        self.syncDirectoryToggleDisplay(hosted and pinned_tree);
        self.find_view.root.setStyle(a, .inset, .{
            .top = .{ .px = toolbar_height + S.floating_card_top },
            .right = .{ .px = 8 },
        });
        self.directory_shield.setStyle(a, .inset, .{
            .top = .{ .px = if (covered) 0 else toolbar_height },
            .left = .{ .px = if (covered) S.directory_width else 0 },
            .right = .{ .px = 0 },
            .bottom = .{ .px = 0 },
        });
        self.directory_shield.setDisplay(if (covered or tree_popup or (compact and self.card == .outline)) .flex else .none);
        const edge = self.documentInset();
        const side = self.documentHorizontalInset(edge);
        const bottom_pad: f32 = if (self.web_editor != null and self.key != null) 8 else edge;
        self.body.setStyle(a, .padding, .{ .left = side, .right = side, .top = 4, .bottom = bottom_pad });
        if (self.editing_row) |row| row.node.setStyle(a, .margin, .{ .top = self.documentBodyMargin() });
    }

    fn documentInset(self: *const View) f32 {
        if (self.floating_header != null) return S.floating_title_left;
        return if (self.compact == true) 24 else S.floating_title_left;
    }

    fn documentHorizontalInset(self: *const View, min_edge: f32) f32 {
        if (self.floating_header != null or self.compact == true) return min_edge;
        const available = self.main.globalRect().w;
        if (available <= S.readable_line_width + min_edge * 2) return min_edge;
        return @floor((available - S.readable_line_width) * 0.5);
    }

    fn documentBodyMargin(self: *const View) f32 {
        return self.documentInset() - self.body.style.gap;
    }

    fn fitTreeCard(self: *View) bool {
        const content_height = self.tree_content.globalRect().h;
        if (content_height <= 0) return false;
        const toolbar_height = if (self.floating_header == null) S.toolbar_height else 0;
        const height = @min(content_height + 16, @min(352, @max(0, self.layout_height - toolbar_height - 2 * S.floating_card_top)));
        if (self.tree.style.height == .px and @abs(self.tree.style.height.px - height) < 0.25) return false;
        self.tree.setStyle(self.cx.allocator, .height, .{ .px = height });
        return true;
    }

    fn revealTreeSelection(self: *View) void {
        const scroll = self.tree_scroll;
        if (self.tree_selection) |target| {
            if (target.isDisplayedInTree()) {
                const rect = target.globalRect();
                const top = rect.y - scroll.content.globalRect().y;
                ui.widgets.scroll_area.scrollRectIntoView(scroll.state, scroll.content, top, rect.h, .nearest);
                self.cx.setFocus(target);
                return;
            }
        }
        self.cx.setFocus(self.tree);
    }

    fn fitPath(self: *View) bool {
        const slot = self.path_slot.globalRect();
        const width = if (self.floating_header) |slots|
            @max(0, slots.breadcrumb.style.max_width() - (slot.x - slots.breadcrumb.globalRect().x) - slots.breadcrumb.style.padding.right)
        else
            slot.w;
        if (slot.w <= 0 or !std.math.isFinite(width) or @abs(self.path_max_width - width) < 0.25) return false;
        self.path_max_width = width;
        const style: ui.BoxStyle = .{ .max_width = width };
        self.path_button.setStyleInline(self.cx.allocator, style);
        self.path_row.setStyleInline(self.cx.allocator, style);
        if (self.floating_header != null) {
            const a = self.cx.allocator;
            // Keep the down arrow visible when the library label is truncated.
            const arrow_width: f32 = 12;
            const path_gap: f32 = 4;
            self.path_library.setStyle(a, .max_width, @max(0, width - arrow_width - path_gap));
        }
        const short = width < 220;
        self.path_folders.setDisplay(if (short) .none else .flex);
        self.path_leaf.setDisplay(if (short) .flex else .none);
        return true;
    }

    fn setFloatingHeader(self: *View, header: ?FloatingHeader) void {
        // The floating slots reserve capacity at mount, and the docked parents
        // retain their capacity while these controls are in the floating header.
        const a = self.cx.allocator;
        if (header) |slots| {
            _ = setWorkspaceRailHost(self, null);
            self.showCard(.none);
            if (self.web_editor != null) {
                const was_floating = self.floating_header != null;
                slots.editing.setDisplay(.none);
                slots.document.setDisplay(.none);
                if (slots.document.parent) |p| p.setDisplay(.none);
                slots.directory.setDisplay(.none);
                slots.separator.setDisplay(.none);
                self.path_slot.setDisplay(.none);
                self.directory_header.setDisplay(.none);
                self.toolbar.setDisplay(.none);
                self.floating_header = header;
                self.syncDirectoryToggleDisplay(false);
                if (!was_floating) {
                    self.floating_sidebar_open = false;
                    if (self.web_sidebar_editor) |sw| sw.hide();
                    self.web_workspace_dirty = true;
                    self.web_sidebar_workspace_dirty = true;
                    self.web_bg_floating = null;
                }
                self.syncWebCardsBackdrop();
                self.layout_dirty = true;
                return;
            }
            slots.breadcrumb.appendChild(a, self.path_slot) catch unreachable;
            self.path_slot.setStyleInline(a, .{ .width = .{ .fit = .{} }, .flex_shrink = 1 });
            self.path_button.setStyle(a, .max_width, std.math.inf(f32));
            self.path_row.setStyle(a, .max_width, std.math.inf(f32));
            self.path_max_width = 0;
            self.path_library_icon.setDisplay(.none);
            self.path_row.setStyle(a, .gap, 4);
            self.path_button.setStyle(a, .overflow, .hidden);
            self.path_row.setStyle(a, .overflow, .hidden);
            self.path_library.setTextColor(S.theme.current().fg_1);
            S.theme.bindInk(self.path_library, "fg_1");
            for (self.format_buttons) |button| slots.editing.appendChild(a, button) catch unreachable;
            slots.editing.appendChild(a, self.insert_menu.wrapper) catch unreachable;
            slots.document.appendChild(a, self.toolbar) catch unreachable;
            slots.directory.appendChild(a, self.directory_add) catch unreachable;
            slots.directory.appendChild(a, self.outline_hint) catch unreachable;
            // The hosting island owns the material after reparenting.
            self.toolbar.style.ensureExtPanic(a).glass = null;
            self.toolbar.markRenderDirty();
            self.toolbar.setStyleInline(a, .{ .width = .{ .fit = .{} }, .height = .{ .px = S.floating_island_height }, .gap = 2, .padding = .{}, .background = ui.Color.TRANSPARENT, .border_width = 0 });
            self.directory_header.setDisplay(.none);
            for ([_]*ui.Node{ self.toolbar, slots.breadcrumb, slots.editing, slots.directory }) |node| {
                node.behavior.events.capture_context = self;
                node.behavior.events.on_event_capture = keyEvent;
            }
        } else if (self.floating_header) |slots| {
            self.showCard(.none);
            if (self.web_editor != null) {
                slots.editing.setDisplay(.none);
                slots.document.setDisplay(.none);
                if (slots.document.parent) |p| p.setDisplay(.none);
                slots.directory.setDisplay(.none);
                slots.separator.setDisplay(.none);
                self.floating_header = null;
                self.floating_sidebar_open = false;
                if (self.web_sidebar_editor) |sw| sw.hide();
                self.syncDirectoryToggleDisplay(false);
                self.web_workspace_dirty = true;
                self.web_sidebar_workspace_dirty = true;
                self.web_bg_floating = null;
                self.syncWebCardsBackdrop();
                self.layout_dirty = true;
                return;
            }
            if (slots.document.parent) |p| p.setDisplay(.flex);
            for ([_]*ui.Node{ self.toolbar, slots.breadcrumb, slots.editing, slots.directory }) |node| {
                node.behavior.events.capture_context = null;
                node.behavior.events.on_event_capture = null;
            }
            slots.editing.setDisplay(.none);
            slots.separator.setDisplay(.none);
            self.toolbar.insertChildBefore(a, self.path_slot, self.lock_status) catch unreachable;
            self.path_slot.setDisplay(.flex);
            self.path_slot.setStyleInline(a, .{ .width = .fill(), .flex_shrink = 0 });
            self.path_library_icon.setDisplay(.flex);
            self.path_row.setStyle(a, .gap, S.floating_header_gap);
            self.path_button.setStyle(a, .overflow, .visible);
            self.path_row.setStyle(a, .overflow, .visible);
            self.path_library.setStyle(a, .max_width, std.math.inf(f32));
            self.path_library.setTextColor(S.theme.current().fg_2);
            S.theme.bindInk(self.path_library, "fg_2");
            for (self.format_buttons) |button| self.toolbar.insertChildBefore(a, button, self.find_button) catch unreachable;
            self.toolbar.insertChildBefore(a, self.insert_menu.wrapper, self.find_button) catch unreachable;
            self.path_max_width = 0;
            self.main.insertChildBefore(a, self.toolbar, self.banner) catch unreachable;
            self.directory_header.appendChild(a, self.directory_add) catch unreachable;
            self.toolbar.appendChild(a, self.outline_hint) catch unreachable;
            self.toolbar.setStyleInline(a, S.workspaceToolbar());
            self.directory_header.setDisplay(.flex);
            self.tree.setStyleInline(a, .{ .shadows = .{}, .padding = .{} });
        } else return;
        self.floating_header = header;
        // Entering floating presentation detaches the workspace rail.
        self.syncDirectoryToggleDisplay(false);
        self.tree_dirty = true;
        self.syncDocumentTools();
        self.syncToolbarVisibility();
        self.layout_dirty = true;
    }

    fn syncDocumentTools(self: *View) void {
        if (self.web_editor != null) {
            self.toolbar.setDisplay(.none);
            if (self.floating_header) |slots| {
                slots.editing.setDisplay(.none);
                slots.document.setDisplay(.none);
                if (slots.document.parent) |p| p.setDisplay(.none);
                slots.directory.setDisplay(.none);
                slots.separator.setDisplay(.none);
            }
            return;
        }
        const floating = self.floating_header != null;
        self.document_menu.setDisplay(if (floating) .none else .flex);
        self.search_button.setDisplay(if (!floating and self.search_origin == null) .flex else .none);
        self.search_back_button.setDisplay(if (!floating and self.search_origin != null) .flex else .none);
        self.image_button.setDisplay(if (!floating and self.key != null) .flex else .none);
        const editing = if (self.web_editor != null)
            self.key != null and !self.source_mode and !self.reading_mode and !(if (self.body_mode) |m| m.read_only else true)
        else if (self.input) |input|
            !self.source_mode and !self.reading_mode and !input.state.read_only
        else
            false;
        if (self.floating_header) |slots| slots.editing.setDisplay(if (editing and !self.search_open) .flex else .none);
        for (self.format_buttons) |btn| btn.setDisplay(if (editing) .flex else .none);
        self.insert_menu.wrapper.setDisplay(if (editing) .flex else .none);
        if (!editing) self.insert_menu.open.set(false);
        self.reading_button.setDisplay(if (self.key != null and !self.search_open) .flex else .none);
        self.reading_button.setStyle(self.cx.allocator, .background, if (self.reading_mode) S.theme.current().selection else ui.Color.TRANSPARENT);
        self.find_button.setDisplay(if (self.key != null) .flex else .none);
        self.copy_reference_button.setDisplay(if (self.key != null and !self.search_open) .flex else .none);
        self.source_button.setDisplay(if (floating and self.key != null) .flex else .none);
        self.export_button.setDisplay(if (floating and self.key != null and !self.search_open) .flex else .none);
        self.recent_button.setDisplay(if (floating) .flex else .none);
        self.outline_hint.setDisplay(if (self.key != null and !self.search_open) .flex else .none);
    }

    fn activeCode(self: *View) ?struct { tree: *const markdown_document.Parsed, source: []const u8, index: usize } {
        if (self.source_mode or self.search_open) return null;
        const input = self.input orelse return null;
        const tree = self.syntax_cache.get(input.state.doc.revision) orelse return null;
        return .{ .tree = tree, .source = input.state.getText(), .index = rich_projection.codeAncestor(tree, input.state.cursor.offset) orelse return null };
    }

    fn syncCodeTools(self: *View) bool {
        const show = if (self.web_editor != null)
            (!self.source_mode and !self.search_open and self.web_active_code)
        else
            (self.activeCode() != null);
        var changed = false;
        for (self.code_buttons) |button| {
            const display: @TypeOf(button.style.display) = if (show) .flex else .none;
            if (button.style.display != display) {
                button.setDisplay(display);
                changed = true;
            }
        }
        return changed;
    }

    fn codeHeaderToolStyle(wrapping: ?bool) ui.BoxStyle {
        var style = S.tool();
        style.width = .{ .px = 24 };
        style.height = .{ .px = 24 };
        if (wrapping) |selected| style.background = if (selected) S.theme.current().selection else ui.Color.TRANSPARENT;
        return style;
    }

    fn mountCodeHeader(self: *View) !*CodeHeader {
        const scope = self.body_scope.?;
        const a = self.cx.allocator;
        const header = try scope.createState(CodeHeader, .{ .view = self, .wrap_style = try scope.createSignal(ui.BoxStyle, codeHeaderToolStyle(false)) });
        header.root = try ui.box(self.cx, S.row(26, 4), .{});
        header.root.setStyleInline(a, .{
            .position = .absolute,
            .background = S.theme.current().well,
            .padding = .{ .left = 14, .right = 6 },
            .border = .{ .radius = 8, .width = 1, .color = S.codeBorderColor() },
            .z_index = 2,
        });
        header.root.meta.ownership.meta.test_id = "notes.code.header";
        header.root.setDisplay(.none);
        header.root.behavior.interaction.pointer_down_focus = .preserve;
        const icon = try ui.iconTint(self.cx, ui.icons.get("code") orelse ui.icons.code_xml, S.theme.current().fg_2, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 });
        S.theme.bindInk(icon, "fg_2");
        icon.meta.ownership.meta.test_id = "notes.code.icon";
        try header.root.appendChild(a, icon);
        header.language = try ui.text(self.cx, "text", S.text(11, 550, S.theme.current().fg_2));
        S.theme.bindInk(header.language, "fg_2");
        header.language.meta.ownership.meta.test_id = "notes.code.language";
        header.language.setStyleInline(a, .{ .width = .fill(), .min_width = 0 });
        try header.root.appendChild(a, header.language);
        const specs = [_]struct { action: CodeControl, label: []const u8, icon: ui.SvgAsset, id: []const u8 }{
            .{ .action = .wrap, .label = "切换代码换行", .icon = ui.icons.wrap_text, .id = "notes.code.block.wrap" },
            .{ .action = .copy, .label = "复制代码", .icon = ui.icons.copy, .id = "notes.code.block.copy" },
            .{ .action = .fold, .label = "折叠或展开代码", .icon = ui.icons.chevron_down, .id = "notes.code.block.fold" },
        };
        for (specs, 0..) |spec, i| {
            header.controls[i] = .{ .header = header, .action = spec.action };
            const style: ui.Source(ui.BoxStyle) = if (spec.action == .wrap)
                .{ .signal = header.wrap_style }
            else
                .{ .value = codeHeaderToolStyle(null) };
            const button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = spec.icon, .icon_size = @as(f32, 14), .a11y_label = spec.label, .base_style = style, .on_click = self.cx.on(CodeHeaderControl, &header.controls[i], CodeHeaderControl.run) }).mount(scope, self.cx);
            button.meta.ownership.meta.test_id = spec.id;
            button.behavior.interaction.pointer_down_focus = .preserve;
            if (spec.action == .fold) header.fold = button;
            if (spec.action == .wrap) header.wrap = button;
            try header.root.appendChild(a, button);
            _ = try @import("../../ui/control_hint.zig").attachOwned(self.cx, button, spec.label, .{});
        }
        try self.editing_row.?.node.appendChild(a, header.root);
        try self.code_headers.append(a, header);
        return header;
    }

    fn syncCodeHeaders(self: *View) !bool {
        var changed = false;
        if (self.code_theme != self.cx.theme_version) {
            // Retained headers keep their geometry, so a publication has to
            // repaint their fills instead of waiting for the next placement.
            self.code_theme = self.cx.theme_version;
            for (self.code_headers.items) |header| {
                header.root.setStyleInline(self.cx.allocator, .{ .background = S.theme.current().well, .border_color = S.codeBorderColor() });
                if (header.wrap.behavior.interaction.a11y) |*a11y| {
                    header.wrap_style.set(codeHeaderToolStyle(a11y.pressed));
                }
                changed = true;
            }
        }
        const input = self.input orelse return changed;
        const tree = self.syntax_cache.get(input.state.doc.revision) orelse return changed;
        const row = self.editing_row orelse return changed;
        const viewport = input.state.vl_state.?.container_node.globalRect();
        const semantics = input.input.behavior.interaction.a11y orelse return changed;
        const editable = semantics.editable_text orelse return changed;
        const frame = editable.frame_for_range orelse return changed;
        const source = input.state.getText();
        var used: usize = 0;
        const visible = input.state.visibleSourceOffsets();
        var line = tree.lineAt(visible.start) orelse 0;
        const last = @min(tree.lines.len, (tree.lineAt(visible.end) orelse line) + 1);
        while (!self.source_mode and line < last and used < 24) : (line += 1) {
            const descriptor = tree.lines[line];
            if (descriptor.role != .fence_open) continue;
            const block = tree.nodes[descriptor.block orelse continue];
            if (block.syntax.closing == null) continue;
            if (self.isMermaidLine(tree, line)) continue;
            if (self.editingCodeOpening(descriptor.raw.start, descriptor.raw.end)) continue;
            var rect: ui.A11yRect = undefined;
            if (!frame(editable.context, @intCast(descriptor.raw.start), @intCast(descriptor.raw.start), &rect)) continue;
            if (rect.y < viewport.y or rect.y + 26 > viewport.y + viewport.h) continue;
            const header = if (used < self.code_headers.items.len) self.code_headers.items[used] else try self.mountCodeHeader();
            used += 1;
            header.start = block.range.start;
            header.revision = input.state.doc.revision;
            const name = if (block.info) |info| std.mem.trim(u8, info.text(source), " \t\r") else "";
            const label = if (name.len == 0) "text" else name;
            const folded = self.foldedCode(block.range.start) != null;
            const top = rect.y - row.node.globalRect().y;
            const left = viewport.x + input.state.padding_h - row.node.globalRect().x;
            const width = viewport.w - 2 * input.state.padding_h - S.editor_scrollbar_gutter;
            const header_radii: ui.CornerRadius = .{ .each = .{ 8, 8, if (folded) 8 else 0, if (folded) 8 else 0 } };
            if (header.root.style.display == .none or @abs(header.root.style.inset().top.px - top) > 0.25 or header.root.style.width != .px or @abs(header.root.style.width.px - width) > 0.25 or !std.meta.eql(if (header.root.style.ext) |ext| ext.corner_radius else null, @as(?ui.CornerRadius, header_radii))) {
                header.root.setStyleInline(self.cx.allocator, .{
                    .display = .flex,
                    .inset = .{ .top = .{ .px = top }, .left = .{ .px = left } },
                    .width = .{ .px = @max(0, width) },
                    .background = S.theme.current().well,
                    .border_color = S.codeBorderColor(),
                });
                header.root.setStyle(self.cx.allocator, .corner_radius, header_radii);
                changed = true;
            }
            if (!std.mem.eql(u8, header.language.getText().?.content, label)) {
                try header.language.setTextContent(self.cx.allocator, label);
                changed = true;
            }
            header.fold.behavior.interaction.a11y.?.label = if (folded) "展开代码" else "折叠代码";
            const wrapping = self.wrap_code and std.mem.indexOfScalar(usize, self.unwrapped_codes.items, block.range.start) == null;
            header.wrap.behavior.interaction.a11y.?.label = if (wrapping) "关闭代码换行" else "开启代码换行";
            if (header.wrap.behavior.interaction.a11y.?.pressed != wrapping) {
                header.wrap.behavior.interaction.a11y.?.pressed = wrapping;
                header.wrap_style.set(codeHeaderToolStyle(wrapping));
                changed = true;
            }
            const angle: f32 = if (folded) -std.math.pi / 2.0 else 0;
            if (header.fold.style.rotate() != angle) header.fold.setStyle(self.cx.allocator, .rotate, angle);
            line = tree.lineAt(block.range.end) orelse line;
        }
        for (self.code_headers.items[used..]) |header| if (header.root.style.display != .none) {
            header.root.setDisplay(.none);
            changed = true;
        };
        return changed;
    }

    fn syncDirectoryToggleDisplay(self: *View, hosted_pinned: bool) void {
        // The floating header owns navigation. A docked hosted rail uses the
        // title-bar toggle except in immersive chrome, where there is no bar.
        const hidden = self.floating_header != null or (hosted_pinned and !S.shell_styles.immersiveChrome());
        self.toggle.setStyleInline(self.cx.allocator, .{ .display = if (hidden) .none else .flex });
    }

    fn directoryTogglePosition() ui.BoxStyle {
        return .{ .position = .absolute, .inset = .{ .top = .{ .px = 18 }, .right = .{ .px = 8 } }, .z_index = 3 };
    }

    fn mountPath(self: *View) !void {
        const a = self.cx.allocator;
        const cx = self.cx;
        const click = try self.scope.createState(Click, .{ .view = self, .action = .browse_tree });
        self.path_button = try ui.widgets.Button(.{
            .variant = .ghost,
            .a11y_label = "浏览全部笔记",
            .base_style = ui.BoxStyle{ .width = .{ .fit = .{} }, .min_width = 0, .height = .{ .px = 28 }, .flex_shrink = 1, .justify = .start, .padding = .{}, .overflow_hidden = true },
            .on_click = cx.on(Click, click, Click.invoke),
        }).mount(self.scope, cx);
        self.path_button.meta.ownership.meta.test_id = "notes.breadcrumb.open-tree";
        var path_style = S.row(28, S.floating_header_gap);
        path_style.width = .{ .fit = .{} };
        path_style.flex_shrink = 1;
        const path = try ui.box(cx, path_style, .{});
        self.path_row = path;
        try self.path_button.appendChild(a, path);
        self.path_library_icon = try self.pathIcon(ui.icons.library, "知识库", S.floating_header_icon_size);
        try path.appendChild(a, self.path_library_icon);
        self.path_library = try self.pathLabel("全部笔记");
        self.path_library.meta.ownership.meta.test_id = "notes.breadcrumb.library";
        try path.appendChild(a, self.path_library);
        self.path_folder_group = try ui.box(cx, .{ .direction = .row, .gap = 4, .align_items = .center, .min_width = 0, .flex_shrink = 1, .overflow_hidden = true }, .{});
        try self.path_folder_group.appendChild(a, try self.pathIcon(ui.icons.chevron_right, null, 12));
        try self.path_folder_group.appendChild(a, try self.pathIcon(ui.icons.folder, "文件夹", 14));
        self.path_folders = try self.pathLabel("");
        self.path_folders.meta.ownership.meta.test_id = "notes.breadcrumb.folders";
        try self.path_folder_group.appendChild(a, self.path_folders);
        self.path_leaf = try self.pathLabel("");
        self.path_leaf.meta.ownership.meta.test_id = "notes.breadcrumb.folder";
        self.path_leaf.setDisplay(.none);
        try self.path_folder_group.appendChild(a, self.path_leaf);
        try path.appendChild(a, self.path_folder_group);
        self.path_folder_group.setDisplay(.none);
        try path.appendChild(a, try self.pathIcon(ui.icons.chevron_down, null, 12));
        self.path_slot = try ui.box(cx, S.row(28, 0), .{});
        self.path_slot.setStyle(a, .overflow, .hidden);
        try self.path_slot.appendChild(a, self.path_button);
        try self.toolbar.appendChild(a, self.path_slot);
    }

    fn pathLabel(self: *View, text: []const u8) !*ui.Node {
        var style = S.text(12, 400, S.theme.current().fg_2);
        style.text_overflow = .ellipsis;
        style.selectable = false;
        const label = try ui.text(self.cx, text, style);
        S.theme.bindInk(label, "fg_2");
        label.setStyleInline(self.cx.allocator, .{ .min_width = 0, .flex_shrink = 1 });
        return label;
    }

    fn pathIcon(self: *View, asset: ui.SvgAsset, hint: ?[]const u8, size: f32) !*ui.Node {
        const a = self.cx.allocator;
        const style: ui.BoxStyle = .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 };
        const icon = try ui.iconTint(self.cx, asset, S.theme.current().fg_2, .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 });
        S.theme.bindInk(icon, "fg_2");
        if (hint) |label| {
            const tip = try ui.widgets.Tooltip(.{ .text = label }).mount(self.scope, self.cx);
            tip.wrapper.setStyleInline(a, style);
            try tip.trigger.appendChild(a, icon);
            return tip.wrapper;
        }
        return icon;
    }

    fn toolHint(self: *View, button: *ui.Node, label: []const u8) !*ui.Node {
        // Shared 450ms hover / focus hint so Note toolbars match the rest of the app.
        const tip = try @import("../../ui/control_hint.zig").mount(self.cx, self.scope, button, label, .{ .layout = .{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .flex_shrink = 0 } });
        return tip.wrapper;
    }

    fn replaceContent(self: *View, host: *ui.Node, slot: *?*ui.Scope) !*ui.Scope {
        while (host.children.items.len != 0) {
            const child = host.children.items[host.children.items.len - 1];
            self.cx.detachChild(host, child);
            self.cx.destroyDetached(child);
        }
        if (slot.*) |child_scope| child_scope.dispose();
        slot.* = null;
        const next = try self.scope.childScope();
        slot.* = next;
        return next;
    }

    fn rebuildTree(self: *View, refresh: bool) !void {
        if (refresh or self.tree_metadata == null) {
            const next = try TreeMetadata.load(self.cx.allocator, self.store);
            if (self.tree_metadata) |prior| prior.deinit(self.cx.allocator);
            self.tree_metadata = next;
        }
        self.tree_selection = null;
        self.tree_actions.clearRetainingCapacity();
        const scope = try self.replaceContent(self.tree_content, &self.tree_scope);
        const libraries = self.tree_metadata.?.libraries;
        if (libraries.len == 0) {
            if (self.treeQuery().len == 0) try self.tree_content.appendChild(self.cx.allocator, try self.actionButton(scope, .{ .create = .library }, "新建目录", ui.icons.folder_plus, false, "notes.directory.empty"));
            return;
        }
        for (libraries) |library| {
            const value = library.record.value;
            try self.addDirectory(scope, self.tree_content, value, library.notes, .{ .library = value.id }, value.name, false);
        }
    }

    fn treeQuery(self: *const View) []const u8 {
        if (self.workspace_rail_host == null or self.floating_header != null) return "";
        return std.mem.trim(u8, self.tree_query.peek(), " \t\r\n");
    }

    fn treeSearchChanged(self: *View, value: []const u8) void {
        self.tree_query.set(value);
        self.tree_filter_dirty = true;
        self.redraw();
    }

    fn directoryMatches(library: model.Library, notes: []const TreeNote, folder: ?model.FolderId, query: []const u8) bool {
        for (notes) |note| if (std.meta.eql(note.folder, folder) and std.ascii.findIgnoreCase(note.title, query) != null) return true;
        for (library.folders) |child| {
            if (child.deleted_at != null or !std.meta.eql(child.parent_id, folder)) continue;
            if (std.ascii.findIgnoreCase(child.name, query) != null or directoryMatches(library, notes, child.id, query)) return true;
        }
        return false;
    }

    fn addDirectory(self: *View, scope: *ui.Scope, parent: *ui.Node, library: model.Library, notes: []const TreeNote, directory: Directory, title: []const u8, ancestor_match: bool) anyerror!void {
        const query = self.treeQuery();
        const show_all = query.len == 0 or ancestor_match or std.ascii.findIgnoreCase(title, query) != null;
        if (!show_all and !directoryMatches(library, notes, directory.folder, query)) return;
        const selected = (self.key == null or self.directory_selected) and self.directory != null and self.directory.?.library.eql(directory.library) and std.meta.eql(self.directory.?.folder, directory.folder);
        const a = self.cx.allocator;
        var directory_style = S.treeRow(directory.depth, selected);
        directory_style.gap = 4;
        directory_style.padding = .{ .left = 12 * @as(f32, @floatFromInt(directory.depth)), .right = 6 };
        const row = try ui.box(self.cx, directory_style, .{});
        row.meta.ownership.meta.test_id = "notes.directory.row";
        if (selected) try S.theme.bindMaterial(self.cx, scope, row, "selection");
        try parent.appendChild(a, row);
        const descendants = try ui.box(self.cx, S.stack(2), .{});
        try parent.appendChild(a, descendants);
        const branch = try self.mountBranch(scope, row, descendants, directory);
        const asset = if (directory.folder == null) ui.icons.library else ui.icons.folder;
        const directory_button = try self.treeLabel(scope, .{ .select_directory = directory }, title, asset, S.theme.current().accent, "notes.directory.select");
        try row.appendChild(a, directory_button);
        if (selected) self.tree_selection = directory_button;
        const controls = try ui.box(self.cx, .{ .direction = .row, .gap = 2, .align_items = .center, .flex_shrink = 0 }, .{});
        try row.appendChild(a, controls);
        if (directory.depth < model.max_folder_depth) try controls.appendChild(a, try self.actionButton(scope, .{ .create = .{ .folder = directory } }, "新建子目录", ui.icons.folder_plus, true, "notes.directory.add-folder"));
        try controls.appendChild(a, try self.actionButton(scope, .{ .create = .{ .note = directory } }, "新建文档", ui.icons.file_plus, true, "notes.directory.add-document"));
        const target: management.Target = .{ .directory = directory };
        const remove = try self.menuItem(scope, "删除", .{ .manage = .{ .delete = target } }, true);
        const menu = if (directory.folder == null) blk: {
            const settings = try scope.createState(SettingsClick, .{ .view = self, .library = directory.library });
            const value = try self.mountMore(scope, controls, &.{
                .{ .label = "目录设置", .on_click = self.cx.on(SettingsClick, settings, SettingsClick.invoke) },
                remove,
            }, "notes.directory.more");
            settings.node = value.button;
            break :blk value;
        } else try self.mountMore(scope, controls, &.{
            try self.menuItem(scope, "重命名", .{ .manage = .{ .rename = target } }, false),
            try self.menuItem(scope, "移动到", .{ .manage = .{ .move = target } }, false),
            remove,
        }, "notes.directory.more");
        try self.mountTreeActions(scope, row, controls, menu);
        for (library.folders) |folder| {
            if (folder.deleted_at != null or !std.meta.eql(folder.parent_id, directory.folder)) continue;
            try self.addDirectory(scope, descendants, library, notes, .{ .library = directory.library, .folder = folder.id, .depth = directory.depth + 1 }, folder.name, show_all);
        }
        for (notes) |note| {
            if (!std.meta.eql(note.folder, directory.folder)) continue;
            if (!show_all and std.ascii.findIgnoreCase(note.title, query) == null) continue;
            const key = note.key;
            const active_note = std.meta.eql(self.key, @as(?model.NoteKey, key));
            var note_style = S.treeRow(directory.depth + 1, active_note and !self.directory_selected);
            note_style.padding = .{ .left = 32 + 12 * @as(f32, @floatFromInt(directory.depth)), .right = 6 };
            const note_row = try ui.box(self.cx, note_style, .{});
            if (active_note and !self.directory_selected) try S.theme.bindMaterial(self.cx, scope, note_row, "selection");
            try descendants.appendChild(a, note_row);
            const note_button = try self.treeLabel(scope, .{ .select_note = key }, note.title, icons.asset("note.md"), icons.color("note.md"), "notes.document.select");
            try note_row.appendChild(a, note_button);
            if (active_note and !self.directory_selected) self.tree_selection = note_button;
            {
                const note_target: management.Target = .{ .note = key };
                const note_controls = try ui.box(self.cx, .{ .flex_shrink = 0 }, .{});
                try note_row.appendChild(a, note_controls);
                const copy = try self.copyReferenceItem(scope, key, note.title);
                const note_menu = if (active_note and self.lease != null and !note.read_only)
                    try self.mountMore(scope, note_controls, &.{
                        copy,
                        try self.menuItem(scope, "移动到", .{ .manage = .{ .move = note_target } }, false),
                        try self.menuItem(scope, "删除", .{ .manage = .{ .delete = note_target } }, true),
                    }, "notes.document.more")
                else
                    try self.mountMore(scope, note_controls, &.{copy}, "notes.document.more");
                try self.mountTreeActions(scope, note_row, note_controls, note_menu);
            }
        }
        if (descendants.children.items.len == 0) {
            descendants.setDisplay(.none);
            branch.setOpacity(0);
            branch.setHitTestVisible(false);
            branch.setFocusable(false);
        }
    }

    fn treeLabel(self: *View, scope: *ui.Scope, action: Action, title: []const u8, asset: ui.SvgAsset, color: ui.Color, id: []const u8) !*ui.Node {
        const label = try scope.createText(title, .{});
        const callback = try scope.createState(Click, .{ .view = self, .action = action });
        const node = try ui.widgets.Button(.{
            .variant = .ghost,
            .a11y_label = label,
            .base_style = ui.BoxStyle{ .width = .fill(), .height = .{ .px = 28 }, .justify = .start, .padding = .{}, .min_width = 0, .overflow_hidden = true },
            .on_click = self.cx.on(Click, callback, Click.invoke),
        }).mount(scope, self.cx);
        node.meta.ownership.meta.test_id = id;
        const a = self.cx.allocator;
        const contents = try ui.box(self.cx, S.row(28, 7), .{});
        const icon = try ui.iconTint(self.cx, asset, color, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
        if (action == .select_directory) S.theme.bindInk(icon, "accent");
        try contents.appendChild(a, icon);
        const selected_note = action == .select_note and !self.directory_selected and std.meta.eql(self.key, @as(?model.NoteKey, action.select_note));
        const colors = S.theme.current();
        var style = S.text(12.5, if (action == .select_directory) 550 else 400, if (selected_note) colors.accent_ink else colors.fg_1);
        style.selectable = false;
        style.text_overflow = .ellipsis;
        const title_node = try ui.text(self.cx, "", style);
        if (selected_note) S.theme.bindInk(title_node, "accent_ink") else S.theme.bindInk(title_node, "fg_1");
        title_node.setStyleInline(a, .{ .width = .fill(), .min_width = 0 });
        try title_node.setTextContent(a, title);
        try contents.appendChild(a, title_node);
        try node.appendChild(a, contents);
        return node;
    }

    fn collapsedIndex(self: *const View, directory: Directory) ?usize {
        for (self.collapsed_branches.items, 0..) |entry, i| {
            if (entry.library.eql(directory.library) and std.meta.eql(entry.folder, directory.folder)) return i;
        }
        return null;
    }

    fn expandDirectoryPath(self: *View, library: model.Library, folder: ?model.FolderId) void {
        var current = folder;
        while (true) {
            if (self.collapsedIndex(.{ .library = library.id, .folder = current })) |i| _ = self.collapsed_branches.swapRemove(i);
            const id = current orelse return;
            current = library.folders[library.folderIndex(id) orelse return].parent_id;
        }
    }

    fn mountBranch(self: *View, scope: *ui.Scope, row: *ui.Node, descendants: *ui.Node, directory: Directory) !*ui.Node {
        const cx = self.cx;
        const filtered = self.treeQuery().len > 0;
        const collapsed = !filtered and self.collapsedIndex(directory) != null;
        const branch = try scope.createState(TreeBranch, .{
            .view = self,
            .directory = directory,
            .descendants = descendants,
            .icon = try scope.createSignal(?ui.SvgAsset, null),
            .label = try scope.createText("", .{}),
            .filtered = filtered,
        });
        branch.present(collapsed);
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = true,
            .icon_asset = branch.icon,
            .icon_size = @as(f32, 12),
            .a11y_label = branch.label,
            .base_style = ui.BoxStyle{ .width = .{ .px = 16 }, .height = .{ .px = 24 }, .flex_shrink = 0, .padding = .{}, .border = .{ .radius = 8 } },
            .on_click = cx.on(TreeBranch, branch, TreeBranch.toggle),
        }).mount(scope, cx);
        button.meta.ownership.meta.test_id = "notes.directory.branch";
        try row.appendChild(cx.allocator, button);
        _ = try @import("../../ui/control_hint.zig").attach(cx, scope, button, branch.label, .{});
        return button;
    }

    fn mountTreeActions(self: *View, scope: *ui.Scope, row: *ui.Node, controls: *ui.Node, menu: MoreMenu) !void {
        const actions = try scope.createState(TreeActions, .{ .view = self, .row = row, .controls = controls, .menu = menu });
        controls.setDisplay(.none);
        try self.tree_actions.append(self.cx.allocator, actions);
        row.behavior.events.on_hover = self.cx.on(TreeActions, actions, TreeActions.enter);
        row.behavior.events.on_leave = self.cx.on(TreeActions, actions, TreeActions.leave);
    }

    fn updateTreeActions(self: *View) bool {
        const focused = self.cx.focus_manager.getFocused();
        const anchor = if (self.settings.open.peek()) blk: {
            const handle = self.settings.anchor orelse break :blk null;
            break :blk self.cx.node_registry.resolve(handle, null);
        } else null;
        var changed = false;
        for (self.tree_actions.items) |entry| {
            const visible = entry.row.isDisplayedInTree();
            if (!visible) {
                entry.hovered = false;
                if (entry.menu.open.peek()) entry.menu.open.set(false);
            }
            const has_focus = if (focused) |node| node.isDescendantOf(entry.row) else false;
            const show = visible and (entry.hovered or has_focus or entry.menu.open.peek() or anchor == entry.menu.button);
            const display: @TypeOf(entry.controls.style.display) = if (show) .flex else .none;
            if (entry.controls.style.display == display) continue;
            entry.controls.setDisplay(display);
            changed = true;
        }
        return changed;
    }

    fn copyReference(self: *View, key: model.NoteKey, title: []const u8) !void {
        const link = try @import("reference.zig").markdown(self.cx.allocator, title, key);
        defer self.cx.allocator.free(link);
        if (!ui.platform_services.clipboardSetText(self.cx.system_sdk, link)) return error.ClipboardUnavailable;
    }

    fn copyReferenceItem(self: *View, scope: *ui.Scope, key: model.NoteKey, title: []const u8) !ui.widgets.MenuItem {
        const Copy = struct {
            view: *View,
            key: model.NoteKey,
            title: *ui.Signal([]const u8),
            fn click(item: *@This()) void {
                const v = item.view;
                // Use the displayed metadata only. Copying never opens or saves
                // the document and must not consume a pending editor draft.
                v.copyReference(item.key, item.title.peek()) catch |err| v.showError(err);
            }
        };
        const item = try scope.createState(Copy, .{ .view = self, .key = key, .title = try scope.createText(title, .{}) });
        return .{ .label = "复制笔记引用", .on_click = self.cx.on(Copy, item, Copy.click) };
    }

    fn menuItem(self: *View, scope: *ui.Scope, label: []const u8, action: Action, danger: bool) !ui.widgets.MenuItem {
        const callback = try scope.createState(Click, .{ .view = self, .action = action });
        return .{ .label = label, .danger = danger, .on_click = self.cx.on(Click, callback, Click.invoke) };
    }

    fn mountMore(self: *View, scope: *ui.Scope, parent: *ui.Node, items: []const ui.widgets.MenuItem, id: []const u8) !MoreMenu {
        const menu = try ui.widgets.Menu(.{ .items = items, .position = .bottom_end, .width = 152 }).mount(scope, self.cx);
        const button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.ellipsis, .a11y_label = "更多操作", .base_style = S.tool() }).mount(scope, self.cx);
        button.meta.ownership.meta.test_id = id;
        try menu.trigger.appendChild(self.cx.allocator, button);
        _ = try @import("../../ui/control_hint.zig").attach(self.cx, scope, button, "更多操作", .{});
        try parent.appendChild(self.cx.allocator, menu.wrapper);
        return .{ .button = button, .open = menu.open.?, .wrapper = menu.wrapper };
    }

    fn mountExportMenu(self: *View, scope: *ui.Scope, parent: *ui.Node) !MoreMenu {
        const items = [_]ui.widgets.MenuItem{
            try self.menuItem(scope, "导出 HTML…", .{ .export_document = .{ .format = .html } }, false),
            try self.menuItem(scope, "导出 PDF…", .{ .export_document = .{ .format = .pdf } }, false),
            try self.menuItem(scope, "另存为 Markdown…", .{ .export_document = .{ .format = .markdown } }, false),
        };
        const menu = try ui.widgets.Menu(.{ .items = &items, .position = .bottom_end, .width = 152 }).mount(scope, self.cx);
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = true,
            .icon_asset = ui.icons.download,
            .a11y_label = "导出笔记",
            .base_style = S.tool(),
        }).mount(scope, self.cx);
        button.meta.ownership.meta.test_id = "notes.document.export";
        try menu.trigger.appendChild(self.cx.allocator, try self.toolHint(button, "导出笔记"));
        try parent.appendChild(self.cx.allocator, menu.wrapper);
        return .{ .button = button, .open = menu.open.?, .wrapper = menu.wrapper };
    }

    /// Insert-block menu (slash-command equivalent): a `+` trigger listing the
    /// block skeletons the editor can insert at the caret.
    fn mountInsertMenu(self: *View, scope: *ui.Scope, parent: *ui.Node) !MoreMenu {
        var items: [slash_specs.len]ui.widgets.MenuItem = undefined;
        inline for (slash_specs, 0..) |spec, i| {
            var item = try self.menuItem(scope, spec.label, .{ .insert_block = spec.kind }, false);
            item.icon_asset = slashSpecIcon(spec.kind);
            item.shortcut = spec.hint;
            items[i] = item;
        }
        const menu = try ui.widgets.Menu(.{ .items = &items, .position = .bottom_start, .width = 188 }).mount(scope, self.cx);
        const button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.plus, .a11y_label = "插入块", .base_style = S.tool() }).mount(scope, self.cx);
        button.meta.ownership.meta.test_id = "notes.insert.menu";
        try menu.trigger.appendChild(self.cx.allocator, button);
        _ = try @import("../../ui/control_hint.zig").attach(self.cx, scope, button, "插入块 (⌘/)", .{});
        try parent.appendChild(self.cx.allocator, menu.wrapper);
        return .{ .button = button, .open = menu.open.?, .wrapper = menu.wrapper };
    }

    fn applyManagement(raw: *anyopaque, mutation: management.Mutation) !void {
        const self: *View = @ptrCast(@alignCast(raw));
        switch (mutation.target) {
            .directory => |dir| try self.changeDirectory(dir, mutation),
            .note => |key| try self.changeManagedNote(key, mutation),
        }
        self.tree_dirty = true;
        self.updateBreadcrumb() catch {};
        self.redraw();
    }

    fn changeDirectory(self: *View, dir: Directory, mutation: management.Mutation) !void {
        var library = try self.store.loadLibrary(self.cx.allocator, dir.library, .include_deleted);
        defer library.deinit();
        const value = library.value;
        if (value.revision != mutation.revision) return error.RevisionChanged;
        var deleted_selection = false;
        var fallback: ?Directory = null;
        if (mutation.change == .delete) {
            if (self.key) |key| {
                if (key.library_id.eql(dir.library)) {
                    var note = try self.store.loadNote(self.cx.allocator, key, .active);
                    defer note.deinit();
                    deleted_selection = value.containsFolder(dir.folder, note.value.folder_id);
                }
            }
            if (deleted_selection) {
                try self.finishInput();
                try self.flushDraft();
            }
            try self.documents.requireUnleasedSubtreeExcept(value, dir.folder, if (deleted_selection) self.lease else null);
            if (dir.folder) |id| {
                const parent = value.folders[value.folderIndex(id) orelse return error.Unavailable].parent_id;
                fallback = .{ .library = dir.library, .folder = parent, .depth = value.folderDepth(parent) orelse 0 };
            }
        }
        if (dir.folder) |id| {
            _ = try self.store.changeFolder(dir.library, id, mutation.revision, switch (mutation.change) {
                .rename => |name| .{ .rename = name },
                .move => |parent| .{ .move = parent },
                .delete => .delete,
                .restore => |name| .{ .restore = name },
            });
        } else {
            _ = try self.store.changeLibrary(dir.library, mutation.revision, switch (mutation.change) {
                .rename => |name| .{ .rename = name },
                .delete => .delete,
                .restore => |name| .{ .restore = name },
                .move => return error.Unavailable,
            });
        }
        if (deleted_selection) {
            if (self.lease) |lease| try self.documents.release(lease);
            self.clearDocument();
        }
        if (mutation.change == .delete) {
            if (self.directory) |selected| {
                if (selected.library.eql(dir.library) and value.containsFolder(dir.folder, selected.folder)) self.directory = fallback;
            }
            if (self.key == null) self.body_dirty = true;
        } else if (mutation.change == .move) {
            if (self.directory) |selected| {
                if (selected.library.eql(dir.library) and std.meta.eql(dir.folder, selected.folder)) {
                    const parent_depth: u8 = if (mutation.change.move) |p| (value.folderDepth(p) orelse 0) else 0;
                    self.directory.?.depth = parent_depth + 1;
                }
            }
        }
    }

    fn changeManagedNote(self: *View, key: model.NoteKey, mutation: management.Mutation) !void {
        if (mutation.change == .restore) {
            _ = try self.store.changeNote(key, mutation.revision, .restore);
            return;
        }
        const lease = self.lease orelse return error.DocumentInUse;
        if (!std.meta.eql(lease.key, key)) return error.DocumentInUse;
        try self.finishInput();
        try self.settleSave();
        const snapshot = try self.documents.snapshot(lease);
        if (snapshot.stamp.base_revision != mutation.revision) return error.RevisionChanged;
        switch (mutation.change) {
            .move => |folder| {
                var library = try self.store.loadLibrary(self.cx.allocator, key.library_id, .active);
                defer library.deinit();
                const depth = library.value.folderDepth(folder) orelse return error.Unavailable;
                try self.documents.move(snapshot.stamp, folder);
                self.directory = .{ .library = key.library_id, .folder = folder, .depth = depth };
            },
            .delete => {
                try self.documents.delete(snapshot.stamp);
                self.clearDocument();
            },
            else => return error.Unavailable,
        }
    }

    fn clearDocument(self: *View) void {
        self.showCard(.none);
        self.cancelSaveTimer();
        self.cancelImagePicker();
        self.cancelExportPicker();
        if (self.export_job == null) self.setExportStatus(null);
        self.clearImportInput();
        self.import_feedback = .idle;
        self.syncImportFeedback();
        self.freeActiveLocal();
        self.syncHostTabPresentation("我的笔记", "我的笔记");
        self.lease = null;
        self.key = null;
        self.occupied = null;
        self.editing = false;
        self.reading_caret = null;
        self.editor_offset = null;
        self.source_mode = false;
        self.reading_mode = false;
        self.source_range = null;
        self.search_origin = null;
        self.showSearch(false);
        self.clearError();
        self.body_dirty = true;
        self.web_workspace_dirty = true;
    }

    fn resetImageCache(self: *View) void {
        for (self.image_slots) |slot| self.cx.allocator.free(slot.raw);
        self.cx.allocator.free(self.image_slots);
        self.image_slots = &.{};
        self.viewport_images.clearRetainingCapacity();
        self.image_resources = null;
        self.editing_row = null;
    }

    fn resetBody(self: *View) !*ui.Scope {
        self.clearSyntax();
        self.clearEditorImage();
        self.closeImageViewer();
        self.images.clearRetainingCapacity();
        self.resetImageCache();
        self.body_mode = null;
        self.body_scroll.container.setStyleInline(self.cx.allocator, .{
            .cursor = .inherit,
            .height = .fill(),
            .flex = 1,
        });
        if (self.web_slot) |slot| slot.setDisplay(if (self.web_editor != null) .flex else .none);
        self.web_loaded_key = null;
        self.web_loaded_generation = null;
        self.web_loaded_read_only = null;
        self.web_loaded_source = null;
        self.web_active_code = false;
        self.web_insert_byte = null;
        self.clearWebOutline();
        self.title = null;
        self.title_value = null;
        self.title_label = null;
        self.timestamp_labels = null;
        self.timestamps_seen = null;
        self.clearEditorState();
        return self.replaceContent(self.body_content, &self.body_scope);
    }

    fn clearEditorState(self: *View) void {
        self.code_headers.clearRetainingCapacity();
        self.folded_codes.clearRetainingCapacity();
        self.unwrapped_codes.clearRetainingCapacity();
        self.canvas_handle = null;
        self.canvas_source = null;
        self.canvas_drag = null;
        self.canvas_press = null;
        self.selection_bar = null;
        self.slash_palette = null;
        self.input = null;
        self.import_notice = null;
    }

    fn rebuildBody(self: *View) !void {
        defer self.syncDocumentTools();
        if (self.active_local) |local| {
            const key = self.key orelse return;
            try self.mountDocument(.{ .key = key, .read_only = local.read_only, .can_lock = false, .source = self.source_mode }, local.title, local.draft);
            return;
        }
        try self.updateBreadcrumb();
        const key = self.key orelse {
            _ = try self.resetBody();
            self.web_workspace_dirty = true;
            self.lock.setDisplay(.none);
            self.unlock.setDisplay(.none);
            return;
        };
        if (self.lease) |lease| {
            const value = try self.documents.snapshot(lease);
            try self.mountDocument(.{ .key = key, .read_only = value.read_only, .can_lock = true, .source = self.source_mode }, value.title, value.body_md);
            self.body_generation_seen = value.body_generation;
        } else {
            var note = try self.store.loadNote(self.cx.allocator, key, .active);
            defer note.deinit();
            try self.mountDocument(.{ .key = key, .read_only = true, .can_lock = false, .source = self.source_mode }, note.value.title, note.value.body_md);
            _ = try self.updateTimestamps(note.value.timestamps());
            self.read_revision_seen = note.value.revision;
        }
    }

    fn updateBreadcrumb(self: *View) !void {
        if (self.active_local != null) return;
        const a = self.cx.allocator;
        const library_id = if (self.key) |key| key.library_id else if (self.directory) |directory| directory.library else {
            self.path_folder_group.setDisplay(.none);
            try self.path_library.setTextContent(a, "全部笔记");
            return;
        };
        var library = try self.store.loadLibrary(a, library_id, .active);
        defer library.deinit();
        const value = library.value;
        const folder_id = if (self.lease) |lease| (try self.documents.snapshot(lease)).folder_id else if (self.key) |key| blk: {
            var note = try self.store.loadNote(a, key, .active);
            defer note.deinit();
            break :blk note.value.folder_id;
        } else self.directory.?.folder;
        const folder = if (folder_id) |id| value.folders[value.folderIndex(id) orelse return error.Unavailable] else null;
        self.path_folder_group.setDisplay(if (folder != null) .flex else .none);
        try self.path_library.setTextContent(a, value.name);
        const item = folder orelse return;
        var parts: [model.max_folder_depth][]const u8 = undefined;
        var depth: usize = 0;
        var cursor: ?model.FolderId = item.id;
        while (cursor) |id| {
            if (depth >= parts.len) break;
            const entry = value.folders[value.folderIndex(id) orelse return error.Unavailable];
            parts[depth] = entry.name;
            depth += 1;
            cursor = entry.parent_id;
        }
        std.mem.reverse([]const u8, parts[0..depth]);
        const folders = try std.mem.join(a, "  ›  ", parts[0..depth]);
        defer a.free(folders);
        try self.path_folders.setTextContent(a, folders);
        if (depth > 1) {
            const leaf = try std.fmt.allocPrint(a, "… › {s}", .{item.name});
            defer a.free(leaf);
            try self.path_leaf.setTextContent(a, leaf);
        } else {
            try self.path_leaf.setTextContent(a, item.name);
        }
    }

    fn mountDocument(self: *View, mode: BodyMode, title: []const u8, text: []const u8) !void {
        if (self.body_mode) |previous| {
            if (std.meta.eql(previous.key, mode.key) and previous.can_lock == mode.can_lock and self.editing_row != null) {
                self.body_mode = mode;
                if (previous.source != mode.source) {
                    const input = self.input.?;
                    if (mode.source) {
                        self.suspendSyntax();
                        self.cancelImagePoll();
                        for (self.images.items) |image| image.pause();
                        _ = try input.state.setLineImages(&.{});
                    }
                    input.state.invalidateProjection();
                }
            }
        }
        if (!std.meta.eql(self.body_mode, @as(?BodyMode, mode))) {
            const scope = try self.resetBody();
            try self.mountDocumentHeader(scope, mode, title);
            {
                const a = self.cx.allocator;
                const holder = try ui.box(self.cx, .{ .display = .none }, .{});
                try self.body_content.appendChild(a, holder);
                self.image_resources = holder;
            }
            self.body_mode = mode;
            if (!mode.read_only and !mode.source) self.body_scroll.container.setStyle(self.cx.allocator, .cursor, .text);
        }
        if (self.title_label) |label| {
            if (!std.mem.eql(u8, label.getText().?.content, title)) try label.setTextContent(self.cx.allocator, title);
        }
        if (self.title_value) |value| if (!std.mem.eql(u8, value.peek(), title)) value.set(title);
        try self.mountDocumentEditor(text, mode.read_only);
        self.applyDocumentPermission(mode);
        if (self.web_editor != null) {
            self.body_scroll.container.setDisplay(.none);
            if (self.web_slot) |slot| slot.setDisplay(.flex);
            try self.syncWebDocumentContent(mode, text);
            if (self.focus_pending) {
                self.focus_pending = false;
                self.focusDocument();
            }
            return;
        }
        if (self.input) |input| {
            if (!std.mem.eql(u8, input.state.getText(), text)) {
                try input.state.setTextChecked(text);
                // A background commit can replace the document mirror during
                // layout before Zenit runs this textarea's render hook.
                // Rebind the borrowed AX value immediately, not on paint.
                if (input.input.behavior.interaction.a11y) |*props| {
                    props.value_text = input.state.getText();
                }
                self.clearCodeRanges(input.state);
                if (self.lease) |lease| {
                    const document = try self.documents.state(lease);
                    _ = input.state.setAccessibilitySelection(@intCast(document.selection.anchor), @intCast(document.selection.head));
                }
            }
        }
        if (self.editor_offset) |offset| if (self.input) |input| {
            const caret: u32 = @intCast(@min(offset, text.len));
            _ = input.state.setAccessibilitySelection(caret, caret);
            self.editor_offset = null;
        };
        if (self.focus_pending) {
            self.focus_pending = false;
            self.cx.setFocus(if (self.input) |value| value.input else self.root);
        }
    }

    fn applyDocumentPermission(self: *View, mode: BodyMode) void {
        const effective_ro = mode.read_only or self.reading_mode;
        self.lock.setDisplay(if (mode.can_lock and !mode.read_only) .flex else .none);
        self.unlock.setDisplay(if (mode.can_lock and mode.read_only) .flex else .none);
        self.image_disabled.set(effective_ro);
        if (self.input) |input| {
            input.state.setReadOnly(effective_ro);
            input.state.hide_caret = effective_ro;
        }
        if (self.title) |title| {
            if (effective_ro) title.setEditing(self.cx, false);
            title.state.editable_click_activation = !effective_ro;
            title.node.setFocusable(!effective_ro);
            if (title.node.behavior.interaction.a11y) |*semantics| semantics.readonly = effective_ro;
        }
    }

    fn mountDocumentHeader(self: *View, scope: *ui.Scope, mode: BodyMode, title: []const u8) !void {
        const cx = self.cx;
        const compact = self.compact == true;
        const header = try ui.box(cx, S.stack(4), .{});
        try self.body_content.appendChild(cx.allocator, header);
        self.lock.setDisplay(if (mode.can_lock and !mode.read_only) .flex else .none);
        self.unlock.setDisplay(if (mode.can_lock and mode.read_only) .flex else .none);
        self.image_disabled.set(mode.read_only);
        if (!mode.can_lock) {
            const heading = try ui.text(cx, "", S.text(if (compact) 24 else 28, 650, S.theme.current().fg_1));
            heading.meta.ownership.meta.test_id = "notes.title";
            S.theme.bindInk(heading, "fg_1");
            self.title_label = heading;
            try heading.setTextContent(cx.allocator, title);
            try header.appendChild(cx.allocator, heading);
        } else {
            const title_value = try scope.createText(title, .{});
            self.title_value = title_value;
            const title_edit = try scope.createState(TitleEdit, .{ .view = self, .value = title_value });
            self.title_width = self.bodyWidth();
            self.title = try ui.widgets.EditableText(.{
                .value = ui.split(title_value, cx.on(TitleEdit, title_edit, TitleEdit.accept)),
                .font_size = @as(f32, if (compact) 24 else 28),
                .wrap_width = self.title_width,
                .activation = .click,
                .on_change = cx.on(View, self, titleChanged),
            }).mountResult(scope, cx);
            self.title.?.state.accept_newline = false;
            self.title.?.node.meta.ownership.meta.test_id = "notes.title";
            try header.appendChild(cx.allocator, self.title.?.node);
        }
        const timestamps = try ui.box(cx, .{ .width = .fill(), .direction = .row, .gap = 12, .flex_wrap = .wrap }, .{});
        try header.appendChild(cx.allocator, timestamps);
        var labels: [2]*ui.Node = undefined;
        for ([_][]const u8{ "notes.created-at", "notes.updated-at" }, &labels) |id, *label| {
            label.* = try ui.text(cx, "", S.text(12, 400, S.theme.current().fg_3));
            label.*.setStyle(cx.allocator, .flex_shrink, 0);
            label.*.meta.ownership.meta.test_id = id;
            S.theme.bindInk(label.*, "fg_3");
            try timestamps.appendChild(cx.allocator, label.*);
        }
        self.timestamp_labels = labels;
        if (self.occupied != null) {
            const occupied = try self.actionButton(scope, .{ .focus_editor = self.key.? }, "在编辑窗口中打开", ui.icons.external_link, false, "notes.document.focus-editor");
            try self.body_content.appendChild(cx.allocator, occupied);
        }
    }

    fn updateTimestamps(self: *View, timestamps: model.Timestamps) !bool {
        const labels = self.timestamp_labels orelse return false;
        if (std.meta.eql(self.timestamps_seen, @as(?model.Timestamps, timestamps))) return false;
        const localDateTimestamp = @import("../../ui/terminal_surface_input.zig").localDateTimestamp;
        for (labels, [_][]const u8{ "创建于", "更新于" }, [_]?i64{ timestamps.created_at, timestamps.updated_at }) |label, prefix, stamp| {
            var date: [19]u8 = undefined;
            const value = if (stamp) |ms| localDateTimestamp(&date, ms) catch "未知" else "未知";
            var buffer: [48]u8 = undefined;
            try label.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&buffer, "{s} {s}", .{ prefix, value }));
        }
        self.timestamps_seen = timestamps;
        return true;
    }

    fn clickBodyBackground(self: *View) void {
        const mode = self.body_mode orelse return;
        if (mode.read_only or mode.source or self.pending != null or !self.acceptsNewEdits()) return;
        const x = self.cx.mouse_x;
        const y = self.cx.mouse_y;
        const viewport = self.body_scroll.container.globalRect();
        if (!viewport.contains(x, y) or x > viewport.x + viewport.w - 12) return;
        if (self.title) |title| if (title.node.globalRect().contains(x, y)) return;
        if (self.timestamp_labels) |labels| {
            if (labels[0].parent.?.globalRect().contains(x, y)) return;
        }
        if (self.input) |input| {
            if (input.wrapper.globalRect().contains(x, y) or input.state.imeIsComposing()) return;
            if (self.import_notice) |notice| if (notice.root.globalRect().contains(x, y)) return;
            const caret: u32 = @intCast(input.state.getText().len);
            if (input.state.setAccessibilitySelection(caret, caret)) self.cx.setFocus(input.input);
            return;
        }
    }

    fn bodyWidth(self: *View) f32 {
        const padding = self.body.style.padding;
        return @max(1, self.body_content.globalRect().w - padding.left - padding.right);
    }

    fn updateImageIndex(self: *View, tree: *const markdown_document.Parsed, text: []const u8) !void {
        const a = self.cx.allocator;
        var next: std.ArrayList(ImageSlot) = .empty;
        errdefer {
            for (next.items) |slot| a.free(slot.raw);
            next.deinit(a);
        }
        for (tree.nodes) |node| {
            if (node.kind != .image) continue;
            const line = tree.lines[tree.lineAt(node.range.start) orelse continue];
            if (line.role != .normal or line.content.end > text.len or line.content.end - line.content.start > 4096) continue;
            const raw = line.content.text(text);
            // Only private, top-level standalone Note asset lines have a
            // texture. The decoder rechecks authorization at disk access.
            if (assets.parseImageLine(raw) == null) continue;
            if (next.items.len != 0 and next.items[next.items.len - 1].offset == line.content.start) continue;
            const copy = try a.dupe(u8, raw);
            errdefer a.free(copy);
            try next.append(a, .{ .offset = line.content.start, .raw = copy });
        }
        std.mem.sort(ImageSlot, next.items, {}, struct {
            fn less(_: void, lhs: ImageSlot, rhs: ImageSlot) bool {
                return lhs.offset < rhs.offset;
            }
        }.less);
        var previous: std.StringHashMap(usize) = .init(a);
        defer previous.deinit();
        const links = try a.alloc(?usize, self.image_slots.len);
        defer a.free(links);
        var index = self.image_slots.len;
        while (index != 0) {
            index -= 1;
            const raw = self.image_slots[index].raw;
            links[index] = previous.get(raw);
            try previous.put(raw, index);
        }
        const published = try next.toOwnedSlice(a);
        for (published, 0..) |*slot, i| {
            const first = previous.getPtr(slot.raw) orelse continue;
            const matched = &self.image_slots[first.*];
            const sibling = links[first.*];
            if (sibling) |id| first.* = id else _ = previous.remove(slot.raw);
            slot.size = matched.size;
            slot.visible = matched.visible;
            matched.visible = null;
            if (slot.visible) |visible| visible.index = i;
        }
        for (self.image_slots) |old| {
            if (old.visible) |image| self.removeViewportImage(image);
            a.free(old.raw);
        }
        a.free(self.image_slots);
        self.image_slots = published;
        self.render_counts.parses += 1;
    }

    fn showViewportImage(self: *View, index: usize) !void {
        const backend = self.texture_backend orelse return;
        const holder = self.image_resources orelse return;
        const slot = &self.image_slots[index];
        const source = assets.parseImageLine(slot.raw) orelse return;
        const cx = self.cx;
        const a = cx.allocator;
        try self.viewport_images.ensureUnusedCapacity(a, 1);
        try self.images.ensureUnusedCapacity(a, 1);
        const scope = try self.body_scope.?.childScope();
        errdefer scope.dispose();
        const node = try ui.box(cx, S.stack(0), .{});
        errdefer cx.destroyDetached(node);
        const image = try editor_images.Image.mount(cx, scope, self.store, self.key.?.library_id, backend, slot.raw, source, node, .{ .context = self, .show = showImage });
        const resource = try scope.createState(VisibleImage, .{ .index = index, .node = node, .scope = scope, .image = image });
        try holder.appendChild(a, node);
        self.images.appendAssumeCapacity(image);
        self.viewport_images.appendAssumeCapacity(resource);
        slot.visible = resource;
        self.render_counts.mounts += 1;
    }

    fn removeViewportImage(self: *View, resource: *VisibleImage) void {
        const image = resource.image;
        if (self.viewed_image == image) self.closeImageViewer();
        _ = self.images.swapRemove(std.mem.indexOfScalar(*editor_images.Image, self.images.items, image).?);
        _ = self.viewport_images.swapRemove(std.mem.indexOfScalar(*VisibleImage, self.viewport_images.items, resource).?);
        const scope = resource.scope;
        self.cx.detachChild(self.image_resources.?, resource.node);
        self.cx.destroyDetached(resource.node);
        scope.dispose();
    }

    fn revealSource(self: *View) bool {
        if (self.reading_caret) |caret| {
            const revealed = self.revealEditorRange(.{ .start = caret, .end = caret }, false);
            if (revealed) self.reading_caret = null;
            return revealed;
        }
        const source = self.source_range orelse return false;
        const shown_revision = if (self.lease) |lease| revision: {
            const document = self.documents.state(lease) catch return false;
            break :revision if (document.dirty) null else document.stamp.base_revision;
        } else self.read_revision_seen;
        if (shown_revision != source.revision) {
            self.source_range = null;
            self.setBanner("内容已更新", false);
            return false;
        }
        if (self.web_editor) |web| {
            var key_buf: [65]u8 = undefined;
            const note_key_str: []const u8 = if (self.key) |k| blk: {
                const lh = std.fmt.bytesToHex(k.library_id.bytes, .lower);
                const nh = std.fmt.bytesToHex(k.note_id.bytes, .lower);
                break :blk std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ &lh, &nh }) catch "";
            } else "";
            web.revealRange(note_key_str, source.range.start_byte, source.range.end_byte, "") catch {};
            self.source_range = null;
            return true;
        }
        const revealed = self.revealEditorRange(.{ .start = source.range.start_byte, .end = source.range.end_byte }, false);
        if (revealed) self.source_range = null;
        return revealed;
    }

    fn editorImageLine(self: *View) ?struct { raw: []const u8, source: assets.ImageLine } {
        const input = self.input orelse return null;
        const text = input.state.getText();
        const caret = input.state.cursor.offset;
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..caret], '\n')) |newline| newline + 1 else 0;
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const raw = text[start..end];
        const source = assets.parseImageLine(raw) orelse return null;
        if (!assets.allowsImageParagraphAfter(text[0..start])) return null;
        return .{ .raw = raw, .source = source };
    }

    fn previewEditorImage(self: *View) !void {
        const line = self.editorImageLine() orelse return self.setBanner("请先将光标移到图片所在行", false);
        const backend = self.texture_backend orelse return;
        const key = self.key orelse return;
        self.clearEditorImage();
        const scope = try self.body_scope.?.childScope();
        errdefer scope.dispose();
        const image = try editor_images.Image.mount(self.cx, scope, self.store, key.library_id, backend, line.raw, line.source, self.body_content, .{ .context = self, .show = showImage });
        image.node.setDisplay(.none);
        self.editor_image = .{ .scope = scope, .image = image };
    }

    fn clearEditorImage(self: *View) void {
        const preview = self.editor_image orelse return;
        self.editor_image = null;
        if (self.viewed_image == preview.image) self.closeImageViewer();
        self.cx.detachChild(self.body_content, preview.image.node);
        self.cx.destroyDetached(preview.image.node);
        preview.scope.dispose();
    }

    fn updateEditorImage(self: *View) bool {
        const preview = if (self.editor_image) |*value| value else return false;
        if (!preview.pending) return false;
        const image = preview.image;
        _ = image.tick(true, @max(1, self.bodyWidth()), true, 96 * 1024 * 1024) catch {
            image.failed = true;
        };
        if (image.texture != null) {
            preview.pending = false;
            showImage(self, image);
            return true;
        }
        if (image.failed) {
            self.clearEditorImage();
            self.setBanner("无法读取图片", false);
            return true;
        }
        if (image.job != null and self.image_poll_timer == null) {
            self.image_poll_timer = self.cx.setTimer(20 * std.time.ns_per_ms, imagePoll, self) catch null;
        }
        return false;
    }

    fn updateEditorImageBlocks(self: *View) !bool {
        const row = if (self.editing_row) |*value| value else return false;
        if (self.texture_backend == null) return false;
        const input = self.input.?.state;
        const revision = input.doc.revision;
        if (row.image_revision != revision) {
            // Painting the latest byte mapping must never use an earlier AST.
            const tree = self.syntax_cache.get(revision) orelse return false;
            try self.updateImageIndex(tree, input.getText());
            row.image_revision = revision;
        }
        const visible = input.visibleSourceOffsets();
        var changed = false;
        var i = self.viewport_images.items.len;
        while (i > 0) {
            i -= 1;
            const resource = self.viewport_images.items[i];
            if (resource.image == self.viewed_image) continue;
            const slot = &self.image_slots[resource.index];
            if (slot.offset >= visible.start and slot.offset <= visible.end) continue;
            slot.visible = null;
            self.removeViewportImage(resource);
            changed = true;
        }
        const first = std.sort.partitionPoint(ImageSlot, self.image_slots, visible.start, struct {
            fn before(start: usize, slot: ImageSlot) bool {
                return slot.offset < start;
            }
        }.before);
        for (self.image_slots[first..], first..) |slot, index| {
            if (slot.offset > visible.end) break;
            if (slot.visible != null) continue;
            try self.showViewportImage(index);
            changed = true;
        }
        return changed;
    }

    fn syncEditorLineImages(self: *View) !bool {
        const row = self.editing_row orelse return false;
        if (self.texture_backend == null or self.source_mode) return false;
        const input = self.input.?.state;
        if (row.image_revision != input.doc.revision) return false;
        const width = self.bodyWidth();
        self.line_images.clearRetainingCapacity();
        for (self.image_slots) |*slot| {
            const image = if (slot.visible) |resource| resource.image else null;
            if (image) |value| if (value.decoded.width != 0) {
                slot.size = .{ .width = @floatFromInt(value.decoded.width), .height = @floatFromInt(value.decoded.height) };
            };
            const size = slot.size orelse continue;
            const scale = @min(1, width / size.width);
            try self.line_images.append(self.cx.allocator, .{
                .offset = slot.offset,
                .texture = if (image) |value| value.texture else null,
                .width = size.width * scale,
                .height = size.height * scale,
            });
        }
        return try input.setLineImages(self.line_images.items);
    }

    fn updateImages(self: *View) bool {
        const editor_updated = self.updateEditorImage();
        if (self.images.items.len == 0) return editor_updated;
        const width = self.bodyWidth();
        if (self.body_scroll.container.globalRect().h <= 0 or width <= 1) return editor_updated;
        var running: usize = 0;
        var used: usize = 0;
        for (self.images.items) |image| {
            used += image.bytes();
            if (image.job != null) running += 1;
        }
        var changed = editor_updated;
        for (self.images.items) |image| {
            const had_job = image.job != null;
            const before = image.bytes();
            if (image.tick(true, width, running < 2, (96 * 1024 * 1024) -| used)) |updated| {
                changed = changed or updated;
            } else |_| {
                image.failed = true;
            }
            if (image.job != null and !had_job) {
                running += 1;
                self.render_counts.decodes += 1;
            }
            if (image.job == null and had_job) running -= 1;
            used += image.bytes() -| before;
        }
        if (running != 0 and self.image_poll_timer == null) {
            self.image_poll_timer = self.cx.setTimer(20 * std.time.ns_per_ms, imagePoll, self) catch null;
        }
        return changed;
    }

    fn imagePoll(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.image_poll_timer = null;
        if (!self.search_open) self.redraw();
    }

    fn cancelImagePoll(self: *View) void {
        if (self.image_poll_timer) |timer| self.cx.clearTimer(timer);
        self.image_poll_timer = null;
    }

    fn showImage(raw: *anyopaque, image: *editor_images.Image) void {
        const self: *View = @ptrCast(@alignCast(raw));
        const texture = image.texture orelse return;
        self.closeImageViewer();
        self.viewed_image = image;
        image.pinned = true;
        _ = self.fitImageViewer();
        self.image_modal_node.setImage(.{ .texture_id = texture });
        self.image_open.set(true);
        self.redraw();
    }

    fn fitImageViewer(self: *View) bool {
        const image = self.viewed_image orelse return false;
        const bounds = self.root.globalRect();
        if (bounds.w <= 0 or bounds.h <= 0) return false;
        const width: f32 = @floatFromInt(image.decoded.width);
        const height: f32 = @floatFromInt(image.decoded.height);
        const scale = @max(0, @min(1, @min((bounds.w - 96) / width, (bounds.h - 120) / height)));
        const fit_width = width * scale;
        const fit_height = height * scale;
        const node = self.image_modal_node;
        if (node.style.width == .px and node.style.width.px == fit_width and node.style.height == .px and node.style.height.px == fit_height) return false;
        node.setStyleInline(self.cx.allocator, .{ .width = .{ .px = fit_width }, .height = .{ .px = fit_height } });
        self.image_modal_dialog.setStyleInline(self.cx.allocator, .{ .width = .{ .px = fit_width + 32 } });
        return true;
    }

    fn closeImageViewer(self: *View) void {
        if (self.viewed_image) |image| {
            image.pinned = false;
            self.viewed_image = null;
            self.image_modal_node.setImage(null);
            self.image_open.set(false);
        }
    }

    fn imageModalChanged(self: *View, opened: bool) void {
        if (!opened) self.closeImageViewer();
    }

    fn markdownOptions(self: *const View) ui.widgets.MarkdownOptions {
        return S.markdownOptions(self.compact == true);
    }

    fn projectNoteLine(raw: *anyopaque, a: std.mem.Allocator, line: ui.widgets.input.TextareaState.Projection.Line) anyerror!?rich_projection.LiveLine {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.source_mode) return null;
        const tree = self.syntax_cache.get(line.revision) orelse {
            if (self.presentedLine(line.revision, line.index)) |mapped| {
                if (mapped.edited) {
                    if (mapped.code) {
                        var display = try rich_projection.build(a, line.raw, line.options, .{ .size = line.options.code_font_size }, &.{.{ .range = .{ .start = 0, .end = line.raw.len }, .kind = .code_body }}, &.{});
                        errdefer rich_projection.deinit(display, a);
                        try self.projectPendingCodeInk(a, line, mapped, line.start, &display);
                        return display;
                    }
                    return self.projectPendingTypingLine(a, line);
                }
                const descriptor = mapped.tree.lines[mapped.index];
                if (descriptor.role == .fence_open and !self.editingCodeOpening(line.start, line.start + line.raw.len)) {
                    if (descriptor.block) |slot| if (mapped.tree.nodes[slot].syntax.closing != null and line.raw.len > 0)
                        return try rich_projection.build(a, line.raw, line.options, .{ .size = line.options.code_font_size }, &.{}, &.{.{ .range = .{ .start = 0, .end = line.raw.len } }});
                }
                var display = (try rich_projection.projectParsedLine(a, mapped.tree, mapped.index, descriptor.raw.start, line.raw, line.options, .{
                    .reading_mode = self.reading_mode,
                    .caret = projectedCaret(line.caret, line.start, line.raw.len, descriptor.raw.start),
                    .anchor = projectedCaret(line.anchor, line.start, line.raw.len, descriptor.raw.start),
                })) orelse return null;
                errdefer rich_projection.deinit(display, a);
                try self.projectPendingCodeInk(a, line, mapped, line.start, &display);
                return display;
            }
            return self.projectTypingLine(a, line);
        };
        // The standard native block paints when a verified graph is closed.
        // For all other states (unsupported, too wide, caret, selection or
        // IME inside), display the exact original lines including the fence.
        if (self.isMermaidLine(tree, line.index)) return null;
        if (!self.source_mode and line.index < tree.lines.len) {
            const descriptor = tree.lines[line.index];
            if (descriptor.role == .fence_open and !self.editingCodeOpening(descriptor.raw.start, descriptor.raw.end)) if (descriptor.block) |block| {
                if (tree.nodes[block].syntax.closing != null and line.raw.len > 0)
                    return try rich_projection.build(a, line.raw, line.options, .{ .size = line.options.code_font_size }, &.{}, &.{.{ .range = .{ .start = 0, .end = line.raw.len } }});
            };
        }
        var projected = (try rich_projection.projectParsedLine(a, tree, line.index, line.start, line.raw, line.options, .{
            .source_mode = self.source_mode,
            .reading_mode = self.reading_mode,
            .caret = line.caret,
            .anchor = line.anchor,
        })) orelse return null;
        errdefer rich_projection.deinit(projected, a);
        try self.projectCodeInk(a, tree, line, line.start, &projected, S.theme.current().surface_1);
        return projected;
    }

    fn editingCodeOpening(self: *const View, start: usize, end: usize) bool {
        if (self.reading_mode) return false;
        const input = self.input orelse return false;
        if (self.cx.focus_manager.getFocused() != input.input) return false;
        const source = input.state.getText();
        var content_end = @min(end, source.len);
        if (content_end > start and source[content_end - 1] == '\n') content_end -= 1;
        if (content_end > start and source[content_end - 1] == '\r') content_end -= 1;
        const caret = input.state.cursor.offset;
        if (caret >= start and caret <= content_end) return true;
        if (input.state.cursor.anchor) |anchor| if (anchor >= start and anchor <= content_end) return true;
        return false;
    }

    fn noteProjectionReady(raw: *anyopaque, revision: u64) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        return self.source_mode or self.syntax_cache.tree_revision == revision or self.syntax_cache.fallback_revision == revision or
            (self.pending_presentation.revision == revision and self.pending_presentation.base_revision == self.syntax_cache.tree_revision);
    }

    fn presentedLine(self: *View, revision: u64, index: usize) ?PresentedLine {
        const map = &self.pending_presentation;
        if (map.revision != revision) return null;
        const tree = self.syntax_cache.get(map.base_revision orelse return null) orelse return null;
        var original = index;
        var edited = false;
        var code = false;
        var i = map.changes.items.len;
        while (i > 0) {
            i -= 1;
            const edit = map.changes.items[i];
            if (original < edit.first) continue;
            if (original <= edit.first + edit.inserted_lines) {
                if (!edited) code = edit.code;
                edited = true;
                original = edit.first;
            } else original = original - edit.inserted_lines + edit.removed_lines;
        }
        if (original >= tree.lines.len) return null;
        return .{ .tree = tree, .index = original, .edited = edited, .code = code };
    }

    fn presentedSourceLine(self: *View, original: usize) ?usize {
        var index = original;
        for (self.pending_presentation.changes.items) |edit| {
            if (index < edit.first) continue;
            if (index <= edit.first + edit.removed_lines) return null;
            index = index - edit.removed_lines + edit.inserted_lines;
        }
        return index;
    }

    fn rememberPresentation(self: *View, input: *NativeTextarea, edit: NativeTransactions.Edit) void {
        self.rememberPresentationBatch(input, &.{.{ .start = edit.start, .end = edit.end, .text = edit.text }});
    }

    fn rememberPresentationBatch(self: *View, input: *NativeTextarea, edits: []const NativeTransactions.Replacement) void {
        const map = &self.pending_presentation;
        const revision = input.doc.revision;
        const tree = self.syntax_cache.get(revision);
        if (tree != null) {
            map.clear();
            map.base_revision = revision;
            map.revision = revision;
        } else if (map.revision != revision) {
            map.clear();
            return;
        }
        // Native and canonical batch edits are sorted in source order. Map
        // them backwards, so each original lower offset stays valid.
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const edit = edits[i];
            const first = input.doc.offsetToLineCol(edit.start).line;
            const last = input.doc.offsetToLineCol(edit.end).line;
            var code = false;
            if (tree) |current| {
                if (first < current.lines.len) {
                    const row = current.lines[first];
                    if (row.block) |slot| code = row.role == .fence_body or current.nodes[slot].kind == .indented_code;
                }
            } else {
                const row = self.presentedLine(revision, first) orelse {
                    map.clear();
                    return;
                };
                code = row.code;
                if (!row.edited) {
                    const descriptor = row.tree.lines[row.index];
                    if (descriptor.block) |slot| code = descriptor.role == .fence_body or row.tree.nodes[slot].kind == .indented_code;
                }
            }
            const inserted = std.mem.count(u8, edit.text, "\n");
            const change: PendingPresentation.Change = .{ .first = first, .removed_lines = last - first, .inserted_lines = inserted, .code = code };
            const prior = if (map.changes.items.len > 0) map.changes.items[map.changes.items.len - 1] else null;
            // Repeated typing on one physical row needs one entry, including
            // punctuation and a candidate commit; no source copy is retained.
            if (!(prior != null and prior.?.first == first and prior.?.removed_lines == 0 and prior.?.inserted_lines == 0 and change.removed_lines == 0 and change.inserted_lines == 0)) {
                map.changes.append(self.cx.allocator, change) catch {
                    map.clear();
                    return;
                };
            }
        }
        map.revision = revision +% 1;
    }

    fn projectPendingTypingLine(self: *View, a: std.mem.Allocator, line: NativeTextarea.Projection.Line) !?rich_projection.LiveLine {
        const tree = self.boundedTypingTree(line.raw, line.revision, line.index) orelse return null;
        return rich_projection.projectParsedLine(a, tree, 0, 0, line.raw, line.options, .{
            .caret = if (line.caret) |caret| if (caret >= line.start) caret - line.start else null else null,
            .anchor = if (line.anchor) |anchor| if (anchor >= line.start) anchor - line.start else null else null,
        });
    }

    const PendingCodeLines = struct {
        view: *View,
        revision: u64,
        block: usize,

        fn lineAt(self: PendingCodeLines, index: usize) ?[]const u8 {
            const mapped = self.view.presentedLine(self.revision, index) orelse return null;
            const descriptor = mapped.tree.lines[mapped.index];
            if ((mapped.edited and !mapped.code) or descriptor.role != .fence_body or descriptor.block != self.block) return null;
            const native = (self.view.input orelse return null).state;
            const start = native.doc.getLineStart(index);
            const end = native.doc.getLineEnd(index);
            const prefix = descriptor.visible.start - descriptor.raw.start;
            const suffix = descriptor.content.end - descriptor.visible.end + @as(usize, if (end > start and native.getText()[end - 1] == '\r') 1 else 0);
            if (prefix + suffix > end - start) return null;
            return native.getText()[start + prefix .. end - suffix];
        }
    };

    fn projectPendingCodeInk(self: *View, a: std.mem.Allocator, line: NativeTextarea.Projection.Line, mapped: PresentedLine, origin: usize, projection: *rich_projection.LiveLine) !void {
        const descriptor = mapped.tree.lines[mapped.index];
        if (descriptor.role != .fence_body or (mapped.edited and !mapped.code)) return;
        const slot = descriptor.block orelse return;
        const block = mapped.tree.nodes[slot];
        const info = block.info orelse return;
        const old_opening = mapped.tree.lineAt(block.range.start) orelse return;
        const opening = self.presentedSourceLine(old_opening) orelse return;
        const input = (self.input orelse return).state;
        const opening_start = input.doc.getLineStart(opening);
        const old_start = mapped.tree.lines[old_opening].raw.start;
        if (info.start < old_start or opening_start + info.end - old_start > input.doc.getLineEnd(opening)) return;
        const language = code_highlight.languageOf(input.getText()[opening_start + info.start - old_start .. opening_start + info.end - old_start]) orelse return;
        const source = PendingCodeLines{ .view = self, .revision = line.revision, .block = slot };
        const text = source.lineAt(line.index) orelse return;
        const viewport = input.visibleSourceOffsets();
        if (text.len > code_highlight.max_line_bytes or line.start > viewport.end or line.start + line.raw.len < viewport.start) return;
        const before = self.code_context.beforeLine(line.revision, opening_start, language, opening + 1, line.index, source, PendingCodeLines.lineAt) orelse return;
        var tokens: [code_highlight.max_line_tokens]code_highlight.Token = undefined;
        const result = code_highlight.scan(text, language, before, &tokens) catch return;
        self.code_context.advance(line.revision, opening_start, language, line.index, result.next);
        const content_start = line.start + descriptor.visible.start - descriptor.raw.start;
        if (content_start < origin) return;
        try rich_projection.inkCode(a, projection, content_start - origin, tokens[0..result.count], self.inkPalette(line.options.live_code_block_bg orelse S.theme.current().surface_1, line.options.code_color));
    }

    fn foldedCode(self: *const View, start: usize) ?usize {
        for (self.folded_codes.items, 0..) |fold, i| if (fold.start == start) return i;
        return null;
    }

    fn validFold(tree: *const markdown_document.Parsed, fold: FoldedCode, source_len: usize) bool {
        if (fold.start >= fold.body_start or fold.body_start > fold.end or fold.end > source_len) return false;
        const id = rich_projection.codeAncestor(tree, fold.start) orelse return false;
        const block = tree.nodes[id];
        if (block.kind != .fenced_code or block.range.start != fold.start or block.range.end != fold.end) return false;
        const opening = block.syntax.opening orelse return false;
        const closing = block.syntax.closing orelse return false;
        const first = tree.lineAt(fold.start) orelse return false;
        const last = tree.lineAt(closing.start) orelse return false;
        return first < last and first + 1 < tree.lines.len and
            tree.lines[first].role == .fence_open and tree.lines[first].block == id and
            tree.lines[last].role == .fence_close and tree.lines[last].block == id and
            tree.lines[first + 1].raw.start == fold.body_start and
            opening.start >= fold.start and opening.end <= fold.body_start and
            closing.start >= fold.body_start and closing.end <= fold.end;
    }

    /// Pending parses may reuse mapped fold geometry. Once current grammar is
    /// known, only the exact same closed fence is allowed to keep hiding bytes.
    fn reconcileFoldedCodes(self: *View, input: *NativeTextarea) bool {
        if (self.folded_codes.items.len == 0) return false;
        const tree = self.syntax_cache.get(input.doc.revision) orelse {
            if (self.syntax_cache.fallback_revision != input.doc.revision) return false;
            self.folded_codes.clearRetainingCapacity();
            return true;
        };
        var changed = false;
        var i = self.folded_codes.items.len;
        while (i > 0) {
            i -= 1;
            if (!validFold(tree, self.folded_codes.items[i], input.doc.totalLength())) {
                _ = self.folded_codes.orderedRemove(i);
                changed = true;
            }
        }
        return changed;
    }

    /// Batch/whole-document transactions do not pass through the single-edit
    /// source-range mapper. Drop their presentation ranges after a landed edit.
    fn clearCodeRanges(self: *View, input: *NativeTextarea) void {
        const changed = self.folded_codes.items.len != 0 or self.unwrapped_codes.items.len != 0;
        self.folded_codes.clearRetainingCapacity();
        self.unwrapped_codes.clearRetainingCapacity();
        if (changed) input.invalidateProjection();
    }

    fn headingDecoration(level: u8) NativeTextarea.Projection.Decoration {
        return switch (level) {
            1 => .{
                .before = 24,
                .after = 12,
                .line_height = 36,
                .border_bottom_color = S.headingRuleColor(),
                .border_bottom_width = 1,
            },
            2 => .{
                .before = 20,
                .after = 10,
                .line_height = 30,
                .border_bottom_color = S.headingRuleColor(),
                .border_bottom_width = 1,
            },
            3 => .{ .before = 16, .after = 8, .line_height = 28 },
            else => .{ .before = 12, .after = 6, .line_height = 26 },
        };
    }

    fn decorateNoteLine(raw: *anyopaque, line: NativeTextarea.Projection.Line) NativeTextarea.Projection.Decoration {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.source_mode) return .{};
        for (self.folded_codes.items) |fold| {
            if (line.start >= fold.body_start and line.start < fold.end) return .{ .background = S.theme.current().well, .hidden = true };
        }
        var index = line.index;
        const tree = self.syntax_cache.get(line.revision) orelse mapped: {
            if (self.presentedLine(line.revision, line.index)) |mapped| {
                if (!mapped.edited) {
                    index = mapped.index;
                    break :mapped mapped.tree;
                }
                if (mapped.code) return .{
                    .background = S.theme.current().well,
                    .line_height = S.code_line_height_px,
                    .inset_left = 14,
                    .inset_right = 14,
                    .border_x_color = S.codeBorderColor(),
                    .border_x_width = 1,
                };
                if (self.boundedTypingTree(line.raw, line.revision, line.index)) |local| if (local.nodes[0].first_child) |slot| {
                    const node = local.nodes[slot];
                    if (node.kind == .heading) return headingDecoration(node.heading_level);
                };
                return .{};
            }
            if (self.typing_context) |proof| if (proof.revision == line.revision and proof.index == line.index) {
                if (proof.code) return .{
                    .background = S.theme.current().well,
                    .line_height = S.code_line_height_px,
                    .inset_left = 14,
                    .inset_right = 14,
                    .border_x_color = S.codeBorderColor(),
                    .border_x_width = 1,
                };
                if (proof.heading_level > 0) return headingDecoration(proof.heading_level);
            };
            return .{};
        };
        if (index >= tree.lines.len) return .{};
        const descriptor = tree.lines[index];
        const block_id = descriptor.block orelse return .{};
        const block = tree.nodes[block_id];
        if (block.kind == .heading) return headingDecoration(block.heading_level);
        if (block.kind == .thematic_break) return .{ .before = 14, .after = 14 };
        if (block.kind == .table_row) {
            return .{
                .line_height = S.table_row_height_px,
                .wrap_cells = true,
                .background = if (block.header) S.tableHeaderBg() else null,
                .border_top_color = if (block.header) S.tableBorderColor() else null,
                .border_top_width = if (block.header) 1 else 0,
                .border_bottom_color = S.tableBorderColor(),
                .border_bottom_width = 1,
                .border_x_color = S.tableBorderColor(),
                .border_x_width = 1,
            };
        }
        if (block.kind == .fenced_code or block.kind == .indented_code) {
            if (self.isMermaidLine(tree, index)) return .{};
            const start = block.range.start;
            const folded = self.foldedCode(start) != null;
            const hidden = (folded and descriptor.role != .fence_open) or descriptor.role == .fence_close;
            if (descriptor.role == .fence_open) {
                return .{
                    .background = S.theme.current().well,
                    .line_height = 26,
                    .before = 6,
                    .after = 0,
                    .radius_top = 8,
                    .radius_bottom = if (folded) 8 else 0,
                    .border_x_color = S.codeBorderColor(),
                    .border_x_width = 1,
                    .border_bottom_color = if (folded) S.codeBorderColor() else null,
                    .border_bottom_width = if (folded) 1 else 0,
                };
            }
            const first_body = index > 0 and tree.lines[index - 1].role == .fence_open and tree.lines[index - 1].block == block_id;
            const last_body = (index + 1 < tree.lines.len and tree.lines[index + 1].role == .fence_close and tree.lines[index + 1].block == block_id) or
                (block.kind == .indented_code and (index + 1 >= tree.lines.len or tree.lines[index + 1].block != block_id));
            const unwrapped = !self.wrap_code or std.mem.indexOfScalar(usize, self.unwrapped_codes.items, start) != null;
            return .{
                .background = S.theme.current().well,
                .hidden = hidden,
                .line_height = S.code_line_height_px,
                .before = if (first_body) 8 else 0,
                .after = if (last_body) 8 else 0,
                .inset_left = if (unwrapped) 0 else 14,
                .inset_right = if (unwrapped) 0 else 14,
                .radius_bottom = if (last_body) 8 else 0,
                .border_x_color = S.codeBorderColor(),
                .border_x_width = 1,
                .border_bottom_color = if (last_body) S.codeBorderColor() else null,
                .border_bottom_width = if (last_body) 1 else 0,
            };
        }
        const q_depth = rich_projection.quoteDepth(tree, block_id);
        if (q_depth > 0) {
            const prev_quoted = index > 0 and rich_projection.quoteDepth(tree, tree.lines[index - 1].block) > 0;
            const next_quoted = index + 1 < tree.lines.len and rich_projection.quoteDepth(tree, tree.lines[index + 1].block) > 0;
            return .{
                .background = S.quoteBgColor(),
                .accent_bar_color = S.quoteBarColor(),
                .accent_bar_width = 3,
                .accent_bar_offset = 0,
                .inset_left = 16 + 12 * @as(f32, @floatFromInt(q_depth - 1)),
                .inset_right = 12,
                .before = if (!prev_quoted) 4 else 0,
                .after = if (!next_quoted) 4 else 0,
                .radius_top = if (!prev_quoted) 4 else 0,
                .radius_bottom = if (!next_quoted) 4 else 0,
            };
        }
        const l_depth = rich_projection.listDepth(tree, block_id);
        if (l_depth > 0) {
            return .{
                .inset_left = 4 + 18 * @as(f32, @floatFromInt(l_depth - 1)),
                .hanging_indent = 16,
            };
        }
        return .{};
    }

    // A long document's current tree is produced off-thread. For a single-line
    // edit we know whether the *unchanged preceding context* was top-level;
    // never carry old marks, offsets or text across a revision. A selection,
    // multiline edit or unknown outer container invalidates that proof.
    fn rememberTypingContext(self: *View, input: *NativeTextarea, edit: NativeTransactions.Edit) void {
        const prior = self.typing_context;
        self.typing_context = null;
        const doc = input.doc;
        const index = doc.offsetToLineCol(edit.start).line;
        if (doc.offsetToLineCol(edit.end).line != index or std.mem.findAny(u8, edit.text, "\n\r") != null) return;
        const start = doc.getLineStart(index);
        var base: ?u64 = null;
        var top = index == 0;
        var isolated = false;
        var code = false;
        var heading_level: u8 = 0;
        var fence_candidate = false;
        const previous_line = prior != null and prior.?.revision == edit.revision and prior.?.start == start and prior.?.index == index;
        if (previous_line) fence_candidate = prior.?.fence_candidate;
        if (self.syntax_cache.get(edit.revision)) |tree| {
            base = edit.revision;
            if (index < tree.lines.len) {
                const row = tree.lines[index];
                if (row.block) |slot| {
                    const block = tree.nodes[slot];
                    code = row.role == .fence_body or block.kind == .indented_code;
                    if (block.kind == .heading) heading_level = block.heading_level;
                }
                if (row.role == .normal and row.raw.start == start) if (row.block) |slot| {
                    const block = tree.nodes[slot];
                    const top_text = block.parent == 0 and (block.kind == .heading or block.kind == .paragraph);
                    top = top or top_text;
                    isolated = top_text and block.range.start >= row.raw.start and block.range.end <= row.raw.end;
                };
                if (row.role == .blank and row.block == null and rootBlank(tree, index)) {
                    top = true;
                    isolated = blankNeighbors(input, index);
                }
                fence_candidate = fence_candidate or (top and (row.role == .normal or row.role == .blank) and assets.Fence.opening(input.getText()[start..doc.getLineEnd(index)]) == null);
            }
        } else if (prior) |proof| {
            if (proof.revision == edit.revision and proof.start == start and proof.index == index) {
                base = proof.base_revision;
                top = proof.top;
                isolated = proof.isolated;
                code = proof.code;
                heading_level = proof.heading_level;
                fence_candidate = proof.fence_candidate;
            }
        }
        self.typing_context = .{ .revision = edit.revision +% 1, .base_revision = base, .index = index, .start = start, .top = top, .isolated = isolated, .code = code, .heading_level = heading_level, .fence_candidate = fence_candidate };
    }

    fn rootBlank(tree: *const markdown_document.Parsed, index: usize) bool {
        // Blank rows can also occur inside quotes, lists, HTML or code.
        // Require a nearby, closed root-level text block; never infer root
        // ownership from whitespace alone.
        var previous = index;
        const stop = index -| 8;
        while (previous > stop) {
            previous -= 1;
            const row = tree.lines[previous];
            if (row.role == .blank and row.block == null) continue;
            if (row.role != .normal) return false;
            const owner = tree.nodes[row.block orelse return false];
            return owner.parent == 0 and (owner.kind == .heading or owner.kind == .paragraph) and
                owner.range.end <= tree.lines[index].raw.start;
        }
        return previous == 0;
    }

    fn clearTypingLine(self: *View) void {
        if (self.typing_line) |*line| line.parsed.deinit();
        self.typing_line = null;
    }

    fn boundaryIsBlank(input: *NativeTextarea, index: usize) bool {
        const len = input.doc.getLineLength(index);
        return len == 0 or (len == 1 and input.doc.getByteAt(input.doc.getLineStart(index)) == '\r');
    }

    fn boundedTypingTree(self: *View, raw: []const u8, revision: u64, index: usize) ?*const markdown_document.Parsed {
        if (raw.len == 0 or raw.len > 1024 or std.mem.findAny(u8, raw, "[]$|<>") != null) return null;
        if (self.typing_line == null or self.typing_line.?.revision != revision or self.typing_line.?.index != index) {
            self.clearTypingLine();
            const parsed = markdown_document.parse(self.cx.allocator, raw, .{
                .max_bytes = 1024,
                .max_lines = 2,
                .max_nodes = 256,
                .max_depth = 16,
                .max_scan_steps = 16 * 1024,
            }) catch return null;
            self.typing_line = .{ .revision = revision, .index = index, .parsed = parsed };
        }
        return &self.typing_line.?.parsed;
    }

    fn blankNeighbors(native: *NativeTextarea, index: usize) bool {
        return (index == 0 or boundaryIsBlank(native, index - 1)) and
            (index + 1 >= native.doc.lineCount() or boundaryIsBlank(native, index + 1));
    }

    fn projectedCaret(offset: ?usize, start: usize, len: usize, target: usize) ?usize {
        const n = offset orelse return null;
        // Keep which side an external selection endpoint lies on, without
        // attaching it to the first or last syntax byte on this row.
        if (n < start) return target -| 1;
        if (n - start > len) return target + len + 1;
        return target + (n - start);
    }

    // If all edit transactions since the published tree touched exactly one
    // physical line, other lines' bytes and indices are unchanged. Anything
    // before that line also has unchanged opening context. Anything after it
    // needs proof that the edited block neither acquired nor lost an open
    // container. Only line-local marks can use this path. Never reuse an old
    // span for the edited bytes or a globally resolved reference.
    fn projectUnchangedLine(self: *View, a: std.mem.Allocator, line: NativeTextarea.Projection.Line, native: *NativeTextarea) !?rich_projection.LiveLine {
        const proof = self.typing_context orelse return null;
        if (proof.revision != line.revision or proof.index == line.index or line.raw.len > 4096 or
            std.mem.findAny(u8, line.raw, "[]$|<>") != null) return null;
        const tree = self.syntax_cache.get(proof.base_revision orelse return null) orelse return null;
        if (line.index >= tree.lines.len) return null;
        const row = tree.lines[line.index];
        if (row.role != .normal) return null;
        const block = tree.nodes[row.block orelse return null];
        if (block.parent != 0 or block.range.start < row.raw.start or block.range.end > row.raw.end) return null;
        switch (block.kind) {
            .heading => if (block.syntax.opening == null) return null,
            .paragraph => if (!blankNeighbors(native, line.index)) return null,
            else => return null,
        }
        if (line.index > proof.index) {
            if (!proof.isolated) return null;
            const end = native.doc.getLineEnd(proof.index);
            const edited = native.getText()[proof.start..end];
            const current = self.boundedTypingTree(edited, line.revision, proof.index) orelse return null;
            const now = current.nodes[current.nodes[0].first_child orelse return null];
            switch (now.kind) {
                .heading => if (now.syntax.opening == null) return null,
                .paragraph => if (!blankNeighbors(native, proof.index)) return null,
                else => return null,
            }
        }
        return rich_projection.projectParsedLine(a, tree, line.index, row.raw.start, line.raw, line.options, .{
            .caret = projectedCaret(line.caret, line.start, line.raw.len, row.raw.start),
            .anchor = projectedCaret(line.anchor, line.start, line.raw.len, row.raw.start),
        });
    }

    fn projectTypingLine(self: *View, a: std.mem.Allocator, line: NativeTextarea.Projection.Line) !?rich_projection.LiveLine {
        if (self.source_mode or self.syntax_cache.fallback_revision == line.revision or line.raw.len == 0) return null;
        const native = (self.input orelse return null).state;
        if (native.doc.revision != line.revision) return null;
        if (self.typing_context) |proof| if (proof.revision == line.revision and proof.index == line.index and proof.code) {
            return try rich_projection.build(a, line.raw, line.options, .{ .size = line.options.code_font_size }, &.{.{ .range = .{ .start = 0, .end = line.raw.len }, .kind = .code_body }}, &.{});
        };
        if (self.typing_context) |proof| if (proof.revision == line.revision and proof.index != line.index) {
            return self.projectUnchangedLine(a, line, native);
        };
        const caret = line.caret orelse return null;
        if (caret < line.start or caret - line.start > line.raw.len) return null;
        if (line.anchor) |anchor| if (anchor < line.start or anchor - line.start > line.raw.len) return null;
        if (line.index != 0) {
            const proof = self.typing_context orelse return null;
            if (!proof.top or proof.revision != line.revision or line.index != proof.index or line.start != proof.start) return null;
        }
        // References, images, math and table ownership may depend on material
        // elsewhere. A simple ATX heading is self-delimiting; standalone
        // paragraph/list markup also needs blank physical boundaries.
        if (line.raw[0] != '#' and !blankNeighbors(native, line.index)) return null;
        const tree = self.boundedTypingTree(line.raw, line.revision, line.index) orelse return null;
        const block = tree.nodes[tree.nodes[0].first_child orelse return null];
        switch (block.kind) {
            .heading => if (block.syntax.opening == null) return null,
            .paragraph, .bullet_list, .ordered_list => {
                if (!blankNeighbors(native, line.index)) return null;
            },
            else => return null,
        }
        return rich_projection.projectParsedLine(a, tree, 0, 0, line.raw, line.options, .{
            .caret = caret - line.start,
            .anchor = if (line.anchor) |anchor| anchor - line.start else null,
        });
    }

    const FenceLines = struct {
        tree: *const markdown_document.Parsed,
        source: []const u8,
        block: usize,

        fn lineAt(self: FenceLines, index: usize) ?[]const u8 {
            if (index >= self.tree.lines.len) return null;
            const descriptor = self.tree.lines[index];
            if (descriptor.role != .fence_body or descriptor.block != self.block or descriptor.visible.end > self.source.len) return null;
            return descriptor.visible.text(self.source);
        }
    };

    fn inkPalette(self: *View, background: ui.Color, foreground: ui.Color) code_highlight.Palette {
        const surface = S.theme.current().app;
        const alpha: f32 = @as(f32, @floatFromInt(background.a)) / 255;
        const bg = packedRgb(ui.Color.lerp(surface.withAlpha(255), background.withAlpha(255), alpha));
        const fg = packedRgb(foreground);
        if (self.code_palette) |cached| if (cached.bg == bg and cached.fg == fg) return cached.ink;
        const result = code_highlight.palette(bg, fg);
        self.code_palette = .{ .bg = bg, .fg = fg, .ink = result };
        return result;
    }

    fn packedRgb(color: ui.Color) u24 {
        return (@as(u24, color.r) << 16) | (@as(u24, color.g) << 8) | @as(u24, color.b);
    }

    fn projectCodeInk(self: *View, a: std.mem.Allocator, tree: *const markdown_document.Parsed, line: NativeTextarea.Projection.Line, origin: usize, projection: *rich_projection.LiveLine, background: ui.Color) !void {
        if (self.source_mode or line.index >= tree.lines.len) return;
        const descriptor = tree.lines[line.index];
        if (descriptor.role != .fence_body or descriptor.visible.start < origin or descriptor.visible.len() > code_highlight.max_line_bytes) return;
        const block = descriptor.block orelse return;
        if (tree.nodes[block].kind != .fenced_code) return;
        const label = tree.nodes[block].info orelse return;
        const state = (self.input orelse return).state;
        // Wrap has lazy estimates for distant lines. Their monochrome metrics
        // are the same and need no lex/ink work; only viewport/overscan paints.
        const viewport = state.visibleSourceOffsets();
        if (descriptor.content.start > viewport.end or descriptor.content.end < viewport.start) return;
        const source = state.getText();
        if (label.end > source.len or descriptor.visible.end > source.len) return;
        const language = code_highlight.languageOf(label.text(source)) orelse return;
        const opening = tree.lineAt(tree.nodes[block].range.start) orelse return;
        const fence = tree.nodes[block].range.start;
        const before = self.code_context.beforeLine(line.revision, fence, language, opening + 1, line.index, FenceLines{ .tree = tree, .source = source, .block = block }, FenceLines.lineAt) orelse return;
        var slots: [code_highlight.max_line_tokens]code_highlight.Token = undefined;
        const result = code_highlight.scan(descriptor.visible.text(source), language, before, &slots) catch return;
        self.code_context.advance(line.revision, fence, language, line.index, result.next);
        try rich_projection.inkCode(a, projection, descriptor.visible.start - origin, slots[0..result.count], self.inkPalette(background, line.options.code_color));
    }

    fn projectNoteRow(raw: *anyopaque, a: std.mem.Allocator, line: NativeTextarea.Projection.Line, width: f32) anyerror!?NativeTextarea.Projection.Row {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.source_mode or width <= 0) return null;
        const tree = self.syntax_cache.get(line.revision) orelse return self.projectPendingCodeRow(a, line, width);
        if (self.isMermaidLine(tree, line.index)) return null;
        const row = rich_projection.tableRow(tree, line.index) orelse return self.projectCodeRow(a, tree, line, width);
        const input = self.input orelse return null;
        const source = input.state.getText();
        const preferred = self.measureTableColumns(tree, row.table, line, source) orelse return null;
        if (preferred.count == 0) return null;
        const plan = try rich_projection.layoutColumnsWithFloors(a, width, preferred.preferred[0..preferred.count], preferred.floors[0..preferred.count]);
        const cells = try a.alloc(NativeTextarea.Projection.Cell, preferred.count);
        var it = row.cells(tree);
        for (cells, plan, 0..) |*cell, column, col_idx| {
            const node = it.next() orelse return null;
            if (node.content.start < line.start or node.content.end > line.start + line.raw.len) return null;
            const content = node.content.text(source);
            const display = try rich_projection.projectTableCell(a, tree, line.index, node, content, line.options, .{ .reading_mode = self.reading_mode, .caret = line.caret, .anchor = line.anchor });
            const inner = column.width - 2 * rich_projection.cell_padding_x;
            cell.* = .{
                .start = node.content.start,
                .end = node.content.end,
                .left = column.left + rich_projection.cell_padding_x,
                .width = inner,
                .display = display,
                .background = if (node.header) S.tableHeaderBg() else null,
                .border_right = if (col_idx + 1 < cells.len) S.tableBorderColor() else null,
                .alignment = switch (node.alignment) {
                    .left, .none => .left,
                    .center => .center,
                    .right => .right,
                },
            };
        }
        return .{ .cells = cells, .group = tree.nodes[row.table].range.start };
    }

    fn projectPendingCodeRow(self: *View, a: std.mem.Allocator, line: NativeTextarea.Projection.Line, width: f32) !?NativeTextarea.Projection.Row {
        const mapped = self.presentedLine(line.revision, line.index) orelse return null;
        const descriptor = mapped.tree.lines[mapped.index];
        const block = mapped.tree.nodes[descriptor.block orelse return null];
        if ((mapped.edited and !mapped.code) or (descriptor.role != .fence_body and block.kind != .indented_code)) return null;
        const input = (self.input orelse return null).state;
        const opening = self.presentedSourceLine(mapped.tree.lineAt(block.range.start) orelse return null) orelse return null;
        const group = input.doc.getLineStart(opening);
        if (self.wrap_code and std.mem.indexOfScalar(usize, self.unwrapped_codes.items, group) == null) return null;
        const prefix = descriptor.visible.start - descriptor.raw.start;
        const suffix = descriptor.content.end - descriptor.visible.end + @as(usize, if (line.raw.len > 0 and line.raw[line.raw.len - 1] == '\r') 1 else 0);
        if (prefix + suffix > line.raw.len) return null;
        const text = line.raw[prefix .. line.raw.len - suffix];
        var display = try rich_projection.build(a, text, line.options, .{ .size = line.options.code_font_size }, &.{.{ .range = .{ .start = 0, .end = text.len }, .kind = .code_body }}, &.{});
        errdefer rich_projection.deinit(display, a);
        try self.projectPendingCodeInk(a, line, mapped, line.start + prefix, &display);
        const shaped = self.cx.text.visualLine(.{ .text = text, .font_family = "system", .font_size = line.options.code_font_size, .font_weight = 400, .use_monospace = true }) catch null;
        const measured = if (shaped) |item| item.width else @as(f32, @floatFromInt(text.len)) * line.options.code_font_size * 0.75;
        const cells = try a.alloc(NativeTextarea.Projection.Cell, 1);
        cells[0] = .{ .start = line.start + prefix, .end = line.start + line.raw.len - suffix, .left = 14, .width = @max(width - 28, measured + 8), .display = display, .background = S.theme.current().well };
        return .{ .cells = cells, .group = group };
    }

    fn projectCodeRow(self: *View, a: std.mem.Allocator, tree: *const markdown_document.Parsed, line: NativeTextarea.Projection.Line, width: f32) !?NativeTextarea.Projection.Row {
        if (line.index >= tree.lines.len) return null;
        const desc = tree.lines[line.index];
        const block = desc.block orelse return null;
        if (self.wrap_code and std.mem.indexOfScalar(usize, self.unwrapped_codes.items, tree.nodes[block].range.start) == null) return null;
        if (desc.role != .fence_body and tree.nodes[block].kind != .indented_code) return null;
        const range = desc.visible;
        if (range.start < line.start or range.end > line.start + line.raw.len) return null;
        const text = line.raw[range.start - line.start .. range.end - line.start];
        var display = try rich_projection.build(a, text, line.options, .{ .size = line.options.code_font_size }, &.{.{
            .range = .{ .start = 0, .end = text.len },
            .kind = .code_body,
        }}, &.{});
        errdefer rich_projection.deinit(display, a);
        try self.projectCodeInk(a, tree, line, range.start, &display, line.options.live_code_block_bg orelse S.theme.current().surface_1);
        const shaped = self.cx.text.visualLine(.{ .text = text, .font_family = "system", .font_size = line.options.code_font_size, .font_weight = 400, .use_monospace = true }) catch null;
        const measured = if (shaped) |item| item.width else @as(f32, @floatFromInt(text.len)) * line.options.code_font_size * 0.75;
        const cells = try a.alloc(NativeTextarea.Projection.Cell, 1);
        cells[0] = .{
            .start = range.start,
            .end = range.end,
            .left = 14,
            .width = @max(@max(width - 28, 16), measured + 8),
            .display = display,
            .background = S.theme.current().well,
        };
        return .{ .cells = cells, .group = tree.nodes[block].range.start };
    }

    fn hitPaintedRange(input: ui.widgets.input.TextareaResult, start: usize, end: usize, x: f32, y: f32) bool {
        const semantics = input.input.behavior.interaction.a11y orelse return false;
        const editable = semantics.editable_text orelse return false;
        const locate = editable.frame_for_range orelse return false;
        var rect: ui.types.A11yRect = undefined;
        if (!locate(editable.context, @intCast(start), @intCast(end), &rect)) return false;
        return x >= rect.x and x < rect.x + rect.width and y >= rect.y and y < rect.y + rect.height;
    }

    fn paintedImageAt(self: *View, input: *NativeTextarea, x: f32, y: f32) ?u32 {
        if (self.images.items.len == 0) return null;
        const list = input.vl_state orelse return null;
        if (!list.container_node.globalRect().contains(x, y)) return null;
        for (list.pool_nodes) |row| {
            if (!row.isDisplayedInTree()) continue;
            for (row.children.items) |node| {
                const painted = node.getImage() orelse continue;
                if (node.globalRect().contains(x, y)) return painted.texture_id;
            }
        }
        return null;
    }

    fn canvasHit(self: *View, input: ui.widgets.input.TextareaResult, x: f32, y: f32, command: bool) ?CanvasHit {
        if (self.paintedImageAt(input.state, x, y)) |id| return .{ .image = id };
        const tree = self.syntax_cache.get(input.state.doc.revision) orelse return null;
        const offset = canvasOffsetAt(input.state, x, y);
        const allow_plain_link = command or self.reading_mode or input.state.read_only;
        return switch (rich_projection.hitAt(tree, input.state.getText(), offset) orelse return null) {
            .task => |task| if (!input.state.read_only and !command and hitPaintedRange(input, task.glyph_source.start, task.glyph_source.end, x, y)) .{ .task = task } else null,
            .link => |link| if (allow_plain_link and link.label != null and hitPaintedRange(input, link.label.?.start, link.label.?.end, x, y)) .{ .link = link } else null,
        };
    }

    fn wrapPairForInput(ch: u8) ?struct { open: []const u8, close: []const u8 } {
        return switch (ch) {
            '*' => .{ .open = "*", .close = "*" },
            '_' => .{ .open = "_", .close = "_" },
            '`' => .{ .open = "`", .close = "`" },
            '~' => .{ .open = "~", .close = "~" },
            '(' => .{ .open = "(", .close = ")" },
            '[' => .{ .open = "[", .close = "]" },
            '"' => .{ .open = "\"", .close = "\"" },
            else => null,
        };
    }

    fn noteCanvasEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw.?));
        const input = self.input orelse return .ignored;
        switch (event) {
            .key_down => |key| {
                if (self.slash_palette) |palette| {
                    if (palette.open and palette.match_count > 0 and !key.modifiers.super and !key.modifiers.ctrl and !key.modifiers.alt) {
                        switch (key.key) {
                            .up => {
                                palette.selected = if (palette.selected == 0) palette.match_count - 1 else palette.selected - 1;
                                self.paintSlashPaletteSelection();
                                return .stop;
                            },
                            .down => {
                                palette.selected = (palette.selected + 1) % palette.match_count;
                                self.paintSlashPaletteSelection();
                                return .stop;
                            },
                            .@"return", .tab => if (!key.modifiers.shift) {
                                const spec_index = palette.matches[palette.selected];
                                self.enqueue(.{ .slash_insert = slash_specs[spec_index].kind });
                                return .stop;
                            },
                            .escape => {
                                palette.dismissed_revision = input.state.doc.revision;
                                palette.dismissed_start = palette.query_start;
                                palette.open = false;
                                palette.root.setDisplay(.none);
                                return .stop;
                            },
                            else => {},
                        }
                    }
                }
                return .ignored;
            },
            .text_input => |text_ev| {
                if (self.source_mode or self.reading_mode or !self.acceptsNewEdits() or input.state.read_only or input.state.imeIsComposing()) return .ignored;
                if (text_ev.text.len == 1) {
                    if (input.state.cursor.selection()) |sel| if (sel.start < sel.end) {
                        if (wrapPairForInput(text_ev.text[0])) |pair| {
                            const source = input.state.getText();
                            if (sel.end <= source.len) {
                                const wrapped = std.mem.concat(self.cx.allocator, u8, &.{ pair.open, source[sel.start..sel.end], pair.close }) catch return .ignored;
                                defer self.cx.allocator.free(wrapped);
                                input.state.replaceRangeWithSelection(sel.start, sel.end, wrapped, .{
                                    .anchor = sel.start + pair.open.len,
                                    .head = sel.end + pair.open.len,
                                }) catch return .ignored;
                                return .stop;
                            }
                        }
                    };
                }
                return .ignored;
            },
            .mouse_down, .mouse_up => {},
            else => return .ignored,
        }
        if (event == .mouse_down) self.canvas_press = null;
        const mouse = if (event == .mouse_down) event.mouse_down else event.mouse_up;
        if (mouse.button != .left) return .ignored;
        if (self.source_mode or !self.acceptsNewEdits() or input.state.imeIsComposing()) return .ignored;
        if (event == .mouse_down) {
            // Determine the target before the Textarea moves the caret. Active
            // syntax could otherwise replace this exact glyph between down/up.
            if (mouse.modifiers.shift or mouse.modifiers.alt or mouse.modifiers.ctrl) return .ignored;
            const hit = self.canvasHit(input, mouse.x, mouse.y, mouse.modifiers.super) orelse return .ignored;
            self.canvas_press = .{ .input_id = input.input.id, .revision = input.state.doc.revision, .hit = hit, .x = mouse.x, .y = mouse.y };
            return .stop;
        }
        const pressed = self.canvas_press orelse return .ignored;
        self.canvas_press = null;
        if (pressed.input_id != input.input.id or pressed.revision != input.state.doc.revision or
            @abs(mouse.x - pressed.x) > 4 or @abs(mouse.y - pressed.y) > 4) return .stop;
        const released = self.canvasHit(input, mouse.x, mouse.y, mouse.modifiers.super) orelse return .stop;
        if (!std.meta.eql(released, pressed.hit)) return .stop;
        switch (released) {
            .task => |task| {
                const lease = self.lease orelse return .stop;
                self.enqueue(.{ .toggle_task_marker = .{ .lease = lease, .revision = pressed.revision, .byte = task.marker.start, .marker_len = task.marker.len(), .checked = task.checked } });
            },
            .link => |link| {
                const url = (link.externalUrl(self.cx.allocator, input.state.getText()) catch null) orelse return .stop;
                defer self.cx.allocator.free(url);
                self.openLink(url);
            },
            .image => |texture| for (self.images.items) |image| {
                if (image.texture == texture) {
                    showImage(self, image);
                    break;
                }
            },
        }
        return .stop;
    }

    fn measureTableColumns(self: *View, tree: *const markdown_document.Parsed, table: usize, line: NativeTextarea.Projection.Line, source: []const u8) ?*const TableMeasurements {
        for (&self.table_measurements) |*slot| if (slot.*) |*last| {
            if (last.table == table and last.revision == line.revision and last.font_size == line.options.base_font_size and last.theme == self.cx.theme_version) {
                return last;
            }
        };
        var measured: TableMeasurements = .{ .table = table, .revision = line.revision, .theme = self.cx.theme_version, .font_size = line.options.base_font_size };
        const state = (self.input orelse return null).state;
        const presentation = if (state.markdown) |*value| value else return null;
        var scratch = std.heap.ArenaAllocator.init(self.cx.allocator);
        defer scratch.deinit();
        // Cache intrinsic width, not viewport cuts. A resize recomputes
        // only the column budget; exposing Markdown at the cursor may
        // reflow the active cell but never moves adjacent columns.
        var next = tree.nodes[table].first_child;
        while (next) |id| {
            const row = tree.nodes[id];
            const index = tree.lineAt(row.range.start) orelse return null;
            var cells = rich_projection.CellIterator{ .parsed = tree, .next_id = row.first_child };
            var col: usize = 0;
            while (cells.next()) |cell| : (col += 1) {
                if (col == measured.preferred.len or cell.content.end > source.len) return null;
                if (col == measured.count) {
                    measured.preferred[col] = 0;
                    measured.count += 1;
                }
                if (cell.content.len() == 0) continue;
                _ = scratch.reset(.retain_capacity);
                const display = rich_projection.projectTableCell(scratch.allocator(), tree, index, cell, cell.content.text(source), line.options, .{ .reading_mode = true }) catch return null;
                const native: NativeTextarea.Projection.Cell = .{
                    .start = cell.content.start,
                    .end = cell.content.end,
                    .left = 0,
                    .width = 0,
                    .display = display,
                };
                const width = presentation.textWidth(state.doc, native);
                if (width > rich_projection.min_column_width - 2 * rich_projection.cell_padding_x)
                    measured.floors[col] = @ceil(presentation.cellMinimum(state.doc, native, measured.floors[col]));
                measured.preferred[col] = @max(measured.preferred[col], @ceil(width));
            }
            next = row.next_sibling;
        }
        const slot = &self.table_measurements[self.next_table_measurement];
        self.next_table_measurement = (self.next_table_measurement + 1) % self.table_measurements.len;
        slot.* = measured;
        return &slot.*.?;
    }

    fn projectNativeBlocks(raw: *anyopaque, revision: u64) []const NativeTextarea.Projection.Block {
        const self: *View = @ptrCast(@alignCast(raw));
        const cache = &self.native_blocks;
        if (!self.active or self.source_mode or self.search_open or cache.revision != revision) return &.{};
        return cache.blocks[0..cache.count];
    }

    fn refreshNativeBlocks(self: *View, native: *NativeTextarea) bool {
        const math_changed = self.refreshMath(native);
        const mermaid_changed = self.refreshMermaid(native);
        if (!math_changed and !mermaid_changed and self.native_blocks.revision == native.doc.revision) return false;
        const result = &self.native_blocks;
        result.revision = native.doc.revision;
        result.count = 0;
        const equations = self.math_preview.prepared[0..self.math_preview.prepared_count];
        const diagrams = self.mermaid_preview.prepared[0..self.mermaid_preview.prepared_count];
        var eq: usize = 0;
        var dg: usize = 0;
        while (eq < equations.len or dg < diagrams.len) : (result.count += 1) {
            if (dg == diagrams.len or (eq < equations.len and equations[eq].first_line < diagrams[dg].first_line)) {
                result.blocks[result.count] = equations[eq];
                eq += 1;
            } else {
                result.blocks[result.count] = diagrams[dg];
                dg += 1;
            }
        }
        return math_changed or mermaid_changed;
    }

    fn isMermaidFence(node: markdown_document.Node, source: []const u8) bool {
        if (node.kind != .fenced_code) return false;
        const info = node.info orelse return false;
        return info.end <= source.len and std.ascii.eqlIgnoreCase(info.text(source), "mermaid");
    }

    fn isMermaidLine(self: *View, tree: *const markdown_document.Parsed, index: usize) bool {
        if (index >= tree.lines.len) return false;
        const block = tree.lines[index].block orelse return false;
        if (tree.nodes[block].kind != .fenced_code) return false;
        const native = (self.input orelse return false).state;
        return isMermaidFence(tree.nodes[block], native.getText());
    }

    const MermaidFence = struct { first: usize, last: usize, body: markdown_document.Range };

    fn mermaidFence(tree: *const markdown_document.Parsed, id: usize, source: []const u8) ?MermaidFence {
        const node = tree.nodes[id];
        if (!isMermaidFence(node, source) or tree.nodes[node.parent orelse return null].kind != .document) return null;
        const opening = node.syntax.opening orelse return null;
        const closing = node.syntax.closing orelse return null;
        const first = tree.lineAt(opening.start) orelse return null;
        const last = tree.lineAt(closing.start) orelse return null;
        if (first + 1 >= last or last - first >= 128) return null;
        if (tree.lines[first].role != .fence_open or tree.lines[last].role != .fence_close or tree.lines[last].block != id) return null;
        const body: markdown_document.Range = .{ .start = tree.lines[first + 1].raw.start, .end = tree.lines[last].raw.start };
        if (body.start >= body.end or body.end > source.len) return null;
        return .{ .first = first, .last = last, .body = body };
    }

    fn diagramFont(raw: *anyopaque, label: []const u8, px: f32) ?*anyopaque {
        const self: *View = @ptrCast(@alignCast(raw));
        return self.cx.text.borrowCoreTextProjectionFont(.{ .text = label, .font_family = "system", .font_size = px, .font_weight = 400 });
    }

    fn refreshMermaid(self: *View, native: *NativeTextarea) bool {
        const cache = &self.mermaid_preview;
        const width = native.wrap_map.wrap_width;
        if (!self.active or self.source_mode or self.search_open or width <= 16 or !std.math.isFinite(width)) {
            if (!cache.clear(self.cx.allocator)) return false;
            native.invalidateProjection();
            return true;
        }
        const key: MermaidPreview.Key = .{ .revision = native.doc.revision, .width = width, .font_px = self.markdownOptions().base_font_size * 0.92, .theme = self.cx.theme_version };
        var changed = false;
        if (!std.meta.eql(cache.key, @as(?MermaidPreview.Key, key))) {
            changed = cache.clear(self.cx.allocator);
            if (changed) native.invalidateProjection();
            cache.key = key;
        }
        if (cache.attempted_count == MermaidPreview.capacity or !self.cx.text.hasCoreTextProjectionFont()) return changed;
        const tree = self.syntax_cache.get(key.revision) orelse return changed;
        const viewport = native.visibleSourceOffsets();
        var line = tree.lineAt(viewport.start) orelse return changed;
        const last = @min(tree.lineAt(viewport.end) orelse return changed, line +| 2048);
        const source = native.getText();
        var allowance: usize = 1;
        // The list reports viewport plus overscan. Skip whole Diagram spans
        // and do at most one bounded parse/shape/routing operation this frame.
        while (line <= last) {
            const id = tree.lines[line].block orelse {
                line += 1;
                continue;
            };
            line += 1;
            const candidate = mermaidFence(tree, id, source) orelse continue;
            line = candidate.last + 1;
            if (std.mem.indexOfScalar(usize, cache.attempted[0..cache.attempted_count], id) != null) continue;
            if (cache.attempted_count == MermaidPreview.capacity) break;
            if (allowance == 0) {
                // Only finite pending work requests a next frame. Known
                // fallbacks or a stable mounted diagram do not wake the App.
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                break;
            }
            allowance -= 1;
            cache.attempted[cache.attempted_count] = id;
            cache.attempted_count += 1;
            const diagram = mermaid_native.prepare(self.cx.allocator, candidate.body.text(source), key.font_px, width - 16, .{
                .context = self,
                .resolve = diagramFont,
            }) catch continue;
            defer diagram.deinit(self.cx.allocator);
            const commands = nativePathCommands(self.cx.allocator, diagram.commands) catch continue;
            insertNativeBlock(&cache.prepared, &cache.prepared_count, .{
                .first_line = candidate.first,
                .end_line = candidate.last + 1,
                .start = native.doc.getLineStart(candidate.first),
                .end = native.doc.getLineEnd(candidate.last),
                .edit_at = candidate.body.start,
                .width = diagram.width,
                .height = diagram.height,
                .commands = commands,
            });
            native.invalidateProjectionRange(candidate.first, candidate.last + 1);
            changed = true;
        }
        return changed;
    }

    fn insertNativeBlock(order: []NativeTextarea.Projection.Block, count: *usize, block: NativeTextarea.Projection.Block) void {
        var slot = count.*;
        while (slot > 0 and order[slot - 1].first_line > block.first_line) : (slot -= 1) order[slot] = order[slot - 1];
        order[slot] = block;
        count.* += 1;
    }

    fn refreshMath(self: *View, native: *NativeTextarea) bool {
        const cache = &self.math_preview;
        const font_px = self.markdownOptions().base_font_size * 1.12;
        var changed = false;
        if (!self.active or self.source_mode or self.search_open or cache.revision != native.doc.revision or cache.font_px != font_px) {
            changed = cache.clear(self.cx.allocator);
            if (changed) native.invalidateProjection();
            if (!self.active or self.source_mode or self.search_open) return changed;
            cache.revision = native.doc.revision;
            cache.font_px = font_px;
        }
        if (cache.attempted_count == MathPreview.capacity) return changed;
        const tree = self.syntax_cache.get(native.doc.revision) orelse return changed;
        const viewport = native.visibleSourceOffsets();
        var budget: usize = 2;
        for (tree.formulas) |formula| {
            switch (formula.form) {
                .inline_dollar, .inline_latex => continue,
                else => {},
            }
            const node = tree.nodes[formula.node];
            // A closing delimiter inside a quote/list keeps its current
            // Markdown gutter/number until the nested block host can preserve
            // those decorations independently of the formula path.
            if (tree.nodes[node.parent orelse continue].kind != .document or
                node.range.start > viewport.end or node.range.end < viewport.start or node.range.end == 0)
                continue;
            if (std.mem.indexOfScalar(usize, cache.attempted[0..cache.attempted_count], formula.node) != null) continue;
            const first = tree.lineAt(node.range.start) orelse continue;
            const last = tree.lineAt(node.range.end - 1) orelse continue;
            if (first > last or last - first >= 128) continue;
            if (budget == 0) {
                // Bound CoreText work per frame even on a document consisting
                // entirely of formulas. Old visible rows retain their layout.
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                break;
            }
            if (cache.attempted_count == MathPreview.capacity) break;
            budget -= 1;
            cache.attempted[cache.attempted_count] = formula.node;
            cache.attempted_count += 1;
            const shape = self.prepareMath(formula, font_px) catch continue;
            const begin_byte = native.doc.getLineStart(first);
            const end_byte = native.doc.getLineEnd(last);
            const edit_at = formula.sourceBoundary(0, false) orelse begin_byte;
            insertNativeBlock(&cache.prepared, &cache.prepared_count, .{
                .first_line = first,
                .end_line = last + 1,
                .start = begin_byte,
                .end = end_byte,
                .edit_at = edit_at,
                .width = shape.width,
                .height = shape.height,
                .commands = shape.commands,
            });
            native.invalidateProjectionRange(first, last + 1);
            changed = true;
        }
        return changed;
    }

    fn projectInlineMath(raw: *anyopaque, revision: u64, width: f32) []const NativeTextarea.Projection.Inline {
        const self: *View = @ptrCast(@alignCast(raw));
        const cache = &self.inline_math;
        const key = cache.key orelse return &.{};
        if (!self.active or self.search_open or self.source_mode or key.revision != revision or key.width != width) return &.{};
        return cache.items[0..cache.count];
    }

    fn refreshInlineMath(self: *View, native: *NativeTextarea) bool {
        const cache = &self.inline_math;
        if (!self.active or self.source_mode or self.search_open or native.input_inner_w <= 0) {
            if (cache.clear(self.cx.allocator)) native.invalidateProjection();
            return false;
        }
        const key: InlineMathPreview.Key = .{
            .revision = native.doc.revision,
            .width = native.wrap_map.wrap_width,
            .size = self.markdownOptions().base_font_size,
            .theme = self.cx.theme_version,
        };
        if (!std.meta.eql(cache.key, @as(?InlineMathPreview.Key, key))) {
            if (cache.clear(self.cx.allocator)) native.invalidateProjection();
            cache.key = key;
        }
        if (cache.attempted_count == InlineMathPreview.capacity) return false;
        if (!self.cx.text.hasCoreTextProjectionFont()) return false;
        const tree = self.syntax_cache.get(native.doc.revision) orelse return false;
        const viewport = native.visibleSourceOffsets();
        const first = tree.lineAt(viewport.start) orelse return false;
        const last = tree.lineAt(viewport.end) orelse return false;
        if (first > last) return false;
        var budget: usize = 2;
        var changed = false;
        for (first..last + 1) |line| {
            if (cache.attempted_count == InlineMathPreview.capacity) break;
            var options = tree.inlinesForLine(line);
            var contains_math = false;
            while (options.next()) |id| if (tree.nodes[id].kind == .math_inline) {
                contains_math = true;
                break;
            };
            if (!contains_math or std.mem.indexOfScalar(usize, cache.attempted[0..cache.attempted_count], line) != null) continue;
            if (budget == 0) {
                self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
                break;
            }
            budget -= 1;
            cache.attempted[cache.attempted_count] = line;
            cache.attempted_count += 1;
            const ready = self.prepareInlineMath(tree, native, line, key) catch continue;
            var index = cache.count;
            while (index > 0 and cache.items[index - 1].line > line) : (index -= 1) {
                cache.arenas[index] = cache.arenas[index - 1];
                cache.items[index] = cache.items[index - 1];
            }
            cache.items[index] = ready.value;
            cache.arenas[index] = ready.arena;
            cache.count += 1;
            native.invalidateProjectionRange(line, line + 1);
            changed = true;
        }
        return changed;
    }

    const InlinePrepared = struct { value: NativeTextarea.Projection.Inline, arena: *std.heap.ArenaAllocator };
    const InlineShape = NativeTextarea.Projection.InlineShape;

    fn prepareInlineMath(self: *View, tree: *const markdown_document.Parsed, native: *NativeTextarea, line: usize, key: InlineMathPreview.Key) !InlinePrepared {
        const desc = tree.lines[line];
        const paragraph = tree.nodes[desc.block orelse return error.UnsupportedInlineSource];
        if (paragraph.kind != .paragraph or tree.nodes[paragraph.parent orelse return error.UnsupportedInlineSource].kind != .document or
            desc.content.start != desc.visible.start or desc.content.end != desc.visible.end) return error.UnsupportedInlineSource;
        const start = native.doc.getLineStart(line);
        const end = native.doc.getLineEnd(line);
        const document = native.getText();
        const visible_end = desc.content.end;
        const trailing_cr = end > start and visible_end + 1 == end and end < document.len and
            document[end - 1] == '\r' and document[end] == '\n';
        if (start != desc.raw.start or visible_end < start or (visible_end != end and !trailing_cr) or end - start > 4096)
            return error.UnsupportedInlineSource;
        const raw = document[start..end];
        const shown = document[start..visible_end];

        const a = self.cx.allocator;
        const arena = try a.create(std.heap.ArenaAllocator);
        errdefer a.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const work = arena.allocator();
        var fragments: std.ArrayList(InlineGeometry.Fragment) = .empty;
        var shapes: std.ArrayList(InlineShape) = .empty;
        var ast_nodes = tree.inlinesForLine(line);
        var pos: usize = 0;
        var objects: usize = 0;
        while (ast_nodes.next()) |id| {
            const node = tree.nodes[id];
            switch (node.kind) {
                .text, .soft_break => continue,
                .math_inline => {},
                else => return error.UnsupportedInlineSource,
            }
            if (node.range.start < start or node.range.end > visible_end or node.range.start - start < pos) return error.UnsupportedInlineSource;
            const formula = tree.formulaAtNode(id) orelse return error.UnsupportedInlineSource;
            if (formula.parts.len != 1 or objects >= 8) return error.UnsupportedInlineSource;
            const at = node.range.start - start;
            try self.appendInlineText(work, &fragments, &shapes, shown, pos, at, key.size);
            const expr: math_expression.Parsed = .{ .allocator = work, .nodes = formula.math_nodes, .root = formula.math_root };
            var prepared = try math_native.Prepared.init(work, expr, formula.expression, .{
                .font_px = key.size,
                .style = .text,
                .max_width = 768,
                .max_height = 176,
                .max_primitives = 160,
            });
            defer prepared.deinit();
            const outline = try prepared.outline(work);
            defer outline.deinit();
            const finish = node.range.end - start;
            try fragments.append(work, .{
                .source = .{ .start = at, .end = finish },
                .paint_token = @intCast(shapes.items.len),
                .wrap_after = .preferred,
                .body = .{ .object = .{
                    .size = .{ .advance = outline.size.width, .ascent = outline.size.ascent, .descent = outline.size.descent },
                    .edit_at = (formula.sourceBoundary(0, false) orelse return error.UnsupportedInlineSource) - start,
                } },
            });
            try shapes.append(work, .{ .commands = try mathPathCommands(work, outline.ops) });
            objects += 1;
            pos = finish;
        }
        if (objects == 0) return error.UnsupportedInlineSource;
        try self.appendInlineText(work, &fragments, &shapes, shown, pos, shown.len, key.size);
        const plan = try InlineGeometry.build(work, .{ .revision = key.revision, .line_start = start }, raw, fragments.items, .{
            .width = key.width,
            .min_ascent = @max(key.size * 0.8, 1),
            .min_descent = @max(key.size * 0.2, 1),
            .leading = 2,
            .trailing_crlf_cr = trailing_cr,
        });
        return .{
            .arena = arena,
            .value = .{ .line = line, .plan = plan, .shapes = shapes.items },
        };
    }

    fn appendInlineText(
        self: *View,
        a: std.mem.Allocator,
        fragments: *std.ArrayList(InlineGeometry.Fragment),
        shapes: *std.ArrayList(InlineShape),
        raw: []const u8,
        start: usize,
        end: usize,
        size: f32,
    ) !void {
        var offset = start;
        while (offset < end) {
            if (fragments.items.len >= 64) return error.UnsupportedInlineSource;
            // Shape complete UTF-8 words with trailing spaces; breaks can use
            // only these already-shaped fragment seams. No substring of a
            // retained run is later painted with a different shaping context.
            var cut = offset;
            while (cut < end and raw[cut] != ' ') : (cut += 1) {}
            while (cut < end and raw[cut] == ' ') : (cut += 1) {}
            const part = raw[offset..cut];
            const ct = self.cx.text.borrowCoreTextProjectionFont(.{ .text = part, .font_family = "system", .font_size = size, .font_weight = 400 }) orelse
                return error.UnsupportedInlineSource;
            var prepared = try inline_text.PreparedLine.initWithWindowFont(a, part, size, ct);
            defer prepared.deinit();
            const overhang = prepared.metrics.overhang();
            // Ink from this run must not fall into its neighbour's formula
            // column. Until collision-reserved negative margins are covered,
            // leave such a whole physical line to the existing source path.
            if (overhang.before > 0.05 or overhang.after > 0.05) return error.UnsupportedInlineSource;
            const storage = try a.alloc(InlineGeometry.CaretStop, prepared.carets.len);
            const visual = try prepared.visualLine(storage);
            const outline = try prepared.outline(a);
            defer a.free(outline);
            const vector = try a.alloc(ui.path.PathCommand, outline.len);
            for (vector, outline) |*out, op| {
                out.* = switch (op) {
                    .move => |p| .{ .move_to = .{ .x = p.x, .y = p.y + visual.ascent } },
                    .line => |p| .{ .line_to = .{ .x = p.x, .y = p.y + visual.ascent } },
                    .quadratic => |q| .{ .quad_to = .{ .ctrl = .{ .x = q.control.x, .y = q.control.y + visual.ascent }, .end = .{ .x = q.end.x, .y = q.end.y + visual.ascent } } },
                    .cubic => |c| .{ .cubic_to = .{ .ctrl1 = .{ .x = c.first.x, .y = c.first.y + visual.ascent }, .ctrl2 = .{ .x = c.second.x, .y = c.second.y + visual.ascent }, .end = .{ .x = c.end.x, .y = c.end.y + visual.ascent } } },
                    .close => .close,
                };
            }
            try fragments.append(a, .{
                .source = .{ .start = offset, .end = cut },
                .paint_token = @intCast(shapes.items.len),
                .wrap_after = .preferred,
                .body = .{ .text = visual },
            });
            try shapes.append(a, .{ .commands = vector });
            offset = cut;
        }
    }

    const MathShape = struct { width: f32, height: f32, commands: []const ui.path.PathCommand };

    fn prepareMath(self: *View, formula: markdown_document.Formula, font_px: f32) !MathShape {
        const allocator = self.cx.allocator;
        const ast: math_expression.Parsed = .{ .allocator = allocator, .nodes = formula.math_nodes, .root = formula.math_root };
        var measured = try math_native.Prepared.init(allocator, ast, formula.expression, .{
            .font_px = font_px,
            .style = .display,
            .max_width = 1536,
            .max_height = 370,
            .max_primitives = 320,
        });
        defer measured.deinit();
        const outline = try measured.outline(allocator);
        defer outline.deinit();
        return .{ .width = outline.size.width, .height = outline.size.height(), .commands = try mathPathCommands(allocator, outline.ops) };
    }

    fn nativePathCommands(allocator: std.mem.Allocator, ops: []const inline_text.Path) ![]const ui.path.PathCommand {
        const commands = try allocator.alloc(ui.path.PathCommand, ops.len);
        for (commands, ops) |*command, op| command.* = switch (op) {
            .move => |pt| .{ .move_to = .{ .x = pt.x, .y = pt.y } },
            .line => |pt| .{ .line_to = .{ .x = pt.x, .y = pt.y } },
            .quadratic => |q| .{ .quad_to = .{ .ctrl = .{ .x = q.control.x, .y = q.control.y }, .end = .{ .x = q.end.x, .y = q.end.y } } },
            .cubic => |c| .{ .cubic_to = .{ .ctrl1 = .{ .x = c.first.x, .y = c.first.y }, .ctrl2 = .{ .x = c.second.x, .y = c.second.y }, .end = .{ .x = c.end.x, .y = c.end.y } } },
            .close => .close,
        };
        return commands;
    }

    fn mathPathCommands(allocator: std.mem.Allocator, ops: []const math_native.PathOp) ![]const ui.path.PathCommand {
        const commands = try allocator.alloc(ui.path.PathCommand, ops.len);
        for (commands, ops) |*command, op| {
            command.* = switch (op) {
                .move => |pt| .{ .move_to = .{ .x = pt.x, .y = pt.y } },
                .line => |pt| .{ .line_to = .{ .x = pt.x, .y = pt.y } },
                .quad => |quad| .{ .quad_to = .{ .ctrl = .{ .x = quad.control.x, .y = quad.control.y }, .end = .{ .x = quad.end.x, .y = quad.end.y } } },
                .cubic => |bezier| .{ .cubic_to = .{ .ctrl1 = .{ .x = bezier.first.x, .y = bezier.first.y }, .ctrl2 = .{ .x = bezier.second.x, .y = bezier.second.y }, .end = .{ .x = bezier.end.x, .y = bezier.end.y } } },
                .close => .close,
            };
        }
        return commands;
    }

    fn isNoteTableSeparator(raw: *anyopaque, line: NativeTextarea.Projection.Line) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.source_mode) return false;
        const tree = self.syntax_cache.get(line.revision) orelse {
            const mapped = self.presentedLine(line.revision, line.index) orelse return false;
            if (mapped.edited) return false;
            const desc = mapped.tree.lines[mapped.index];
            if (desc.role == .table_delimiter) return true;
            return if (desc.block) |slot| mapped.tree.nodes[slot].kind == .thematic_break else false;
        };
        if (line.index >= tree.lines.len) return false;
        const desc = tree.lines[line.index];
        const node = desc.block orelse return false;
        if (tree.nodes[node].kind == .thematic_break) return true;
        if (desc.role != .table_delimiter) return false;
        const input = self.input orelse return false;
        const preferred = self.measureTableColumns(tree, node, line, input.state.getText()) orelse return false;
        return preferred.count > 0 and input.state.input_inner_w > 0;
    }

    fn prepareEditorSyntax(node: *ui.Node) void {
        const self: *View = @ptrCast(@alignCast(node.behavior.events.capture_context orelse return));
        const input = self.input orelse return;
        if (self.reconcileFoldedCodes(input.state)) input.state.invalidateProjection();
        if (self.cx.focus_manager.getFocused() == input.input) if (self.syntax_cache.get(input.state.doc.revision)) |tree| {
            var i = self.folded_codes.items.len;
            while (i > 0) {
                i -= 1;
                const block = tree.nodes[rich_projection.codeAncestor(tree, self.folded_codes.items[i].start) orelse continue];
                const opening = block.syntax.opening orelse continue;
                if (input.state.cursor.offset > opening.end and input.state.cursor.offset < block.range.end) {
                    _ = self.folded_codes.orderedRemove(i);
                    input.state.invalidateProjection();
                }
            }
        };
        if (self.syntax_cache.tree_revision == input.state.doc.revision or
            self.syntax_cache.fallback_revision == input.state.doc.revision) return;
        // Children will bind their native rows during this same traversal.
        // Publishing a small edit only after layout exposed the literal source
        // for one frame on *every* keystroke before repainting the rich label.
        // This is the same revision cache/work budget as the after-layout
        // fallback for newly mounted editors, not another parser or a timer.
        _ = self.refreshSyntax(input.state) catch false;
    }

    fn refreshSyntax(self: *View, input: *ui.widgets.input.TextareaState) !bool {
        if (!self.active or self.search_open or (self.source_mode and self.card != .outline)) return false;
        return switch (try self.syntax_cache.synchronize(self.cx.allocator, input.doc.revision, input.getText())) {
            .unchanged => false,
            .changed => blk: {
                self.pending_presentation.clear();
                self.clearTypingLine();
                _ = self.reconcileFoldedCodes(input);
                if (!self.source_mode) input.invalidateProjection();
                if (self.card == .outline) self.outline_dirty = true;
                break :blk true;
            },
            .pending => blk: {
                if (self.syntax_poll_timer == null) self.syntax_poll_timer = try self.cx.setTimer(16 * std.time.ns_per_ms, syntaxPoll, self);
                break :blk false;
            },
        };
    }

    fn syntaxPoll(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.syntax_poll_timer = null;
        if (!self.search_open and (!self.source_mode or self.card == .outline)) self.redraw();
    }

    fn suspendSyntax(self: *View) void {
        if (self.syntax_poll_timer) |timer| self.cx.clearTimer(timer);
        self.syntax_poll_timer = null;
        self.syntax_cache.pause();
    }

    fn clearSyntax(self: *View) void {
        self.pending_presentation.clear();
        self.clearTypingLine();
        self.typing_context = null;
        _ = self.math_preview.clear(self.cx.allocator);
        _ = self.mermaid_preview.clear(self.cx.allocator);
        self.native_blocks = .{};
        _ = self.inline_math.clear(self.cx.allocator);
        self.suspendSyntax();
        self.syntax_cache.deinit();
        self.code_context = .{};
        self.table_measurements = @splat(null);
    }

    fn mountDocumentEditor(self: *View, text: []const u8, read_only: bool) !void {
        if (self.web_editor != null) {
            if (self.lease != null and self.import_notice == null) {
                try self.mountImportNotice(self.body_scope.?, self.body_content);
            }
            return;
        }
        if (self.editing_row != null) return;
        const a = self.cx.allocator;
        const scope = try self.body_scope.?.childScope();
        errdefer scope.dispose();
        const node = try ui.box(self.cx, S.stack(8), .{});
        errdefer self.cx.destroyDetached(node);
        node.setStyle(a, .margin, .{ .top = self.documentBodyMargin() });
        try self.mountEditor(scope, node, text, read_only);
        errdefer {
            self.input = null;
            self.canvas_handle = null;
        }
        try self.mountCanvasHandle(scope, node);
        try self.mountSelectionBar(scope, node);
        try self.mountSlashPalette(scope, node);
        try self.body_content.appendChild(a, node);
        self.editing_row = .{ .node = node, .scope = scope };
        if (self.scroll_restore == null) self.scroll_restore = 0;
        // This editor was mounted after its first before-render traversal.
        // Even an empty note needs one frame to land its initial caret.
        self.cx.scheduleRedrawAfterNs(1);
    }

    fn mountSelectionBar(self: *View, scope: *ui.Scope, parent: *ui.Node) !void {
        const cx = self.cx;
        const a = cx.allocator;
        const colors = S.theme.current();
        const bar = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } },
            .height = .{ .px = 32 },
            .width = .{ .fit = .{} },
            .direction = .row,
            .align_items = .center,
            .gap = 2,
            .padding = .{ .left = 4, .right = 4 },
            .background = colors.overlay,
            .glass = S.theme.popoverGlass(),
            .border = .{ .radius = 10, .width = S.theme.glassRimWidth(), .color = S.theme.glassRim() },
            .shadow = .{ .blur = 14, .offset_y = 4, .color = colors.shadow },
            .z_index = 4,
            .flex_shrink = 0,
        }, .{});
        errdefer cx.destroyDetached(bar);
        bar.meta.ownership.meta.test_id = "notes.selection.toolbar";
        bar.behavior.interaction.pointer_down_focus = .preserve;
        bar.setDisplay(.none);
        const specs = [_]struct { action: Action, label: []const u8, asset: ui.SvgAsset, id: []const u8 }{
            .{ .action = .{ .format_inline = .bold }, .label = "加粗 (⌘B)", .asset = ui.icons.bold, .id = "notes.selection.bold" },
            .{ .action = .{ .format_inline = .italic }, .label = "斜体 (⌘I)", .asset = ui.icons.italic, .id = "notes.selection.italic" },
            .{ .action = .{ .format_inline = .strikethrough }, .label = "删除线 (⌘⇧X)", .asset = ui.icons.strikethrough, .id = "notes.selection.strike" },
            .{ .action = .{ .format_inline = .code }, .label = "行内代码 (⌘`)", .asset = ui.icons.code_xml, .id = "notes.selection.code" },
            .{ .action = .insert_link, .label = "插入链接 (⌘K)", .asset = ui.icons.link_2, .id = "notes.selection.link" },
        };
        for (specs) |spec| {
            const click = try scope.createState(Click, .{ .view = self, .action = spec.action });
            const btn = try ui.widgets.Button(.{
                .variant = .ghost,
                .icon_only = true,
                .icon_asset = spec.asset,
                .icon_size = @as(f32, 15),
                .a11y_label = spec.label,
                .base_style = ui.BoxStyle{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .padding = .{}, .border = .{ .radius = 7 }, .flex_shrink = 0 },
                .on_click = cx.on(Click, click, Click.invoke),
            }).mount(scope, cx);
            btn.meta.ownership.meta.test_id = spec.id;
            btn.behavior.interaction.pointer_down_focus = .preserve;
            try bar.appendChild(a, btn);
            _ = try @import("../../ui/control_hint.zig").attach(cx, scope, btn, spec.label, .{});
        }
        try parent.appendChild(a, bar);
        self.selection_bar = bar;
    }

    fn syncSelectionBar(self: *View) bool {
        const bar = self.selection_bar orelse return false;
        const input = self.input orelse {
            if (bar.style.display != .none) {
                bar.setDisplay(.none);
                return true;
            }
            return false;
        };
        const slash_open = if (self.slash_palette) |p| p.open else false;
        const sel = input.state.cursor.selection();
        const show = !self.source_mode and !self.reading_mode and !self.search_open and
            self.acceptsNewEdits() and !input.state.read_only and !input.state.imeIsComposing() and
            !input.state.is_dragging and !slash_open and
            self.cx.focus_manager.getFocused() == input.input and
            sel != null and sel.?.start < sel.?.end;
        if (!show) {
            if (bar.style.display != .none) {
                bar.setDisplay(.none);
                return true;
            }
            return false;
        }
        const row = self.editing_row orelse return false;
        const list = input.state.vl_state orelse return false;
        const viewport = list.container_node.globalRect();
        const semantics = input.input.behavior.interaction.a11y orelse return false;
        const editable = semantics.editable_text orelse return false;
        const frame = editable.frame_for_range orelse return false;
        var rect: ui.A11yRect = undefined;
        if (!frame(editable.context, @intCast(sel.?.start), @intCast(sel.?.start), &rect)) {
            if (bar.style.display != .none) {
                bar.setDisplay(.none);
                return true;
            }
            return false;
        }
        if (rect.y + rect.height < viewport.y or rect.y > viewport.y + viewport.h) {
            if (bar.style.display != .none) {
                bar.setDisplay(.none);
                return true;
            }
            return false;
        }
        const row_rect = row.node.globalRect();
        const bar_w: f32 = 148;
        const bar_h: f32 = 32;
        const min_left = viewport.x - row_rect.x + 8;
        const max_left = @max(min_left, viewport.x + viewport.w - row_rect.x - bar_w - S.editor_scrollbar_gutter - 4);
        const raw_left = rect.x - row_rect.x - 12;
        const left = std.math.clamp(raw_left, min_left, max_left);
        const above_y = rect.y - row_rect.y - bar_h - 6;
        const below_y = rect.y - row_rect.y + rect.height + 6;
        const top = if (rect.y - viewport.y >= bar_h + 10) above_y else below_y;
        const colors = S.theme.current();
        const changed = bar.style.display == .none or
            @abs(bar.style.inset().top.px - top) > 0.5 or
            @abs(bar.style.inset().left.px - left) > 0.5;
        if (changed) {
            bar.setStyleInline(self.cx.allocator, .{
                .display = .flex,
                .inset = .{ .top = .{ .px = top }, .left = .{ .px = left } },
                .background = colors.overlay,
                .border_width = S.theme.glassRimWidth(),
                .border_color = S.theme.glassRim(),
            });
        }
        return changed;
    }

    fn mountSlashPalette(self: *View, scope: *ui.Scope, parent: *ui.Node) !void {
        const cx = self.cx;
        const a = cx.allocator;
        const colors = S.theme.current();
        const palette = try scope.createState(SlashPalette, .{
            .root = try ui.box(cx, .{
                .position = .absolute,
                .inset = .{ .top = .{ .px = 0 }, .left = .{ .px = 0 } },
                .width = .{ .px = 212 },
                .height = .{ .fit = .{} },
                .direction = .column,
                .gap = 2,
                .padding = .{ .top = 6, .bottom = 6, .left = 6, .right = 6 },
                .background = colors.overlay,
                .glass = S.theme.popoverGlass(),
                .border = .{ .radius = 10, .width = S.theme.glassRimWidth(), .color = S.theme.glassRim() },
                .shadow = .{ .blur = 16, .offset_y = 6, .color = colors.shadow },
                .z_index = 5,
                .flex_shrink = 0,
            }, .{}),
        });
        errdefer cx.destroyDetached(palette.root);
        palette.root.meta.ownership.meta.test_id = "notes.slash.menu";
        palette.root.behavior.interaction.pointer_down_focus = .preserve;
        palette.root.setDisplay(.none);
        for (slash_specs, 0..) |spec, i| {
            const click = try scope.createState(Click, .{ .view = self, .action = .{ .slash_insert = spec.kind } });
            const row = try ui.widgets.Button(.{
                .variant = .ghost,
                .a11y_label = spec.label,
                .base_style = ui.BoxStyle{
                    .width = .fill(),
                    .height = .{ .px = 28 },
                    .direction = .row,
                    .align_items = .center,
                    .justify = .start,
                    .gap = 8,
                    .padding = .{ .left = 8, .right = 8 },
                    .border = .{ .radius = 6 },
                    .flex_shrink = 0,
                },
                .on_click = cx.on(Click, click, Click.invoke),
            }).mount(scope, cx);
            row.behavior.interaction.pointer_down_focus = .preserve;
            row.meta.ownership.meta.test_id = "notes.slash.item";
            const icon = try ui.iconTint(cx, slashSpecIcon(spec.kind), colors.fg_2, .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 });
            S.theme.bindInk(icon, "fg_2");
            try row.appendChild(a, icon);
            var label_style = S.text(12.5, 500, colors.fg_1);
            label_style.selectable = false;
            const label = try ui.text(cx, spec.label, label_style);
            S.theme.bindInk(label, "fg_1");
            label.setStyleInline(a, .{ .width = .fill(), .min_width = 0 });
            try row.appendChild(a, label);
            var hint_style = S.text(11, 500, colors.fg_3);
            hint_style.selectable = false;
            const hint = try ui.text(cx, spec.hint, hint_style);
            S.theme.bindInk(hint, "fg_3");
            hint.setStyleInline(a, .{ .flex_shrink = 0 });
            try row.appendChild(a, hint);
            palette.rows[i] = row;
            try palette.root.appendChild(a, row);
        }
        try parent.appendChild(a, palette.root);
        self.slash_palette = palette;
    }

    fn containsAsciiFold(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn slashQueryAtCaret(source: []const u8, caret: usize) ?struct { start: usize, end: usize, query: []const u8 } {
        if (caret == 0 or caret > source.len) return null;
        const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..caret], '\n')) |nl| nl + 1 else 0;
        const prefix = source[line_start..caret];
        const trimmed = std.mem.trimStart(u8, prefix, " \t");
        if (trimmed.len == 0 or trimmed[0] != '/' or trimmed.len > 17) return null;
        const query = trimmed[1..];
        if (std.mem.indexOfAny(u8, query, " \t\r/") != null) return null;
        const slash_offset = line_start + (prefix.len - trimmed.len);
        return .{ .start = slash_offset, .end = caret, .query = query };
    }

    fn paintSlashPaletteSelection(self: *View) void {
        const palette = self.slash_palette orelse return;
        const sel_bg = S.theme.current().selection;
        for (0..palette.match_count) |m| {
            const row = palette.rows[palette.matches[m]];
            row.setStyle(self.cx.allocator, .background, if (m == palette.selected) sel_bg else ui.Color.TRANSPARENT);
        }
    }

    fn syncSlashPalette(self: *View) bool {
        const palette = self.slash_palette orelse return false;
        const close = struct {
            fn hide(p: *SlashPalette) bool {
                if (!p.open and p.root.style.display == .none) return false;
                p.open = false;
                p.match_count = 0;
                p.root.setDisplay(.none);
                return true;
            }
        }.hide;
        const input = self.input orelse return close(palette);
        if (self.source_mode or self.reading_mode or self.search_open or
            !self.acceptsNewEdits() or input.state.read_only or input.state.imeIsComposing() or
            input.state.cursor.selection() != null or self.cx.focus_manager.getFocused() != input.input)
        {
            return close(palette);
        }
        const source = input.state.getText();
        const caret = input.state.cursor.offset;
        const match = slashQueryAtCaret(source, caret) orelse return close(palette);
        if (palette.dismissed_revision == input.state.doc.revision and palette.dismissed_start == match.start) {
            return close(palette);
        }
        if (self.syntax_cache.get(input.state.doc.revision)) |tree| {
            if (rich_projection.codeAncestor(tree, caret) != null) return close(palette);
        }
        var count: usize = 0;
        for (slash_specs, 0..) |spec, i| {
            const ok = match.query.len == 0 or
                containsAsciiFold(spec.alias, match.query) or
                containsAsciiFold(spec.alt_alias, match.query) or
                std.mem.indexOf(u8, spec.label, match.query) != null;
            palette.rows[i].setDisplay(if (ok) .flex else .none);
            if (ok) {
                palette.matches[count] = i;
                count += 1;
            }
        }
        if (count == 0) return close(palette);
        const query_changed = !palette.open or palette.query_start != match.start or palette.query_end != match.end;
        palette.open = true;
        palette.match_count = count;
        palette.query_start = match.start;
        palette.query_end = match.end;
        palette.revision = input.state.doc.revision;
        if (query_changed or palette.selected >= count) palette.selected = 0;
        self.paintSlashPaletteSelection();

        const row = self.editing_row orelse return close(palette);
        const list = input.state.vl_state orelse return close(palette);
        const viewport = list.container_node.globalRect();
        const semantics = input.input.behavior.interaction.a11y orelse return close(palette);
        const editable = semantics.editable_text orelse return close(palette);
        const frame = editable.frame_for_range orelse return close(palette);
        var rect: ui.A11yRect = undefined;
        if (!frame(editable.context, @intCast(match.start), @intCast(match.start), &rect)) return close(palette);
        const row_rect = row.node.globalRect();
        const palette_w: f32 = 212;
        const est_h: f32 = 12 + @as(f32, @floatFromInt(count)) * 30;
        const min_left = viewport.x - row_rect.x + 8;
        const max_left = @max(min_left, viewport.x + viewport.w - row_rect.x - palette_w - S.editor_scrollbar_gutter - 4);
        const left = std.math.clamp(rect.x - row_rect.x, min_left, max_left);
        const below_y = rect.y - row_rect.y + rect.height + 4;
        const above_y = rect.y - row_rect.y - est_h - 4;
        const top = if (rect.y + rect.height + est_h + 8 <= viewport.y + viewport.h or rect.y - viewport.y < est_h + 8) below_y else above_y;
        const colors = S.theme.current();
        const changed = palette.root.style.display == .none or query_changed or
            @abs(palette.root.style.inset().top.px - top) > 0.5 or
            @abs(palette.root.style.inset().left.px - left) > 0.5;
        palette.root.setStyleInline(self.cx.allocator, .{
            .display = .flex,
            .inset = .{ .top = .{ .px = top }, .left = .{ .px = left } },
            .background = colors.overlay,
            .border_width = S.theme.glassRimWidth(),
            .border_color = S.theme.glassRim(),
        });
        return changed;
    }

    fn mountCanvasHandle(self: *View, scope: *ui.Scope, parent: *ui.Node) !void {
        const cx = self.cx;
        const a = cx.allocator;
        const handle = try ui.box(cx, .{
            .position = .absolute,
            .inset = .{ .top = .{ .px = 0 }, .left = .{ .px = -20 } },
            .width = .{ .px = 20 },
            .height = .{ .px = 24 },
            .align_items = .center,
            .justify = .center,
            .cursor = .grab,
            .border = .{ .radius = 6 },
            .flex_shrink = 0,
        }, .{});
        errdefer cx.destroyDetached(handle);
        handle.meta.ownership.meta.test_id = "notes.canvas.block-handle";
        handle.behavior.interaction.pointer_down_focus = .preserve;
        handle.setDisplay(.none);
        const grip = try ui.iconTint(cx, ui.icons.grip_vertical, S.theme.current().fg_3, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
        S.theme.bindInk(grip, "fg_3");
        try handle.appendChild(a, grip);
        _ = try ui.interaction.drag.Binding.attach(scope, cx, handle, .{ .axis = .vertical, .activation_distance = 4, .active_cursor = .grabbing }, canvasDrag, self);
        try parent.appendChild(a, handle);
        self.canvas_handle = handle;
    }

    fn canvasOffsetAt(input: *NativeTextarea, x: f32, y: f32) usize {
        // Inspect layout without moving the caret's affinity or changing the
        // preferred column used by subsequent keyboard navigation.
        const affinity = input.cursor_affinity;
        const preferred_x = input.preferred_visual_x;
        defer {
            input.cursor_affinity = affinity;
            input.preferred_visual_x = preferred_x;
        }
        return input.hitTestAt(x, y);
    }

    fn canvasBlockAt(self: *View, y: f32) ?usize {
        const input = self.input orelse return null;
        const doc = input.state.doc;
        const tree = self.syntax_cache.get(doc.revision) orelse return null;
        const box = input.input.globalRect();
        const offset = canvasOffsetAt(input.state, box.x + 1, y);
        var index = tree.blockAt(offset) orelse return null;
        while (tree.nodes[index].parent) |p| {
            if (tree.nodes[p].kind == .document) return tree.nodes[index].range.start;
            index = p;
        }
        return null;
    }

    fn updateCanvasHandle(self: *View) bool {
        if (self.canvas_drag != null) return false;
        const handle = self.canvas_handle orelse return false;
        const input = self.input orelse return false;
        const viewport = input.input.globalRect();
        const x = self.cx.mouse_x;
        const y = self.cx.mouse_y;
        self.canvas_source = null;
        if (!self.source_mode and self.acceptsNewEdits() and !input.state.read_only and !input.state.imeIsComposing() and
            x >= viewport.x - 20 and x <= viewport.x + viewport.w and y >= viewport.y and y < viewport.y + viewport.h)
        {
            if (self.canvasBlockAt(y)) |byte| {
                if (input.input.behavior.interaction.a11y) |semantics| if (semantics.editable_text) |editable| if (editable.frame_for_range) |frame| {
                    var box: ui.A11yRect = undefined;
                    if (frame(editable.context, @intCast(byte), @intCast(byte), &box) and box.y >= viewport.y - 1 and box.y < viewport.y + viewport.h) {
                        self.canvas_source = byte;
                        const current = handle.style.inset().top.px;
                        const top = box.y - self.editing_row.?.node.globalRect().y;
                        const changed = handle.style.display == .none or @abs(current - top) >= 0.25;
                        if (changed) {
                            handle.setStyle(self.cx.allocator, .inset, .{ .top = .{ .px = top }, .left = .{ .px = -20 } });
                            handle.setDisplay(.flex);
                        }
                        return changed;
                    }
                };
            }
        }
        if (handle.style.display == .none) return false;
        handle.setDisplay(.none);
        return true;
    }

    fn canvasDrag(event: ui.interaction.drag.Event, raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        const input = self.input orelse return;
        switch (event.phase) {
            .start => {
                const source = self.canvas_source orelse return;
                const lease = self.lease orelse return;
                self.canvas_drag = .{ .lease = lease, .revision = input.state.doc.revision, .source = source, .target = source };
            },
            .move => if (self.canvas_drag) |*drag| {
                const viewport = input.input.globalRect();
                if (event.position_window.y >= viewport.y + viewport.h - 4) {
                    drag.target = input.state.getText().len;
                } else if (self.canvasBlockAt(event.position_window.y)) |target| {
                    drag.target = target;
                }
            },
            .end => {
                if (self.canvas_drag) |drag| self.enqueue(.{ .move_canvas_block = drag });
                self.canvas_drag = null;
            },
            .cancel => {
                self.canvas_drag = null;
                self.redraw();
            },
        }
    }

    fn moveCanvasBlock(self: *View, move: CanvasMove) !void {
        if (self.source_mode or !self.acceptsNewEdits() or move.source == move.target) return;
        if (!std.meta.eql(self.lease, @as(?sessions.Lease, move.lease))) return;
        const input = self.input orelse return;
        if (input.state.read_only or input.state.imeIsComposing() or input.state.doc.revision != move.revision) return;
        const body = input.state.getText();
        const tree = self.syntax_cache.get(move.revision) orelse return;
        const a = self.cx.allocator;
        const moved = (try rich_projection.moveBlock(a, tree, body, move.source, move.target)) orelse return;
        defer a.free(moved.text);
        const caret = input.state.cursor.offset;
        try input.state.replaceRangeWithSelection(0, body.len, moved.text, .{
            .anchor = moved.remap(input.state.cursor.anchor orelse caret),
            .head = moved.remap(caret),
        });
    }

    fn mountEditor(self: *View, scope: *ui.Scope, parent: *ui.Node, text: []const u8, read_only: bool) !void {
        const cx = self.cx;
        const initial = try scope.createText(text, .{});
        const rows: u32 = @intFromFloat(@max(4, (self.root.globalRect().h - 160) / 26));
        const input = try ui.widgets.Textarea(.{
            .value = initial,
            .rows = rows,
            .live_markdown = self.markdownOptions(),
            .projection = .{
                .context = self,
                .project = projectNoteLine,
                .row = projectNoteRow,
                .is_separator = isNoteTableSeparator,
                .blocks = projectNativeBlocks,
                .inlines = projectInlineMath,
                .complete_heading = completeNoteHeading,
                .decoration = decorateNoteLine,
                .ready = noteProjectionReady,
            },
            .allow_line_images = true,
            .preserve_selection_on_blur = true,
            .readonly = read_only,
            .disabled = self.edit_disabled,
            .borderless = true,
            .placeholder = "开始输入…",
            .transactions = NativeTransactions{ .context = self, .replace = transactionReplace, .history = transactionHistory },
        }).mountResult(scope, cx);
        errdefer if (input.wrapper.parent == null) cx.destroyDetached(input.wrapper);
        // The transaction-owned Textarea only samples this binding on mount.
        // Release the seed copy while keeping its optimized viewport startup.
        initial.set("");
        input.input.meta.ownership.meta.test_id = "notes.editor.active";
        input.input.behavior.events.capture_context = self;
        input.input.behavior.events.on_event_capture = noteCanvasEvent;
        if (input.state.vl_state) |list| {
            list.container_node.setStyle(cx.allocator, .overflow_fade, null);
            list.scroll_state.rubber_band_y_enabled = false;
            var padding = list.container_node.style.padding;
            padding.right += S.editor_scrollbar_gutter;
            list.container_node.setStyle(cx.allocator, .padding, padding);
        }
        input.state.content_gutter_right = S.editor_scrollbar_gutter;
        input.wrapper.setStyleInline(cx.allocator, .{ .flex_shrink = 0 });
        try parent.appendChild(cx.allocator, input.wrapper);
        if (self.lease != null) try self.mountImportNotice(scope, parent);
        self.input = input;
    }

    fn finishInput(self: *View) !void {
        if (self.title_invalid) return error.InvalidName;
        if (self.import_ticket != null or self.import_waiting_for_editor) return error.ImportInProgress;
        if (self.web_ime_composing) return error.InputComposition;
        if (self.input) |input| if (input.state.imeIsComposing()) return error.InputComposition;
        if (self.title) |title| if (title.state.imeIsComposing()) return error.InputComposition;
    }

    fn titleChanged(self: *View, text: []const u8) void {
        const lease = self.lease orelse return;
        const title = model.normalizeName(text, model.max_title) catch |err| {
            self.title_invalid = true;
            self.showError(err);
            return;
        };
        if (self.title_invalid or self.title_rejected) self.clearError();
        self.title_invalid = false;
        self.title_rejected = false;
        const prior = self.documents.state(lease) catch |err| return self.showError(err);
        const changed = !std.mem.eql(u8, prior.title, title);
        self.documents.editTitle(prior.stamp, title) catch |err| return self.showError(err);
        self.title_dirty = self.title_dirty or changed;
        self.scheduleSave();
    }

    fn acceptsNewEdits(self: *const View) bool {
        return self.active and !self.search_open and self.card != .tree and
            !(self.compact == true and ((self.workspace_rail_host == null and self.tree_open) or self.card == .outline)) and self.lock_mode == null;
    }

    fn openLink(self: *View, url: []const u8) void {
        if (url.len == 0) return;
        // Pass the URL as a single argument, never as shell text. Only
        // browser/mail style destinations are activated this way.
        var child = std.process.spawn(self.cx.io, .{ .argv = &.{ "/usr/bin/open", "--", url } }) catch return;
        _ = child.wait(self.cx.io) catch {};
    }

    fn afterDocumentChange(self: *View, generation: u64) void {
        self.body_generation_seen = generation;
        self.outline_dirty = self.card == .outline;
        self.refresh_find_source = self.card == .search;
        self.reconcile_pending_import = self.import_ticket != null;
        self.scheduleSave();
        self.redraw();
    }

    fn transactionReplace(raw: *anyopaque, edit: NativeTransactions.Edit) anyerror!void {
        const self: *View = @ptrCast(@alignCast(raw));
        self.acceptReplacement(edit) catch |err| {
            if (self.active) self.showError(err);
            return err;
        };
    }

    fn acceptReplacement(self: *View, edit: NativeTransactions.Edit) !void {
        if (!self.acceptsNewEdits()) return error.ReadOnly;
        const lease = self.lease orelse return error.Unavailable;
        const input = self.input orelse return error.Unavailable;
        const current = try self.documents.state(lease);
        if (input.state.doc.revision != edit.revision or self.body_generation_seen != current.body_generation or
            input.state.doc.totalLength() != current.body_len) return error.RevisionChanged;
        const landed = try self.documents.replaceBody(current.stamp, .{
            .range = .{ .start = edit.start, .end = edit.end },
            .text = edit.text,
        }, .{ .anchor = edit.before.anchor, .head = edit.before.head }, .{ .anchor = edit.after.anchor, .head = edit.after.head });
        self.rememberPresentation(input.state, edit);
        self.rememberTypingContext(input.state, edit);
        for ([_]*std.ArrayList(usize){&self.unwrapped_codes}) |values| {
            var i: usize = values.items.len;
            while (i > 0) {
                i -= 1;
                const old = values.items[i];
                if (old >= edit.start and old < edit.end) {
                    _ = values.orderedRemove(i);
                } else if (old >= edit.end) {
                    values.items[i] = edit.start + edit.text.len + old - edit.end;
                }
            }
        }
        var fold_index = self.folded_codes.items.len;
        while (fold_index > 0) {
            fold_index -= 1;
            const fold = &self.folded_codes.items[fold_index];
            if (edit.start < fold.end and edit.end > fold.start) {
                _ = self.folded_codes.orderedRemove(fold_index);
                continue;
            }
            if (edit.end <= fold.start) {
                fold.start = edit.start + edit.text.len + fold.start - edit.end;
                fold.body_start = edit.start + edit.text.len + fold.body_start - edit.end;
                fold.end = edit.start + edit.text.len + fold.end - edit.end;
            }
        }
        self.afterDocumentChange(landed.after.revision);
    }

    fn transactionHistory(raw: *anyopaque, input: *NativeTextarea, redo: bool) anyerror!void {
        const self: *View = @ptrCast(@alignCast(raw));
        self.applyHistory(input, redo) catch |err| {
            if (self.active) self.showError(err);
            return err;
        };
    }

    const HistoryCommit = struct {
        view: *View,
        stamp: sessions.Stamp,
        redo: bool,

        fn run(raw: *anyopaque) anyerror!void {
            const self: *HistoryCommit = @ptrCast(@alignCast(raw));
            const changed = if (self.redo) try self.view.documents.redo(self.stamp) else try self.view.documents.undo(self.stamp);
            if (!changed) return error.RevisionChanged;
        }
    };

    fn applyHistory(self: *View, input: *NativeTextarea, redo: bool) !void {
        if (!self.acceptsNewEdits() or input.imeIsComposing()) return;
        const lease = self.lease orelse return;
        const current = try self.documents.state(lease);
        if (current.read_only) return;
        if (self.body_generation_seen != current.body_generation or input.doc.totalLength() != current.body_len) return error.RevisionChanged;
        const pending_history = (try self.documents.previewHistory(current.stamp, redo)) orelse return;
        const a = self.cx.allocator;
        const edits = try a.alloc(NativeTransactions.Replacement, pending_history.count());
        defer a.free(edits);
        for (edits, 0..) |*edit, i| {
            const next = pending_history.replacement(i);
            edit.* = .{ .start = next.range.start, .end = next.range.end, .text = next.text };
        }
        const selected = pending_history.selection();
        var commit: HistoryCommit = .{ .view = self, .stamp = current.stamp, .redo = redo };
        self.rememberPresentationBatch(input, edits);
        try input.applyHistory(edits, .{ .anchor = selected.anchor, .head = selected.head }, &commit, HistoryCommit.run);
        self.clearCodeRanges(input);
        input.invalidateProjection();
        if (self.documents.state(lease)) |landed| self.afterDocumentChange(landed.body_generation) else |_| {}
    }

    fn replaceFromViewport(self: *View, start: usize, end: usize, value: []const u8) !void {
        if (!self.acceptsNewEdits()) return error.ReadOnly;
        if (self.input) |input| {
            const caret = start + value.len;
            return input.state.replaceRangeWithSelection(start, end, value, .{ .anchor = caret, .head = caret });
        }
        const lease = self.lease orelse return error.Unavailable;
        const current = try self.documents.state(lease);
        const landed = try self.documents.replaceBody(current.stamp, .{ .range = .{ .start = start, .end = end }, .text = value }, current.selection, .caret(start + value.len));
        self.afterDocumentChange(landed.after.revision);
        self.body_dirty = true;
    }

    fn scheduleSave(self: *View) void {
        self.cancelSaveTimer();
        const delay = sessions.Sessions.save_delay_ns;
        self.save_timer = self.cx.setTimer(delay, saveDue, self) catch {
            self.startSave();
            return;
        };
        self.save_deadline_ns = std.Io.Clock.awake.now(self.store.io).toNanoseconds() + delay;
    }

    fn cancelSaveTimer(self: *View) void {
        if (self.save_timer) |timer| self.cx.clearTimer(timer);
        self.save_timer = null;
        self.save_deadline_ns = null;
    }

    fn saveDue(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.save_timer = null;
        self.save_deadline_ns = null;
        self.startSave();
    }

    fn advanceBackgroundWork(self: *View, now_ns: i128) void {
        if (self.disposed or self.active) return;
        if (self.import_job) |job| if (job.done.load(.acquire)) {
            if (self.import_timer) |timer| self.cx.clearTimer(timer);
            importPoll(self);
        };
        if (self.save_worker) |worker| if (worker.done.load(.acquire)) {
            if (self.save_poll_timer) |timer| self.cx.clearTimer(timer);
            pollSave(self);
        };
        if (self.save_deadline_ns) |deadline| if (now_ns >= deadline) {
            self.cancelSaveTimer();
            self.startSave();
        };
    }

    fn startSave(self: *View) void {
        const lease = self.lease orelse return;
        if (self.save_worker != null) {
            self.save_queued = true;
            return;
        }
        const packet = (self.documents.beginSave(lease, .save) catch |err| {
            if (err != error.ImportInProgress) self.showSaveError(err);
            return;
        }) orelse return;
        const refresh_tree = self.title_dirty;
        self.title_dirty = false;
        self.startCommit(packet, refresh_tree);
    }

    fn commitReadOnly(self: *View) !void {
        if (self.lock_mode != null) return;
        try self.finishInput();
        self.flushWebDraftSync();
        if (self.disposed) return;
        const lease = self.lease orelse return;
        try self.settleSave();
        const saved = try self.documents.snapshot(lease);
        const mode: sessions.SaveMode = if (saved.read_only) .unlock else .lock;
        const packet = (try self.documents.beginSave(lease, mode)) orelse return;
        self.cancelSaveTimer();
        self.lock_mode = mode;
        const refresh_tree = self.title_dirty;
        self.title_dirty = false;
        if (self.active) if (self.cx.focus_manager.getFocused()) |focused| {
            if (focused.isDescendantOf(self.root)) {
                self.lock_focus = self.cx.node_registry.handleFor(focused);
                self.cx.setFocus(self.root);
            }
        };
        self.syncLockState();
        self.startCommit(packet, refresh_tree);
    }

    fn syncLockState(self: *View) void {
        if (!self.active) return;
        const mode = self.lock_mode;
        self.edit_disabled.set(mode != null);
        if (mode) |operation| {
            self.lock_status.setTextContent(self.cx.allocator, if (operation == .lock) "正在设为只读…" else "正在解除只读…") catch {};
            self.lock_status.setDisplay(.flex);
            self.image_disabled.set(true);
        } else {
            self.lock_status.setDisplay(.none);
            if (self.lease) |lease| {
                if (self.documents.snapshot(lease)) |saved| self.image_disabled.set(saved.read_only) else |_| {}
            }
        }
        self.redraw();
    }

    fn startCommit(self: *View, packet: sessions.Commit, refresh_tree: bool) void {
        const worker = self.cx.allocator.create(SaveWorker) catch return self.saveNow(packet, refresh_tree);
        worker.* = .{ .store = self.store, .packet = packet, .refresh_tree = refresh_tree };
        worker.thread = std.Thread.spawn(.{}, SaveWorker.run, .{worker}) catch {
            self.cx.allocator.destroy(worker);
            return self.saveNow(packet, refresh_tree);
        };
        self.save_worker = worker;
        self.scheduleSavePoll();
    }

    fn saveNow(self: *View, packet: sessions.Commit, refresh_tree: bool) void {
        var owned = packet;
        defer owned.deinit(self.documents.allocator);
        self.acceptSave(packet.run(self.store), refresh_tree) catch {};
    }

    fn scheduleSavePoll(self: *View) void {
        self.save_poll_timer = self.cx.setTimer(20 * std.time.ns_per_ms, pollSave, self) catch {
            self.settleSave() catch {};
            return;
        };
    }

    fn pollSave(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.save_poll_timer = null;
        const worker = self.save_worker orelse return;
        if (!worker.done.load(.acquire)) return self.scheduleSavePoll();
        const queued = self.save_queued;
        self.settleSave() catch return;
        if (queued and self.save_timer == null) self.startSave();
    }

    fn settleSave(self: *View) !void {
        const worker = self.save_worker orelse return;
        self.save_worker = null;
        self.save_queued = false;
        if (self.save_poll_timer) |timer| self.cx.clearTimer(timer);
        self.save_poll_timer = null;
        worker.thread.join();
        defer self.cx.allocator.destroy(worker);
        defer worker.packet.deinit(self.documents.allocator);
        try self.acceptSave(worker.result, worker.refresh_tree);
    }

    fn acceptSave(self: *View, receipt: sessions.Receipt, refresh_tree: bool) !void {
        const read_only_changed = receipt.request.mode != .save;
        if (read_only_changed) self.lock_mode = null;
        self.documents.finishSave(receipt) catch |err| {
            self.title_dirty = self.title_dirty or refresh_tree;
            self.cancelSaveTimer();
            if (read_only_changed and !self.disposed) {
                self.lock_failure = receipt.request.mode;
                self.syncLockState();
                if (self.active) if (self.lock_focus) |handle| {
                    if (self.cx.focus_manager.getFocused() == self.root or self.cx.focus_manager.getFocused() == null) {
                        if (self.cx.node_registry.resolve(handle, null)) |node| self.cx.setFocus(node);
                    }
                };
                self.lock_focus = null;
            }
            if (!self.disposed) self.showSaveError(err);
            return err;
        };
        self.lock_failure = null;
        self.resolveSaveFeedback();
        if (read_only_changed and !self.disposed) {
            self.lock_focus = null;
            self.editing = false;
            self.editor_offset = null;
            self.body_dirty = true;
            self.tree_dirty = true;
            self.syncLockState();
        }
        self.tree_dirty = self.tree_dirty or refresh_tree;
        if (refresh_tree or read_only_changed) self.web_workspace_dirty = true;
        if (self.active) {
            if (self.save_banner and !self.title_invalid) self.clearError();
            self.redraw();
        }
    }

    fn flushDraft(self: *View) !void {
        const lease = self.lease orelse return;
        self.flushWebDraftIfDirty();
        if (self.disposed) return;
        try self.settleSave();
        self.documents.flush(lease) catch |err| {
            if (err != error.ImportInProgress) self.showSaveError(err);
            return err;
        };
        self.resolveSaveFeedback();
        self.cancelSaveTimer();
        self.tree_dirty = self.tree_dirty or self.title_dirty;
        if (self.title_dirty) self.web_workspace_dirty = true;
        self.title_dirty = false;
    }

    fn retrySave(self: *View) void {
        if (self.lock_failure != null) {
            self.commitReadOnly() catch |err| self.showError(err);
            return;
        }
        self.finishInput() catch |err| return self.showError(err);
        self.cancelSaveTimer();
        self.startSave();
    }

    fn captureDocumentExportTarget(self: *View, target_key: ?model.NoteKey) !document_export.Snapshot {
        const key = target_key orelse self.key orelse return error.Unavailable;
        if (!self.active or self.search_open) return error.Unavailable;
        const heading_numbering = S.theme.notesPreferences().heading_numbering;
        var snapshot: document_export.Snapshot = blk: {
            if (std.meta.eql(self.key, @as(?model.NoteKey, key))) {
                if (self.lock_mode != null or self.import_ticket != null or self.import_waiting_for_editor) return error.ImportInProgress;
                if (self.title_invalid or self.title_rejected) return error.InvalidName;
                if (self.web_ime_composing) return error.InputComposition;
                if (self.input) |input| if (input.state.imeIsComposing()) return error.InputComposition;
                if (self.title) |title| if (title.state.imeIsComposing()) return error.InputComposition;
                if (self.active_local != null) {
                    self.flushWebDraftSync();
                    if (self.disposed) return error.Unavailable;
                    const live = self.active_local orelse return error.Unavailable;
                    break :blk try document_export.Snapshot.init(std.heap.c_allocator, key, live.title, live.draft);
                }
                if (self.lease) |lease| {
                    if (!std.meta.eql(lease.key, key)) return error.RevisionChanged;
                    self.flushWebDraftSync();
                    if (self.disposed) return error.Unavailable;
                    const document = try self.documents.snapshot(lease);
                    if (document.pending_import != null) return error.ImportInProgress;
                    break :blk try document_export.Snapshot.init(std.heap.c_allocator, key, document.title, document.body_md);
                }
                var committed = try self.store.loadNote(self.cx.allocator, key, .active);
                defer committed.deinit();
                if (self.read_revision_seen != committed.value.revision) {
                    self.body_dirty = true;
                    self.redraw();
                    return error.RevisionChanged;
                }
                break :blk try document_export.Snapshot.init(std.heap.c_allocator, key, committed.value.title, committed.value.body_md);
            }
            var committed = try self.store.loadNote(self.cx.allocator, key, .active);
            defer committed.deinit();
            break :blk try document_export.Snapshot.init(std.heap.c_allocator, key, committed.value.title, committed.value.body_md);
        };
        snapshot.heading_numbering = heading_numbering;
        return snapshot;
    }

    fn captureDocumentExport(self: *View) !document_export.Snapshot {
        return self.captureDocumentExportTarget(null);
    }

    fn chooseExport(self: *View, format: document_export.Format) !void {
        return self.chooseExportTarget(format, null);
    }

    fn chooseExportTarget(self: *View, format: document_export.Format, target_key: ?model.NoteKey) !void {
        if (self.export_picker != null or self.export_job != null) return error.DocumentExportBusy;
        if (self.image_picker != null) return error.ImportInProgress;
        const snapshot = try self.captureDocumentExportTarget(target_key);
        errdefer snapshot.deinit();
        var filename: [192:0]u8 = undefined;
        const sheet = try FileSheet.begin(self.cx, .{
            .kind = .save,
            .title = switch (format) {
                .html => "导出笔记为 HTML",
                .pdf => "导出笔记为 PDF",
                .markdown => "另存为 Markdown",
            },
            .prompt = if (format == .markdown) "保存" else "导出",
            .message = switch (format) {
                .html => "保存为 .html 文件，若选择已有文件将会覆盖。",
                .markdown => "将当前 Markdown 原文保存为 .md 文件。图片和链接保留原地址，不复制附件。",
                .pdf => "保存为 .pdf 文件。支持的公式和流程图会排版；表格、未支持的内容和无法载入的图片保留为原文。",
            },
            .initial = snapshot.suggestedName(format, &filename),
        });
        self.export_picker = .{ .sheet = sheet, .snapshot = snapshot, .format = format };
        self.setExportStatus(null);
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn cancelExportPicker(self: *View) void {
        const picker = self.export_picker orelse return;
        self.export_picker = null;
        picker.sheet.deinit();
        picker.snapshot.deinit();
    }

    fn setExportStatus(self: *View, status: ?[]const u8) void {
        if (status) |text| {
            self.export_status.setTextContent(self.cx.allocator, text) catch {};
            self.export_status.setDisplay(.flex);
        } else {
            if (self.export_status.style.display == .none) return;
            self.export_status.setDisplay(.none);
        }
        self.redraw();
    }

    fn publishExportError(self: *View, err: anyerror) void {
        PluginWindowHost.publishFailure(self.cx, self.owner, errorText(err)) catch {
            self.showError(err);
        };
    }

    fn setLastExportDestination(self: *View, path: []const u8) void {
        if (self.last_export_destination) |old| self.cx.allocator.free(old);
        self.last_export_destination = self.cx.allocator.dupe(u8, path) catch null;
    }

    fn ensureExportBubble(self: *View) ?*ExportBubble.View {
        if (self.export_bubble) |existing| return existing;
        const view = ExportBubble.View.mount(self.cx, self.scope, .{
            .context = self,
            .on_cancel = onCancelExport,
            .on_open_file = onOpenExportedFile,
            .on_reveal_in_finder = onRevealExportedFile,
            .on_choose_location = onChooseExportLocation,
            .on_retry = onRetryExport,
            .on_dismiss = onDismissExportBubble,
        }) catch return null;
        self.export_bubble = view;
        return view;
    }

    fn onCancelExport(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.export_job) |job| job.cancel.cancel();
        if (self.export_bubble) |bubble| bubble.hide();
        self.redraw();
    }

    fn onOpenExportedFile(raw: *anyopaque, path: []const u8) void {
        const self: *View = @ptrCast(@alignCast(raw));
        _ = system_integration.openFile(path);
        if (self.export_bubble) |bubble| bubble.hide();
    }

    fn onRevealExportedFile(_: *anyopaque, path: []const u8) void {
        _ = system_integration.revealInFinder(path);
    }

    fn onChooseExportLocation(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.export_bubble) |bubble| bubble.hide();
        self.chooseExportTarget(self.last_export_format, self.last_export_target) catch |err| {
            self.publishExportError(err);
        };
    }

    fn onRetryExport(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        const dest = self.last_export_destination orelse {
            onChooseExportLocation(raw);
            return;
        };
        const snapshot = self.captureDocumentExportTarget(self.last_export_target) catch |err| {
            self.publishExportError(err);
            return;
        };
        self.acceptExportSelection(snapshot, self.last_export_format, dest) catch |err| {
            self.publishExportError(err);
        };
    }

    fn onDismissExportBubble(_: *anyopaque) void {}

    fn exportStageText(stage_raw: u8, format: document_export.Format) []const u8 {
        const stage = std.enums.fromInt(document_export.Stage, stage_raw) orelse .preparing;
        return switch (stage) {
            .preparing => "正在校验目标位置…",
            .rendering => switch (format) {
                .pdf => "正在排版公式与页面…",
                .html => "正在生成 HTML 与内嵌资源…",
                .markdown => "正在整理 Markdown 原文…",
            },
            .writing => "正在写入文件…",
            .done => "已完成",
        };
    }

    fn formatExportMeta(result: document_export.Completion, path: []const u8, buf: []u8) []const u8 {
        var size_buf: [32]u8 = undefined;
        const size_str = if (result.bytes_written >= 1024 * 1024)
            std.fmt.bufPrint(&size_buf, "{d:.1} MB", .{@as(f64, @floatFromInt(result.bytes_written)) / (1024.0 * 1024.0)}) catch ""
        else if (result.bytes_written >= 1024)
            std.fmt.bufPrint(&size_buf, "{d:.1} KB", .{@as(f64, @floatFromInt(result.bytes_written)) / 1024.0}) catch ""
        else if (result.bytes_written > 0)
            std.fmt.bufPrint(&size_buf, "{d} B", .{result.bytes_written}) catch ""
        else
            "";
        const dir = std.fs.path.basename(std.fs.path.dirname(path) orelse "");
        if (result.pages > 0 and size_str.len > 0 and dir.len > 0)
            return std.fmt.bufPrint(buf, "{s} · 共 {d} 页 · {s}", .{ size_str, result.pages, dir }) catch size_str;
        if (result.pages > 0 and size_str.len > 0)
            return std.fmt.bufPrint(buf, "{s} · 共 {d} 页", .{ size_str, result.pages }) catch size_str;
        if (size_str.len > 0 and dir.len > 0)
            return std.fmt.bufPrint(buf, "{s} · {s}", .{ size_str, dir }) catch size_str;
        if (size_str.len > 0) return size_str;
        return dir;
    }

    /// Consumes snapshot exactly once. Called only for a confirmed save
    /// result from the active Note, or a scoped synthetic test.
    fn acceptExportSelection(self: *View, snapshot: document_export.Snapshot, format: document_export.Format, chosen: []const u8) !void {
        if (!self.active or self.disposed) {
            snapshot.deinit();
            return error.RevisionChanged;
        }
        if (self.export_job != null) {
            snapshot.deinit();
            return error.DocumentExportBusy;
        }
        self.last_export_format = format;
        self.last_export_target = snapshot.key;
        self.setLastExportDestination(chosen);
        const job = try document_export.Job.start(self.store, snapshot, format, chosen);
        self.export_job = job;
        if (PluginWindowHost.forCx(self.cx) == null) {
            self.setExportStatus(switch (format) {
                .html => "正在导出 HTML…",
                .pdf => "正在导出 PDF…",
                .markdown => "正在保存 Markdown…",
            });
        } else if (self.ensureExportBubble()) |bubble| {
            const name = std.fs.path.basename(chosen);
            bubble.showProgress(format.label(), name, job.progress_percent.load(.acquire), exportStageText(job.stage.load(.acquire), format));
            self.setExportStatus(null);
        }
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn exportFeedback(format: document_export.Format, result: document_export.Completion, other_title: ?[]const u8, buffer: []u8) []const u8 {
        const label = format.label();
        if (other_title) |title| {
            if (result.source_fallbacks > 0)
                return std.fmt.bufPrint(buffer, "已将「{s}」导出为 {s}，{d} 处保留为原文", .{ title, label, result.source_fallbacks }) catch "另一份笔记已导出，部分内容保留为原文";
            return std.fmt.bufPrint(buffer, "已将「{s}」导出为 {s}", .{ title, label }) catch "另一份笔记已导出";
        }
        if (result.source_fallbacks > 0)
            return std.fmt.bufPrint(buffer, "{s} 已导出，{d} 处保留为原文", .{ label, result.source_fallbacks }) catch "已导出，部分内容保留为原文";
        return switch (format) {
            .html => "HTML 已导出",
            .pdf => "PDF 已导出",
            .markdown => "Markdown 已另存",
        };
    }

    fn pollDocumentExport(self: *View) void {
        if (self.export_picker) |picker| {
            if (picker.sheet.count()) |count| {
                self.export_picker = null;
                defer picker.sheet.deinit();
                if (count != 1) {
                    picker.snapshot.deinit();
                    return;
                }
                var buffer: [4096]u8 = undefined;
                const chosen = picker.sheet.path(0, &buffer) catch |err| {
                    picker.snapshot.deinit();
                    self.publishExportError(err);
                    return;
                };
                self.acceptExportSelection(picker.snapshot, picker.format, chosen) catch |err| {
                    self.publishExportError(err);
                    return;
                };
            }
        }
        if (self.export_job) |job| {
            if (job.done.load(.acquire)) {
                self.export_job = null;
                defer job.deinit(false);
                const use_bubble = PluginWindowHost.forCx(self.cx) != null and self.export_bubble != null;
                if (job.result) |result| {
                    var buffer: [512]u8 = undefined;
                    const same_note = std.meta.eql(self.key, @as(?model.NoteKey, job.snapshot.key));
                    const message = exportFeedback(job.format, result, if (same_note) null else job.snapshot.title, &buffer);
                    if (use_bubble) {
                        var meta_buf: [256]u8 = undefined;
                        const file_name = std.fs.path.basename(job.destination);
                        const meta_str = formatExportMeta(result, job.destination, &meta_buf);
                        self.export_bubble.?.showDone(message, file_name, meta_str, result.source_fallbacks > 0, job.destination);
                        self.setExportStatus(null);
                    } else {
                        const severity: @import("../../host/notification_coordinator.zig").Severity = if (result.source_fallbacks > 0) .warning else .success;
                        if (PluginWindowHost.publishNotice(self.cx, self.owner, message, job.snapshot.title, severity)) {
                            self.setExportStatus(null);
                        } else |_| {
                            self.setExportStatus(message);
                        }
                    }
                } else |err| {
                    self.setExportStatus(null);
                    if (err == error.ExportCancelled) {
                        if (self.export_bubble) |bubble| bubble.hide();
                    } else if (use_bubble) {
                        const file_name = std.fs.path.basename(job.destination);
                        var title_buf: [64]u8 = undefined;
                        const fail_title = std.fmt.bufPrint(&title_buf, "{s} 导出失败", .{job.format.label()}) catch "导出失败";
                        self.export_bubble.?.showFailed(fail_title, file_name, errorText(err));
                    } else {
                        self.publishExportError(err);
                    }
                }
            } else if (self.export_bubble) |bubble| {
                const name = std.fs.path.basename(job.destination);
                bubble.showProgress(job.format.label(), name, job.progress_percent.load(.acquire), exportStageText(job.stage.load(.acquire), job.format));
            }
        }
        var counting = false;
        if (self.export_bubble) |bubble| {
            const now_ms = (notification_host_mod.localClock() catch notification_host_mod.notifications.Clock{ .local_minute = 0, .monotonic_ms = 0 }).monotonic_ms;
            counting = bubble.tick(now_ms);
        }
        if (self.export_picker != null or self.export_job != null) {
            self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
        } else if (counting) {
            self.cx.scheduleRedrawAfterNs(200 * std.time.ns_per_ms);
        }
    }

    fn chooseImage(self: *View) void {
        if (!self.acceptsNewEdits() or self.image_picker != null) return;
        const lease = self.lease orelse return;
        const sheet = FileSheet.begin(self.cx, .{ .kind = .file, .title = "选择笔记图片" }) catch |err| return self.importFailed(err);
        self.image_picker = .{ .sheet = sheet, .lease = lease };
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn pollImagePicker(self: *View) void {
        const picker = self.image_picker orelse return;
        const count = picker.sheet.count() orelse {
            self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
            return;
        };
        self.image_picker = null;
        defer picker.sheet.deinit();
        if (count == 0 or !self.acceptsNewEdits() or !std.meta.eql(self.lease, @as(?sessions.Lease, picker.lease))) return;
        var path_buffer: [4096]u8 = undefined;
        const path = picker.sheet.path(0, &path_buffer) catch |err| return self.importFailed(err);
        self.queueImport(.{ .file = path }) catch |err| self.importFailed(err);
    }

    fn cancelImagePicker(self: *View) void {
        if (self.image_picker) |picker| picker.sheet.deinit();
        self.image_picker = null;
    }

    fn pasteImage(self: *View) bool {
        if (!self.acceptsNewEdits()) return false;
        const input = self.input orelse return false;
        const lease = self.lease orelse return false;
        const document = self.documents.snapshot(lease) catch return false;
        if (document.read_only or self.lock_mode != null) return false;
        if (input.state.imeIsComposing()) return false;
        const focused = self.cx.focus_manager.getFocused() orelse return false;
        if (focused != input.input and !focused.isDescendantOf(input.input)) return false;
        var pasted = (editor_clipboard.read(self.cx) catch |err| {
            self.importFailed(err);
            return true;
        }) orelse return false;
        defer pasted.deinit();
        self.queueImport(pasted.input) catch |err| self.importFailed(err);
        return true;
    }

    fn pasteRichMarkdown(self: *View) bool {
        if (self.source_mode or !self.acceptsNewEdits()) return false;
        const input = self.input orelse return false;
        if (input.state.read_only or input.state.imeIsComposing() or self.cx.focus_manager.getFocused() != input.input) return false;
        const text = (editor_clipboard.readRichMarkdown(self.cx) catch |err| {
            self.showError(err);
            return true;
        }) orelse return false;
        defer self.cx.allocator.free(text);
        if (text.len == 0) return false;
        const head = input.state.cursor.offset;
        const anchor = input.state.cursor.anchor orelse head;
        const start = @min(anchor, head);
        const end = @max(anchor, head);
        const after = start + text.len;
        input.state.replaceRangeWithSelection(start, end, text, .{ .anchor = after, .head = after }) catch |err| self.showError(err);
        return true;
    }

    fn onDropFiles(self: *View, payload: ui.HandlerRef.DropPayload) void {
        if (!self.acceptsNewEdits()) return;
        const lease = self.lease orelse return;
        if ((self.documents.snapshot(lease) catch return).read_only) return;
        if (self.import_job != null or self.import_waiting_for_editor) return;
        const paths = self.cx.allocator.dupe(u8, payload.paths) catch return;
        defer self.cx.allocator.free(paths);
        var any_valid = false;
        var it = std.mem.tokenizeScalar(u8, paths, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const ext = std.fs.path.extension(trimmed);
            const lower = std.ascii.allocLowerString(self.cx.allocator, ext) catch continue;
            defer self.cx.allocator.free(lower);
            const valid = std.mem.eql(u8, lower, ".png") or std.mem.eql(u8, lower, ".jpg") or
                std.mem.eql(u8, lower, ".jpeg") or std.mem.eql(u8, lower, ".gif") or
                std.mem.eql(u8, lower, ".webp") or std.mem.eql(u8, lower, ".bmp");
            if (!valid) continue;
            any_valid = true;
            self.queueImport(.{ .file = trimmed }) catch |err| self.importFailed(err);
        }
        if (!any_valid) return;
    }

    fn queueImport(self: *View, input: editor_images.ImportInput) !void {
        if (self.import_job != null or self.import_waiting_for_editor) return error.ImportInProgress;
        try self.finishInput();
        const lease = self.lease orelse return error.Unavailable;
        if ((try self.documents.snapshot(lease)).read_only) return error.ReadOnly;
        const source = try self.cx.allocator.dupe(u8, switch (input) {
            .file, .clipboard => |value| value,
        });
        self.clearImportInput();
        self.import_input = .{
            .lease = lease,
            .input = switch (input) {
                .file => .{ .file = source },
                .clipboard => .{ .clipboard = source },
            },
        };
        try self.queueImportStart();
    }

    fn queueImportStart(self: *View) !void {
        const pending = self.import_input orelse return;
        if (!std.meta.eql(self.lease, @as(?sessions.Lease, pending.lease))) return error.Unavailable;
        if (self.input == null and self.web_editor == null) {
            // Open the append editor at the same safe boundary as a click.
            try self.perform(.append_block);
            self.import_waiting_for_editor = true;
            self.redraw();
            return;
        }
        try self.startImport();
    }

    fn startImport(self: *View) !void {
        if (self.import_job != null) return error.ImportInProgress;
        const pending = self.import_input orelse return;
        if (self.web_editor != null) {
            if (!std.meta.eql(self.lease, @as(?sessions.Lease, pending.lease))) return error.Unavailable;
            self.flushWebDraftSync();
            if (self.disposed) return error.Unavailable;
            try self.settleSave();
            const saved = try self.documents.snapshot(pending.lease);
            const fallback_range: sessions.Range = .{ .start = saved.body_md.len, .end = saved.body_md.len };
            const range: sessions.Range = if (saved.pending_import) |existing|
                existing
            else if (self.web_insert_byte) |pos| blk: {
                if (pos <= saved.body_md.len) {
                    const candidate: sessions.Range = .{ .start = pos, .end = pos };
                    if (editor_images.validateInsertion(saved.body_md, candidate)) |_| {
                        break :blk candidate;
                    } else |_| {}
                }
                break :blk fallback_range;
            } else fallback_range;
            try editor_images.validateInsertion(saved.body_md, range);
            const ticket = self.import_ticket orelse try self.documents.beginImport(saved.stamp, range);
            self.import_ticket = ticket;
            const worker = try editor_images.Import.start(self.cx.allocator, self.store, ticket, pending.input);
            self.import_job = worker;
            self.import_feedback = .running;
            self.syncImportFeedback();
            self.scheduleImportPoll();
            return;
        }
        const input = self.input orelse return error.Unavailable;
        if (!std.meta.eql(self.lease, @as(?sessions.Lease, pending.lease))) return error.Unavailable;
        // The ticket must name the revision after any already-dispatched save.
        try self.settleSave();
        const saved = try self.documents.snapshot(pending.lease);
        const range: sessions.Range = if (input.state.cursor.selection()) |selection|
            .{ .start = selection.start, .end = selection.end }
        else
            .{ .start = input.state.cursor.offset, .end = input.state.cursor.offset };
        try editor_images.validateInsertion(saved.body_md, saved.pending_import orelse range);
        const ticket = self.import_ticket orelse try self.documents.beginImport(saved.stamp, range);
        self.import_ticket = ticket;
        const worker = try editor_images.Import.start(self.cx.allocator, self.store, ticket, pending.input);
        self.import_job = worker;
        self.import_feedback = .running;
        self.syncImportFeedback();
        self.scheduleImportPoll();
    }

    fn scheduleImportPoll(self: *View) void {
        self.import_timer = self.cx.setTimer(20 * std.time.ns_per_ms, importPoll, self) catch null;
    }

    fn importPoll(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw.?));
        self.import_timer = null;
        const job = self.import_job orelse return;
        if (!job.done.load(.acquire)) return self.scheduleImportPoll();
        if (!job.cancel.isCancelled() and self.active) {
            if (self.web_ime_composing) return self.scheduleImportPoll();
            if (self.input) |input| if (input.state.imeIsComposing()) return self.scheduleImportPoll();
        }
        self.import_job = null;
        defer job.deinit(self.cx.allocator);
        if (job.cancel.isCancelled()) return self.syncImportFeedback();
        self.finishImport(job) catch |err| {
            if (err == error.StaleImport) return self.cancelImport();
            self.importFailed(err);
        };
    }

    const ImportCommit = struct {
        view: *View,
        ticket: sessions.ImportTicket,
        markdown: []const u8,
        before: sessions.Selection,
        after: sessions.Selection,
        generation: u64 = 0,

        fn run(raw: *anyopaque) anyerror!void {
            const self: *ImportCommit = @ptrCast(@alignCast(raw));
            const change = try self.view.documents.completeImportWithSelection(self.ticket, self.markdown, self.before, self.after);
            self.generation = change.after.revision;
        }
    };

    fn finishImport(self: *View, job: *editor_images.Import) !void {
        const imported = try job.result;
        const lease = job.ticket.stamp.lease;
        if (self.web_editor != null) {
            self.flushWebDraftSync();
            if (self.disposed) return error.Unavailable;
        }
        const saved = try self.documents.snapshot(lease);
        const range = saved.pending_import orelse return error.StaleImport;
        const markdown = try editor_images.insertion(self.cx.allocator, saved.body_md, range, imported.relativePath());
        defer self.cx.allocator.free(markdown);
        if (self.web_editor) |web| {
            try self.documents.completeImport(job.ticket, markdown);
            if (self.active and !self.lock_after_import and std.meta.eql(self.lease, @as(?sessions.Lease, lease))) {
                const st = try self.documents.state(lease);
                self.web_loaded_generation = st.body_generation;
                self.body_generation_seen = st.body_generation;
                web.insertImageAsset(self.web_doc_session_id, "图片", imported.relativePath()) catch {
                    self.web_loaded_generation = null;
                    self.body_dirty = true;
                };
            } else {
                self.web_loaded_generation = null;
                self.body_dirty = true;
            }
        } else if (self.active and !self.lock_after_import and self.input != null) {
            const input = self.input.?;
            const caret = input.state.cursor.offset;
            const anchor = input.state.cursor.anchor orelse caret;
            const at_import = @min(caret, anchor) == range.start and @max(caret, anchor) == range.end;
            const inserted_end = range.start + markdown.len;
            const trailing_newlines = markdown.len - std.mem.trimEnd(u8, markdown, "\n").len;
            const final_len = saved.body_md.len - (range.end - range.start) + markdown.len;
            const following_line = @min(final_len, inserted_end + (2 -| trailing_newlines));
            const after: sessions.Selection = if (at_import) .caret(following_line) else .{
                .anchor = mapImportOffset(anchor, range, inserted_end),
                .head = mapImportOffset(caret, range, inserted_end),
            };
            if (input.state.doc.totalLength() != saved.body_md.len or self.body_generation_seen != saved.body_generation) return error.RevisionChanged;
            var commit: ImportCommit = .{
                .view = self,
                .ticket = job.ticket,
                .markdown = markdown,
                .before = .{ .anchor = anchor, .head = caret },
                .after = after,
            };
            self.rememberPresentationBatch(input.state, &.{.{ .start = range.start, .end = range.end, .text = markdown }});
            try input.state.applyHistory(&.{.{ .start = range.start, .end = range.end, .text = markdown }}, .{ .anchor = after.anchor, .head = after.head }, &commit, ImportCommit.run);
            self.clearCodeRanges(input.state);
            self.afterDocumentChange(commit.generation);
        } else {
            try self.documents.completeImport(job.ticket, markdown);
            self.editing = self.input != null;
            self.reading_caret = range.start;
            self.editor_offset = null;
            self.source_mode = false;
            self.body_dirty = true;
        }
        self.import_ticket = null;
        self.clearImportInput();
        self.import_feedback = .idle;
        self.syncImportFeedback();
        if (self.lock_after_import) {
            self.lock_after_import = false;
            self.commitReadOnly() catch |err| {
                if (self.active) self.showError(err);
                self.scheduleSave();
            };
            return;
        }
        self.redraw();
        self.scheduleSave();
    }

    fn mapImportOffset(offset: usize, range: sessions.Range, inserted_end: usize) usize {
        if (offset <= range.start) return offset;
        if (offset < range.end) return inserted_end;
        return inserted_end + (offset - range.end);
    }

    fn cancelImport(self: *View) void {
        if (self.import_ticket) |ticket| self.documents.cancelImport(ticket) catch {};
        self.import_ticket = null;
        if (self.import_job) |job| job.cancel.cancel();
        self.lock_after_import = false;
        self.import_waiting_for_editor = false;
        self.clearImportInput();
        self.import_feedback = .idle;
        self.syncImportFeedback();
        self.scheduleSave();
    }

    fn retryImport(self: *View) void {
        self.queueImportStart() catch |err| self.importFailed(err);
    }

    fn clearImportInput(self: *View) void {
        if (self.import_input) |entry| self.cx.allocator.free(switch (entry.input) {
            .file, .clipboard => |source| source,
        });
        self.import_input = null;
    }

    fn importFailed(self: *View, err: anyerror) void {
        if (err == error.ImportInProgress) return;
        self.lock_after_import = false;
        self.import_feedback = .{ .failed = err };
        self.syncImportFeedback();
        if (self.active and self.import_notice == null) self.setBanner(importMessage(err), false);
        self.redraw();
    }

    fn importMessage(err: anyerror) []const u8 {
        return switch (err) {
            error.UnsupportedImage, error.AnimatedImageUnsupported => "不支持此图片格式",
            error.ImageTooLarge, error.ImageMemoryBudgetExceeded => "图片超出大小限制",
            error.InvalidImageLocation => "请在代码块或注释外插入图片",
            else => "导入图片失败",
        };
    }

    fn mountImportNotice(self: *View, scope: *ui.Scope, parent: *ui.Node) !void {
        const cx = self.cx;
        const notice = try ui.box(cx, S.row(34, 8), .{});
        errdefer cx.destroyDetached(notice);
        notice.meta.ownership.meta.test_id = "notes.image.import";
        notice.setStyleInline(cx.allocator, .{ .padding = .{ .left = 10, .right = 4 }, .background = S.theme.current().well, .border = .{ .radius = 8 } });
        try S.theme.bindMaterial(cx, scope, notice, "well");
        notice.setDisplay(.none);
        const message = try ui.text(cx, "", S.text(12, 400, S.theme.current().fg_2));
        S.theme.bindInk(message, "fg_2");
        message.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
        message.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
        try notice.appendChild(cx.allocator, message);
        const retry = try ui.widgets.Button(.{ .variant = .ghost, .label = "重试", .on_click = cx.on(View, self, retryImport) }).mount(scope, cx);
        retry.meta.ownership.meta.test_id = "notes.image.retry";
        try notice.appendChild(cx.allocator, retry);
        const cancel_label = try scope.createText("取消", .{});
        const cancel = try ui.widgets.Button(.{ .variant = .ghost, .label = cancel_label, .on_click = cx.on(View, self, cancelImport) }).mount(scope, cx);
        cancel.meta.ownership.meta.test_id = "notes.image.remove";
        try notice.appendChild(cx.allocator, cancel);
        try parent.appendChild(cx.allocator, notice);
        self.import_notice = .{ .root = notice, .message = message, .retry = retry, .cancel_label = cancel_label };
        self.syncImportFeedback();
    }

    fn syncImportFeedback(self: *View) void {
        if (!self.active) return;
        const notice = self.import_notice orelse return;
        const text = switch (self.import_feedback) {
            .idle => "",
            .running => "正在导入图片…",
            .failed => |err| importMessage(err),
        };
        if (text.len != 0 and !std.mem.eql(u8, notice.message.getText().?.content, text)) {
            notice.message.setTextContent(self.cx.allocator, text) catch {};
        }
        notice.cancel_label.set(if (self.import_feedback == .failed) "移除" else "取消");
        notice.retry.setDisplay(if (self.import_feedback == .failed and self.import_input != null and self.import_job == null) .flex else .none);
        notice.root.setDisplay(if (text.len == 0) .none else .flex);
    }

    fn openCreate(self: *View, request: Create) void {
        self.create_request = request;
        self.name_title.set(switch (request) {
            .library => "新建目录",
            .folder => "新建子目录",
            .note => "新建文档",
        });
        self.name_value.set("");
        self.name_error.setDisplay(.none);
        self.name_open.set(true);
        self.focus_name = true;
        self.redraw();
    }

    fn createConfirmed(self: *View) void {
        self.createObject() catch |err| {
            self.name_error.setTextContent(self.cx.allocator, errorText(err)) catch {};
            self.name_error.setDisplay(.flex);
            self.redraw();
            return;
        };
        self.name_open.set(false);
        self.create_request = null;
        self.redraw();
    }

    fn createSubmitted(self: *View, _: []const u8) void {
        self.createConfirmed();
    }

    fn createObject(self: *View) !void {
        const request = self.create_request orelse return;
        const name = self.name_value.peek();
        switch (request) {
            .library => {
                self.directory = .{ .library = try self.store.createLibrary(name) };
                self.tree_preference = true;
                self.layout_dirty = true;
            },
            .folder => |directory| {
                var library = try self.store.loadLibrary(self.cx.allocator, directory.library, .active);
                defer library.deinit();
                const id = try self.store.createFolder(directory.library, directory.folder, name, library.value.revision);
                self.expandDirectoryPath(library.value, directory.folder);
                self.directory = .{ .library = directory.library, .folder = id, .depth = directory.depth + 1 };
            },
            .note => |directory| {
                try self.finishInput();
                try self.flushDraft();
                const key = try self.store.createNote(directory.library, directory.folder, name);
                self.pending = .{ .select_note = key };
            },
        }
        self.tree_dirty = true;
        if (self.key == null) self.body_dirty = true;
    }

    fn showError(self: *View, err: anyerror) void {
        if (self.lease) |lease| {
            if (self.documents.snapshot(lease)) |document| {
                if (document.save_error) |save_error| {
                    if (save_error == err) return self.showSaveError(err);
                }
            } else |_| {}
        }
        self.setBanner(errorText(err), false);
    }

    fn showSaveError(self: *View, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        const operation = switch (self.lock_failure orelse .save) {
            .save => "保存失败",
            .lock => "设为只读失败",
            .unlock => "解除只读失败",
        };
        const text = std.fmt.bufPrint(&buffer, "{s}：{s}", .{ operation, errorText(err) }) catch operation;
        if (self.active) {
            self.setBanner(text, true);
        } else if (self.save_feedback) |report| {
            self.save_notice = true;
            report.call(errorText(err));
        }
    }

    fn resolveSaveFeedback(self: *View) void {
        if (!self.save_notice or self.disposed) return;
        self.save_notice = false;
        if (self.save_feedback) |report| report.call(null);
    }

    fn setBanner(self: *View, text: []const u8, retry: bool) void {
        self.save_banner = retry;
        self.error_text.setTextContent(self.cx.allocator, text) catch {};
        self.banner.setDisplay(.flex);
        self.retry.setDisplay(if (retry) .flex else .none);
        self.redraw();
    }

    fn clearError(self: *View) void {
        self.save_banner = false;
        self.banner.setDisplay(.none);
        self.redraw();
    }

    fn errorText(err: anyerror) []const u8 {
        return switch (err) {
            error.InvalidName => "请输入有效的名称",
            error.NameTooLong => "名称超过长度限制",
            error.NameConflict => "当前位置已存在同名目录",
            error.InputComposition => "请先完成当前输入",
            error.ImportInProgress => "正在导入图片，请等待或取消导入",
            error.ReadOnly => "文档为只读",
            error.DocumentInUse => "文档正在另一窗口编辑",
            error.RevisionChanged => "内容已在另一处更新",
            error.AccessDenied => "请检查笔记目录权限",
            error.NoSpaceLeft => "磁盘空间不足",
            error.RecordTooLarge => "文档超过大小限制",
            error.OrderedNumberLimit => "编号已到上限，可按 Shift＋Enter 直接换行",
            error.OrderedSequenceTooLarge => "连续编号过多，可按 Shift＋Enter 直接换行",
            error.OrderedIndentationUncertain => "无法安全保留嵌套编号，可按 Shift＋Enter 直接换行",
            error.DocumentExportBusy => "正在导出笔记，请稍候",
            error.ExportDestinationExists => "目标路径无法覆盖（可能是符号链接或目录），请选择另一个文件名",
            error.ExportPrivateDestination => "不能导出到应用的私有数据目录",
            error.InvalidHtmlExportName => "请选择一个以 .html 或 .htm 结尾的新文件",
            error.InvalidPdfExportName => "请选择一个以 .pdf 结尾的新文件",
            error.InvalidMarkdownExportName => "请选择一个以 .md 结尾的新文件",
            error.HtmlExportTooLarge, error.PdfPageLimit, error.PdfPrintLimit, error.PdfBlockLimit, error.PdfOutputLimit, error.PdfStructureLimit, error.ExportTooLarge => "导出内容超过限制，未写入文件",
            error.PdfLayoutFailed, error.NativePdfWriteFailed, error.NativePdfUnavailable => "无法生成 PDF，未写入文件",
            error.ClipboardUnavailable => "无法写入剪贴板",
            error.FileNotFound, error.Unavailable => "笔记已移动或删除",
            else => "操作失败，请重试",
        };
    }

    fn handleKey(self: *View, key: ui.events.KeyCode, mods: ui.events.Modifiers) ui.events.EventResult {
        if (!self.active or self.name_open.peek() or self.lock_choice.peek() or self.settings.open.peek() or self.manager.open.peek() or self.image_open.peek()) return .ignored;
        // Directory search owns its native editing and history. Keep the
        // document's existing Cmd+F entry, but never route query keystrokes
        // through background document commands or formatting.
        if (self.cx.focus_manager.getFocused()) |focused| if (focused.isDescendantOf(self.tree)) {
            if (focused.behavior.interaction.a11y) |a11y| if (a11y.editable_text != null and !(key == .f and mods.super and !mods.shift and !mods.ctrl and !mods.alt)) return .ignored;
        };
        if (self.slash_palette) |palette| if (palette.open and palette.match_count > 0 and !mods.super and !mods.ctrl and !mods.alt) {
            if (self.input) |input| if (self.cx.focus_manager.getFocused() == input.input and !input.state.imeIsComposing()) {
                switch (key) {
                    .up => {
                        palette.selected = if (palette.selected == 0) palette.match_count - 1 else palette.selected - 1;
                        self.paintSlashPaletteSelection();
                        return .stop;
                    },
                    .down => {
                        palette.selected = (palette.selected + 1) % palette.match_count;
                        self.paintSlashPaletteSelection();
                        return .stop;
                    },
                    .@"return", .tab => if (!mods.shift) {
                        const spec_index = palette.matches[palette.selected];
                        self.enqueue(.{ .slash_insert = slash_specs[spec_index].kind });
                        return .stop;
                    },
                    .escape => {
                        palette.dismissed_revision = input.state.doc.revision;
                        palette.dismissed_start = palette.query_start;
                        palette.open = false;
                        palette.root.setDisplay(.none);
                        return .stop;
                    },
                    else => {},
                }
            };
        };
        if (self.routeDocumentKey(key, mods)) return .stop;
        if (key == .e and mods.super and !mods.shift and !mods.ctrl and !mods.alt and !self.search_open and self.key != null) {
            self.enqueue(.toggle_reading_mode);
            return .stop;
        }
        if (key == .v and mods.super and !mods.shift and !mods.ctrl and !mods.alt and !self.search_open) {
            if (self.pasteRichMarkdown() or self.pasteImage()) return .stop;
        }
        if (key == .@"return" and mods.super and !mods.shift and !mods.ctrl and !mods.alt and !self.search_open) {
            if (self.input) |input| if (self.cx.focus_manager.getFocused() == input.input and !input.state.imeIsComposing()) {
                if (self.editorImageLine() != null) {
                    self.enqueue(.preview_editor_image);
                    return .stop;
                }
            };
        }
        if (key == .f and mods.super and !mods.shift and !mods.ctrl and !mods.alt) {
            self.enqueue(if (self.search_open) .search else .find_document);
            return .stop;
        }
        const formatting_body = if (self.input) |input|
            self.acceptsNewEdits() and !self.source_mode and !input.state.read_only and !input.state.imeIsComposing() and
                self.cx.focus_manager.getFocused() == input.input
        else
            false;
        if (formatting_body and mods.super and !mods.ctrl and !mods.alt) {
            const action: ?Action = switch (key) {
                .b => if (!mods.shift) .{ .format_inline = .bold } else null,
                .i => if (!mods.shift) .{ .format_inline = .italic } else null,
                .k => if (!mods.shift) .insert_link else null,
                .grave => if (!mods.shift) .{ .format_inline = .code } else null,
                .x => if (mods.shift) .{ .format_inline = .strikethrough } else null,
                .slash => if (!mods.shift) .open_insert_menu else null,
                else => null,
            };
            if (action) |intent| {
                self.enqueue(intent);
                return .stop;
            }
        }
        if (key == .s and mods.super and !mods.shift and !mods.ctrl and !mods.alt) {
            self.retrySave();
            return .stop;
        }
        if (key == .z and mods.super and !mods.ctrl and !mods.alt and !self.search_open and self.input == null and self.lease != null) {
            if (self.title) |title| if (self.cx.focus_manager.getFocused() == title.node) return .ignored;
            self.enqueue(.{ .undo = mods.shift });
            return .stop;
        }
        if (key == .escape and !mods.super and !mods.ctrl and !mods.alt and !mods.shift) {
            if (self.card != .none) {
                if (self.card == .search and self.find_view.input_result.state.imeIsComposing()) return .ignored;
                self.enqueue(.dismiss_card);
                return .stop;
            }
            if (self.search_open and self.search.imeIsComposing()) return .ignored;
            if (self.input) |input| if (input.state.imeIsComposing()) return .ignored;
            if (self.title) |title| if (title.state.imeIsComposing()) return .ignored;
            if (self.workspace_rail_host == null and self.compact == true and self.tree_open) {
                self.enqueue(.toggle_tree);
                return .stop;
            }
            if (self.search_open) {
                self.enqueue(.search_back);
                return .stop;
            }
            if (self.source_mode or self.editing) {
                self.enqueue(if (self.source_mode) .toggle_source else .end_block);
                return .stop;
            }
            if (self.search_origin != null) {
                self.enqueue(.search);
                return .stop;
            }
        }
        return .ignored;
    }

    fn completeNoteHeading(raw: *anyopaque, a: std.mem.Allocator, candidate: NativeTextarea.Projection.HeadingInput) !?[]u8 {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.source_mode or !self.acceptsNewEdits() or !rich_projection.mayCompleteHeading(candidate.source, candidate.caret)) return null;
        const native = (self.input orelse return null).state;
        if (native.doc.revision != candidate.revision or native.read_only or native.imeIsComposing()) return null;
        if (self.syntax_cache.get(candidate.revision)) |tree|
            return rich_projection.completeHeading(a, tree, candidate.source, candidate.caret);
        var checked = markdown_document.keyboardStructure(a, candidate.source, candidate.caret, .heading) catch return null;
        defer checked.deinit();
        return rich_projection.completeHeading(a, &checked, candidate.source, candidate.caret);
    }

    fn routeDocumentKey(self: *View, key: ui.events.KeyCode, mods: ui.events.Modifiers) bool {
        if (self.source_mode or !self.acceptsNewEdits() or mods.super or mods.ctrl or mods.alt) return false;
        if (key != .tab and (key != .@"return" or mods.shift)) return false;
        const input = self.input orelse return false;
        if (self.cx.focus_manager.getFocused() != input.input or input.state.imeIsComposing()) return false;
        if (input.state.read_only) return false;
        if (key != .tab and input.state.cursor.selection() != null) return false;
        const caret = input.state.cursor.offset;
        const source = input.state.getText();
        if (key == .@"return" and self.completeBlockOpening(input.state, source, caret) catch false) return true;
        if (self.syntax_cache.get(input.state.doc.revision)) |tree|
            return self.routeParsedDocumentKey(input.state, tree, source, caret, key, mods, false);

        // An asynchronously pending tree says nothing about current bytes.
        // Only possible structure keys inspect current block syntax here;
        // ordinary typing keeps its original native fast path.
        const markup = key != .tab and rich_projection.mayNeedMarkupReturn(source, caret);
        if (!markup and !rich_projection.mayNeedTableKey(source, caret)) return false;
        var checked = markdown_document.keyboardStructure(self.cx.allocator, source, caret, if (markup) .continue_markup else .table) catch return false;
        defer checked.deinit();
        return self.routeParsedDocumentKey(input.state, &checked, source, caret, key, mods, !markup);
    }

    fn completeBlockOpening(self: *View, input: *NativeTextarea, source: []const u8, caret: usize) !bool {
        if (caret == 0 or caret > source.len or (caret < source.len and source[caret] != '\n' and source[caret] != '\r')) return false;
        const start = if (std.mem.lastIndexOfScalar(u8, source[0..caret], '\n')) |n| n + 1 else 0;
        const raw = source[start..caret];
        const marker = std.mem.trimStart(u8, raw, " ");
        if (raw.len - marker.len > 3) return false;
        const heading = marker.len > 0 and marker.len <= 6 and std.mem.indexOfNone(u8, marker, "#") == null;
        const fence = assets.Fence.opening(raw);
        if (!heading and fence == null) return false;
        var checked: ?markdown_document.Parsed = null;
        defer if (checked) |*parsed| parsed.deinit();
        const tree = self.syntax_cache.get(input.doc.revision) orelse blk: {
            checked = markdown_document.parse(self.cx.allocator, source, .{ .max_bytes = 256 * 1024, .max_scan_steps = 2 * 1024 * 1024 }) catch return false;
            break :blk &checked.?;
        };
        const line = tree.lineAt(caret) orelse return false;
        const descriptor = tree.lines[line];
        const block = tree.nodes[descriptor.block orelse return false];
        if (heading) {
            if (block.kind != .heading or block.content.len() != 0) return false;
            const completion = (try rich_projection.completeHeading(self.cx.allocator, tree, source, caret)) orelse try rich_projection.firstHeadingNumber(self.cx.allocator, tree, source, line, block.heading_level);
            defer self.cx.allocator.free(completion);
            try input.replaceRangeWithSelection(caret, caret, completion, .{ .anchor = caret + completion.len, .head = caret + completion.len });
            return true;
        }
        const authored = if (self.typing_context) |proof| proof.revision == input.doc.revision and proof.index == line and proof.fence_candidate else false;
        if (descriptor.role != .fence_open or block.kind != .fenced_code or (block.syntax.closing != null and !authored)) return false;
        const fence_text = marker[0..fence.?.count];
        const newline = if (std.mem.indexOf(u8, source, "\r\n") != null) "\r\n" else "\n";
        const insert = try std.mem.concat(self.cx.allocator, u8, &.{ newline, newline, fence_text, newline });
        defer self.cx.allocator.free(insert);
        try input.replaceRangeWithSelection(caret, caret, insert, .{ .anchor = caret + newline.len, .head = caret + newline.len });
        return true;
    }

    fn routeParsedDocumentKey(
        self: *View,
        input: *NativeTextarea,
        tree: *const markdown_document.Parsed,
        source: []const u8,
        caret: usize,
        key: ui.events.KeyCode,
        mods: ui.events.Modifiers,
        table_only: bool,
    ) bool {
        if (key == .tab) {
            if (rich_projection.adjacentTableCell(tree, caret, mods.shift)) |range| {
                return self.revealEditorRange(.{ .start = range.start, .end = range.end }, false);
            }
            if (input.cursor.selection() == null) {
                if (rich_projection.tabIndent(self.cx.allocator, tree, source, caret, mods.shift) catch null) |command| {
                    defer command.deinit(self.cx.allocator);
                    applySourceCommand(input, command) catch |err| self.showError(err);
                    return true;
                }
            }
            return false;
        }
        return self.applyParsedReturn(input, tree, source, caret, table_only) catch |err| {
            self.showError(err);
            return true;
        };
    }

    fn applyParsedReturn(self: *View, input: *NativeTextarea, tree: *const markdown_document.Parsed, source: []const u8, caret: usize, table_only: bool) !bool {
        const line = tree.lineAt(caret) orelse return false;
        const a = self.cx.allocator;
        if (rich_projection.tableRow(tree, line) != null) {
            const command = (try rich_projection.appendTableRow(a, tree, source, caret)) orelse return false;
            defer command.deinit(a);
            try applySourceCommand(input, command);
            return true;
        }
        if (table_only) return false;
        if (try rich_projection.enterQuote(a, tree, source, caret)) |command| {
            defer command.deinit(a);
            try applySourceCommand(input, command);
            return true;
        }
        const command = (try rich_projection.enterList(a, tree, source, caret)) orelse return false;
        defer command.deinit(a);
        if (try rich_projection.renumberAfterEnter(a, tree, source, caret, command, @import("text_document.zig").max_edits_per_action - 1)) |planned| {
            var numbered = planned;
            defer numbered.deinit();
            try self.applyNumberedCommand(input, command, numbered.edits);
        } else try applySourceCommand(input, command);
        return true;
    }

    fn applySourceCommand(input: *NativeTextarea, command: rich_projection.SourceCommand) !void {
        try input.replaceRangeWithSelection(command.range.start, command.range.end, command.insert, .{ .anchor = command.caret, .head = command.caret });
    }

    const NumberedCommit = struct {
        view: *View,
        stamp: sessions.Stamp,
        replacements: []const sessions.Replacement,
        before: sessions.Selection,
        after: sessions.Selection,
        landed: ?u64 = null,

        fn run(raw: *anyopaque) anyerror!void {
            const self: *NumberedCommit = @ptrCast(@alignCast(raw));
            const change = try self.view.documents.replaceBodyBatch(self.stamp, self.replacements, self.before, self.after);
            self.landed = change.after.revision;
        }
    };

    fn applyNumberedCommand(self: *View, input: *NativeTextarea, command: rich_projection.SourceCommand, numbered: []const rich_projection.NumberEdits.Edit) !void {
        const lease = self.lease orelse return error.Unavailable;
        const current = try self.documents.state(lease);
        if (current.read_only) return error.ReadOnly;
        if (self.body_generation_seen != current.body_generation or current.body_len != input.doc.totalLength()) return error.RevisionChanged;
        const a = self.cx.allocator;
        const count = 1 + numbered.len;
        const notes = try a.alloc(sessions.Replacement, count);
        defer a.free(notes);
        const native = try a.alloc(NativeTransactions.Replacement, count);
        defer a.free(native);
        notes[0] = .{ .range = .{ .start = command.range.start, .end = command.range.end }, .text = command.insert };
        for (notes[1..], numbered) |*edit, item|
            edit.* = .{ .range = .{ .start = item.range.start, .end = item.range.end }, .text = item.text };
        for (native, notes) |*edit, spec|
            edit.* = .{ .start = spec.range.start, .end = spec.range.end, .text = spec.text };
        var commit: NumberedCommit = .{
            .view = self,
            .stamp = current.stamp,
            .replacements = notes,
            .before = .caret(input.cursor.offset),
            .after = .caret(command.caret),
        };
        // Stage the native layout before canonical commit. Failure in either
        // layer leaves all numbers and the original selection unchanged.
        self.rememberPresentationBatch(input, native);
        try input.applyHistory(native, .{ .anchor = command.caret, .head = command.caret }, &commit, NumberedCommit.run);
        self.clearCodeRanges(input);
        self.afterDocumentChange(commit.landed.?);
    }

    fn keyEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw.?));
        return switch (event) {
            .key_down => |key| self.handleKey(key.key, key.modifiers),
            .mouse_move => blk: {
                if (self.canvas_handle != null and self.active) self.redraw();
                break :blk .ignored;
            },
            else => .ignored,
        };
    }

    fn actionButton(self: *View, scope: *ui.Scope, action: Action, label: []const u8, asset: ?ui.SvgAsset, icon_only: bool, id: []const u8) !*ui.Node {
        const state = try scope.createState(Click, .{ .view = self, .action = action });
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .label = if (icon_only) "" else label,
            .a11y_label = label,
            .icon_asset = asset,
            .icon_only = icon_only,
            .icon_size = @as(f32, 16),
            .base_style = if (icon_only) S.tool() else ui.BoxStyle{},
            .on_click = self.cx.on(Click, state, Click.invoke),
        }).mount(scope, self.cx);
        button.meta.ownership.meta.test_id = id;
        return button;
    }

    fn mountModal(self: *View) !void {
        const cx = self.cx;
        const scope = self.scope;
        const modal = try ui.widgets.Modal(.{
            .open = self.name_open,
            .title = self.name_title,
            .width = @as(f32, 352),
            .managed_focus = false,
            .close_on_overlay = false,
            .enter_transition = .scale_fade,
            .exit_transition = .scale_fade,
        }).mount(scope, cx);
        modal.overlay.meta.ownership.meta.test_id = "notes.directory.overlay";
        if (!modal.portaled) try self.root.appendChild(cx.allocator, modal.overlay);
        _ = try scoped_modal.bind(cx, scope, modal, .{ .owner = .{ .node = self.root } });
        const form = try ui.box(cx, S.stack(12), .{});
        try modal.body.appendChild(cx.allocator, form);
        const name = try ui.widgets.Input(.{
            .value = self.name_value,
            .placeholder = "名称",
            .on_submit = cx.on(View, self, createSubmitted),
        }).mountResult(scope, cx);
        self.name_input = name.input_container;
        self.name_input.meta.ownership.meta.test_id = "notes.directory.name";
        try form.appendChild(cx.allocator, name.node);
        self.name_error = try ui.text(cx, "", S.text(12, 400, S.theme.current().warn_ink));
        self.name_error.setDisplay(.none);
        try form.appendChild(cx.allocator, self.name_error);
        const actions = try ui.hstack(cx, .{ .width = .fill(), .justify = .end, .flex_shrink = 0 }, .{});
        try form.appendChild(cx.allocator, actions);
        const button = try ui.widgets.Button(.{ .label = "新建", .on_click = cx.on(View, self, createConfirmed) }).mount(scope, cx);
        button.meta.ownership.meta.test_id = "notes.directory.confirm";
        try actions.appendChild(cx.allocator, button);
    }

    fn mountLockChoice(self: *View) !void {
        const cx = self.cx;
        const scope = self.scope;
        const modal = try ui.widgets.Modal(.{
            .open = self.lock_choice,
            .title = "设为只读",
            .width = @as(f32, 420),
            .managed_focus = false,
            .background = S.theme.current().overlay,
            .close_on_overlay = false,
            .enter_transition = .scale_fade,
            .exit_transition = .scale_fade,
        }).mount(scope, cx);
        modal.dialog.meta.ownership.meta.test_id = "notes.read-only.import-choice";
        modal.dialog.setStyleInline(cx.allocator, .{ .border = .{ .radius = S.theme.radius.dialog } });
        // The dialog keeps its mount-time fill, so publications repaint it here.
        try scope.createEffect(.{ .dialog = modal.dialog, .publication = try cx.themeSignal(scope) }, struct {
            fn paint(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.dialog.setBackground(S.theme.current().overlay);
            }
        }.paint);
        if (!modal.portaled) try self.root.appendChild(cx.allocator, modal.overlay);
        _ = try scoped_modal.bind(cx, scope, modal, .{ .owner = .{ .node = self.root } });
        modal.body.setStyleInline(cx.allocator, .{ .padding = ui.Padding.all(24), .gap = 16 });
        const message = try ui.text(cx, "这篇笔记有尚未完成的图片导入。", S.text(14, 400, S.theme.current().fg_2));
        S.theme.bindInk(message, "fg_2");
        try modal.body.appendChild(cx.allocator, message);
        const actions = try ui.box(cx, S.row(34, 8), .{});
        actions.setStyleInline(cx.allocator, .{ .justify = .end });
        try actions.appendChild(cx.allocator, try self.actionButton(scope, .cancel_import_and_lock, "取消导入并设为只读", null, false, "notes.read-only.cancel-import"));
        const wait = try scope.createState(Click, .{ .view = self, .action = .wait_to_lock });
        const wait_button = try ui.widgets.Button(.{ .label = "等待导入", .on_click = cx.on(Click, wait, Click.invoke) }).mount(scope, cx);
        wait_button.meta.ownership.meta.test_id = "notes.read-only.wait-import";
        try actions.appendChild(cx.allocator, wait_button);
        try modal.body.appendChild(cx.allocator, actions);
    }

    fn prepareClose(raw: *anyopaque) !void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.title_invalid) return error.InvalidName;
        if (self.import_waiting_for_editor) return error.ImportInProgress;
        if (self.settings.open.peek()) try self.settings.commit();
        self.web_ime_composing = false;
        self.flushWebDraftSync();
        if (self.disposed) return;
        if (self.active_local) |local| {
            if (local.dirty) {
                if (local.read_only) return error.FileReadOnly;
                try self.saveActiveLocal(false);
            }
        }
        if (self.input) |input| if (input.state.imeIsComposing()) input.state.cancelImeComposition();
        if (self.title) |title| if (title.state.imeIsComposing()) title.state.cancelImeComposition();
        try self.finishInput();
        try self.settleSave();
        self.documents.flushOwner(self.owner) catch |err| {
            if (err == error.ImportInProgress) self.showError(err) else self.showSaveError(err);
            return err;
        };
        self.resolveSaveFeedback();
        self.cancelSaveTimer();
    }

    fn update(raw: *anyopaque, value: contract.ContentUpdate) !void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.owner.eql(value.owner)) return error.StaleSession;
        self.tree_dirty = true;
        self.redraw();
    }

    fn focusChanged(raw: *anyopaque, focused: bool) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (focused and !self.disposed and self.active_local != null) {
            self.checkActiveLocalDiskChange();
        }
    }

    fn setWorkspaceRailHost(raw: *anyopaque, requested: ?*ui.Node) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed) return false;
        const host = if (self.floating_header != null or self.web_editor != null) null else requested;
        if (self.workspace_rail_host == host) return false;
        const a = self.cx.allocator;
        if (host) |slot| {
            slot.appendChild(a, self.tree) catch |err| {
                self.showError(err);
                return false;
            };
        } else self.root.insertChildBefore(a, self.tree, self.main) catch |err| {
            self.showError(err);
            return false;
        };
        self.workspace_rail_host = host;
        if (host == null and self.tree_header.expanded) self.tree_header.setExpanded(false);
        self.tree_filter_dirty = true;
        self.tree.behavior.events.capture_context = if (host != null) self else null;
        self.tree.behavior.events.on_event_capture = if (host != null) railEvent else null;
        self.tree_geometry_refresh = true;
        self.layout_dirty = true;
        self.redraw();
        return true;
    }

    fn railEvent(event: ui.events.Event, raw: ?*anyopaque) ui.events.EventResult {
        const self: *View = @ptrCast(@alignCast(raw.?));
        if (self.name_open.peek() or self.lock_choice.peek() or self.manager.open.peek() or self.image_open.peek()) return .stop;
        return keyEvent(event, raw);
    }

    /// The shell's title-bar control toggles whichever rail owns the column, so
    /// this rail lends its own wording and shortcut instead of a second button.
    fn workspaceRailToggleLabel(raw: *anyopaque, shown: bool) []const u8 {
        const self: *View = @ptrCast(@alignCast(raw));
        _ = self;
        return if (shown) "收起目录" else "展开目录";
    }

    /// Same action the rail's own toggle and ⌥⌘B perform. The shell calls this
    /// for the title-bar control while this rail owns the column.
    fn toggleWorkspaceRail(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed or !self.active) return;
        self.enqueue(.toggle_tree);
    }

    fn workspaceRailToggleNode(raw: *anyopaque) ?*ui.Node {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed or self.workspace_rail_host == null or self.tree.style.display == .none or self.toggle.style.display == .none) return null;
        return self.toggle;
    }

    fn workspaceRailOpen(raw: *anyopaque) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed) return false;
        return if (self.web_editor != null) self.web_sidebar_open else self.tree_open;
    }

    fn usesSplitCards(raw: *anyopaque) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed) return false;
        return self.web_editor != null and self.floating_header == null;
    }

    fn presentationChanged(raw: *anyopaque, value: contract.ContentPresentation) void {
        const self: *View = @ptrCast(@alignCast(raw));
        const visible = value == .active;
        if (self.disposed or self.active == visible) return;
        self.active = visible;
        if (!visible) _ = setWorkspaceRailHost(self, null);
        self.search.setActive(self.active and self.search_open);
        if (self.active) {
            self.tree_dirty = true;
            if (self.key == null and self.directory == null) self.restore_pending = true;
            self.tree_geometry_refresh = true;
            self.syncLockState();
            self.syncImportFeedback();
            if (self.active_local != null) {
                self.checkActiveLocalDiskChange();
            } else if (self.lease) |lease| if (self.documents.snapshot(lease)) |document| {
                if (document.save_error) |err| self.showSaveError(err) else if (self.save_banner) self.clearError();
                if (self.body_generation_seen != document.body_generation) {
                    self.editing = self.input != null;
                    self.body_dirty = true;
                }
            } else |_| {} else if (self.key) |key| {
                if (self.store.loadNote(self.cx.allocator, key, .active)) |record| {
                    var note = record;
                    defer note.deinit();
                    if (self.read_revision_seen != note.value.revision) self.body_dirty = true;
                } else |err| {
                    if (err == error.Unavailable or err == error.FileNotFound) self.clearDocument();
                    self.showError(err);
                }
            }
            self.redraw();
        } else {
            if (self.web_editor != null) {
                self.flushWebDraftIfDirty();
                if (self.disposed) return;
                if (self.web_editor) |web| web.hide();
            }
            if (self.web_sidebar_editor) |sw| sw.hide();
            self.showCard(.none);
            self.cancelImagePoll();
            self.suspendSyntax();
            if (self.cx.focus_manager.getFocused()) |focused| {
                if (focused == self.root or focused.isDescendantOf(self.root)) {
                    self.presentation_focus = self.cx.node_registry.handleFor(focused);
                    self.cx.setFocus(null);
                }
            }
            self.name_open.set(false);
            self.lock_choice.set(false);
            self.cancelImagePicker();
            self.cancelExportPicker();
            self.settings.dismiss();
            self.manager.dismiss();
            self.clearEditorImage();
            self.closeImageViewer();
            for (self.tree_actions.items) |entry| {
                entry.hovered = false;
                if (entry.menu.open.peek()) entry.menu.open.set(false);
            }
            for (self.images.items) |image| image.pause();
        }
    }

    fn unmount(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        self.closeImageViewer();
        self.dispose();
    }

    fn focusDocument(self: *View) void {
        if (self.search_open) return self.search.focus();
        if (self.web_editor) |web| {
            self.cx.clearFocus();
            if (!web.focus()) {
                self.web_focus_requested = true;
                self.redraw();
            } else {
                self.web_focus_requested = false;
            }
            return;
        }
        self.cx.setFocus(if (self.input) |input| input.input else self.root);
    }

    fn settingsChanged(self: *View) void {
        self.tree_dirty = true;
        self.updateBreadcrumb() catch {};
        self.redraw();
    }

    fn dispose(self: *View) void {
        if (self.disposed) return;
        _ = setWorkspaceRailHost(self, null);
        self.setFloatingHeader(null);
        self.disposed = true;
        self.cancelImagePicker();
        self.cancelExportPicker();
        if (self.export_job) |job| job.deinit(true);
        self.export_job = null;
        if (self.export_bubble) |bubble| {
            bubble.deinit();
            self.export_bubble = null;
        }
        if (self.last_export_destination) |old| {
            self.cx.allocator.free(old);
            self.last_export_destination = null;
        }
        self.cancelImagePoll();
        self.clearSyntax();
        self.cancelSaveTimer();
        self.settleSave() catch {};
        self.clearEditorImage();
        if (self.import_timer) |timer| self.cx.clearTimer(timer);
        if (self.import_ticket) |ticket| self.documents.cancelImport(ticket) catch {};
        if (self.import_job) |job| {
            job.deinit(self.cx.allocator);
        }
        self.clearImportInput();
        self.resetImageCache();
        self.viewport_images.deinit(self.cx.allocator);
        self.find_model.deinit();
        self.tree_actions.deinit(self.cx.allocator);
        if (self.tree_metadata) |metadata| metadata.deinit(self.cx.allocator);
        self.tree_metadata = null;
        self.folded_codes.deinit(self.cx.allocator);
        self.unwrapped_codes.deinit(self.cx.allocator);
        self.code_headers.deinit(self.cx.allocator);
        self.pending_presentation.changes.deinit(self.cx.allocator);
        self.collapsed_branches.deinit(self.cx.allocator);
        self.images.deinit(self.cx.allocator);
        self.line_images.deinit(self.cx.allocator);
        if (self.web_editor) |web| {
            web.destroy();
            self.web_editor = null;
        }
        if (self.web_sidebar_editor) |sw| {
            sw.destroy();
            self.web_sidebar_editor = null;
        }
        self.clearWebOutline();
        self.web_outline.deinit(self.cx.allocator);
        self.freeActiveLocal();
        self.cx.removeAfterLayoutHook(self);
        self.documents.releaseOwner(self.owner) catch |err| std.log.warn("notes release: {s}", .{@errorName(err)});
    }

    fn flushWebDraftIfDirty(self: *View) void {
        if (!self.web_dirty_pending) return;
        self.flushWebDraftSync();
    }

    fn flushWebDraftSync(self: *View) void {
        const web = self.web_editor orelse return;
        if (self.web_ime_composing or self.flushing_web) return;
        self.flushing_web = true;
        defer self.flushing_web = false;
        if (web.flushSync(150)) {
            self.web_dirty_pending = false;
        }
    }

    fn clearWebOutline(self: *View) void {
        for (self.web_outline.items) |item| item.deinit(self.cx.allocator);
        self.web_outline.clearRetainingCapacity();
    }

    fn syncWebDocumentContent(self: *View, mode: BodyMode, text: []const u8) !void {
        const web = self.web_editor orelse return;
        const effective_ro = mode.read_only or self.reading_mode;
        const generation: u64 = if (self.lease) |lease|
            (if (self.documents.state(lease)) |st| st.body_generation else |_| 0)
        else
            (self.read_revision_seen orelse 0);

        if (!std.meta.eql(self.web_loaded_key, @as(?model.NoteKey, mode.key)) or
            self.web_loaded_generation != generation)
        {
            self.web_doc_session_id +%= 1;
            if (self.web_doc_session_id == 0) self.web_doc_session_id = 1;
            const lib_hex = std.fmt.bytesToHex(mode.key.library_id.bytes, .lower);
            const note_hex = std.fmt.bytesToHex(mode.key.note_id.bytes, .lower);
            var key_buf: [65]u8 = undefined;
            const key_str = std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ &lib_hex, &note_hex }) catch &note_hex;
            const is_local = self.active_local != null;
            const doc_title: []const u8 = if (self.active_local) |local|
                local.title
            else if (self.lease) |lease|
                (if (self.documents.state(lease)) |st| st.title else |_| "")
            else
                (if (self.title_value) |tv| tv.peek() else "");
            const ts: model.Timestamps = if (self.active_local) |local|
                .{ .created_at = null, .updated_at = local_files.timestampMsFromNs(local.stamp.mtime_ns) }
            else if (self.lease) |lease|
                (if (self.documents.state(lease)) |st| st.timestamps else |_| .{ .created_at = null, .updated_at = 0 })
            else
                (self.timestamps_seen orelse .{ .created_at = null, .updated_at = 0 });
            try web.loadDocument(.{
                .doc_session_id = self.web_doc_session_id,
                .note_key = key_str,
                .library_id = &lib_hex,
                .revision_token = generation,
                .markdown = text,
                .read_only = effective_ro,
                .mode = if (mode.source) "source" else "rich",
                .heading_numbering = S.theme.notesPreferences().heading_numbering,
                .compact = self.compact == true,
                .title = doc_title,
                .created_at = ts.created_at,
                .updated_at = ts.updated_at,
                .can_lock = mode.can_lock,
                .floating = self.floating_header != null,
                .doc_kind = if (is_local) "local_file" else "note",
                .file_path = if (self.active_local) |local| local.file_path else null,
            });
            if (self.active_local) |local| {
                self.pushWebSaveStatus(if (local.dirty) "dirty" else "clean");
                if (local.conflict) {
                    self.pushWebConflictBanner("磁盘上的文件已被外部修改，请选择重新加载或覆盖保存");
                } else {
                    self.clearWebConflictBanner();
                }
            } else {
                self.clearWebConflictBanner();
            }
            self.web_loaded_key = mode.key;
            self.web_loaded_generation = generation;
            self.web_loaded_read_only = effective_ro;
            self.web_loaded_source = mode.source;
            self.web_active_code = false;
            self.web_dirty_pending = false;
            if (self.web_sidebar_editor) |sw| {
                sw.execCommand("set_active_note_key", key_str) catch {};
            }
        } else if (self.web_loaded_read_only != effective_ro or self.web_loaded_source != mode.source) {
            try web.setMode(.{
                .mode = if (mode.source) "source" else "rich",
                .read_only = effective_ro,
                .compact = self.compact == true,
            });
            self.web_loaded_read_only = effective_ro;
            self.web_loaded_source = mode.source;
        }
    }

    fn syncWebCardsBackdrop(self: *View) void {
        const is_floating = self.floating_header != null;
        const dual = self.web_editor != null and !is_floating;
        if (self.root.style.overflow_hidden != !dual) {
            self.root.style.overflow_hidden = !dual;
            self.root.markLayoutDirty();
        }
        const backdrop = self.web_cards_backdrop orelse return;
        const want_backdrop: @TypeOf(backdrop.style.display) = if (dual) .flex else .none;
        if (backdrop.style.display != want_backdrop) backdrop.setDisplay(want_backdrop);
        if (!dual) return;
        const gap = S.shell_styles.layoutMetrics().gap;
        if (backdrop.style.gap != gap) backdrop.setStyle(self.cx.allocator, .gap, gap);
        const tokens = S.theme.widgetTheme(S.theme.currentName());
        if (self.web_sidebar_card) |side| {
            if (side.meta.ownership.meta.component_name != null) {
                side.meta.ownership.meta.component_name = null;
                side.invalidateTreeStructure();
            }
            const show_side = self.web_sidebar_open and !self.web_sidebar_overlay;
            const want_side: @TypeOf(side.style.display) = if (show_side) .flex else .none;
            if (side.style.display != want_side) side.setDisplay(want_side);
            if (show_side) {
                const side_w = std.math.clamp(self.web_sidebar_width, 200, 360);
                const side_recipe = S.shell_styles.sidebar(tokens);
                side.setStyleInline(self.cx.allocator, .{
                    .width = .{ .px = side_w },
                    .background = side_recipe.background,
                    .border = side_recipe.border,
                    .outline = side_recipe.outline,
                    .shape = side_recipe.shape,
                    .shadow = side_recipe.shadow,
                    .inset_shadow = side_recipe.inset_shadow,
                    .hit_behavior = .pass_through,
                });
                S.shell_styles.applyGlass(self.cx.allocator, side, side_recipe.glass);
            }
        }
        if (self.web_content_card) |content| {
            if (content.meta.ownership.meta.component_name != null) {
                content.meta.ownership.meta.component_name = null;
                content.invalidateTreeStructure();
            }
            const pane_recipe = S.shell_styles.pane(tokens);
            content.setStyleInline(self.cx.allocator, .{
                .background = pane_recipe.background,
                .border = pane_recipe.border,
                .outline = pane_recipe.outline,
                .shape = pane_recipe.shape,
                .shadow = pane_recipe.shadow,
                .inset_shadow = pane_recipe.inset_shadow,
                .hit_behavior = .pass_through,
            });
            S.shell_styles.applyGlass(self.cx.allocator, content, pane_recipe.glass);
        }
    }

    fn buildWebThemeOptions(self: *View, compact: bool, sidebar_only: bool) web_editor_mod.ThemeOptions {
        const is_floating = !sidebar_only and self.floating_header != null;
        return @import("web_theme.zig").build(.{
            .compact = compact,
            .is_floating = is_floating,
            .sidebar_only = sidebar_only,
            .floating_sidebar_open = is_floating and self.floating_sidebar_open,
            .dual_cards = !is_floating and !sidebar_only,
            .host_rail = !is_floating and !sidebar_only,
        });
    }

    fn setFloatingSidebarOpenImpl(self: *View, open: bool) void {
        const next = open and self.floating_header != null;
        if (self.floating_sidebar_open == next) return;
        self.floating_sidebar_open = next;
        if (self.web_editor) |web| {
            web.execCommand("set_floating_sidebar_active", if (next) "true" else "false") catch {};
        }
        if (next) {
            self.web_sidebar_workspace_dirty = true;
            self.web_sidebar_theme_dirty = true;
        } else if (self.web_sidebar_editor) |sw| {
            sw.releaseFocus();
        }
        self.redraw();
    }

    fn syncWebEditor(self: *View, compact: bool) void {
        const web = self.web_editor orelse return;
        const slot = self.web_slot orelse return;
        const win_host = PluginWindowHost.forCx(self.cx) orelse {
            web.detach();
            if (self.web_sidebar_editor) |sw| sw.detach();
            return;
        };
        const is_floating = self.floating_header != null;
        const mat = S.theme.materialParameters();
        const surface_style = S.theme.surfaceStyle();
        const density = S.theme.density();
        const window_active = S.theme.windowActive();
        const high_contrast = ui.a11y.preferences.increaseContrast();
        if (self.web_theme_version != self.cx.theme_version or
            self.web_notes_prefs_version != S.theme.notesPreferencesVersion() or
            self.web_theme_compact != compact or
            self.web_theme_density != density or
            self.web_theme_window_active != window_active or
            self.web_bg_floating != is_floating or
            self.web_material_transparency != mat.transparency or
            self.web_material_blur != mat.blur or
            self.web_surface_style != surface_style or
            self.web_increase_contrast != high_contrast)
        {
            self.syncWebCardsBackdrop();
            web.setBackground(ui.Color.TRANSPARENT);
            web.setTheme(self.buildWebThemeOptions(compact, false)) catch {};
            self.web_sidebar_theme_dirty = true;
            self.web_theme_version = self.cx.theme_version;
            self.web_notes_prefs_version = S.theme.notesPreferencesVersion();
            self.web_theme_compact = compact;
            self.web_theme_density = density;
            self.web_theme_window_active = window_active;
            self.web_bg_floating = is_floating;
            self.web_material_transparency = mat.transparency;
            self.web_material_blur = mat.blur;
            self.web_surface_style = surface_style;
            self.web_increase_contrast = high_contrast;
        }
        if (self.web_workspace_dirty and self.active) {
            self.pushWebWorkspaceState();
        }
        const floating_root: ?*ui.Node = if (self.floating_header) |fh| fh.panel_root else null;
        const floating_sidebar_root: ?*ui.Node = if (self.floating_header) |fh| fh.sidebar_root else null;
        const compact_actions: ?*const ui.Node = if (self.floating_header) |fh| fh.compact_actions else null;
        const extra_occlusions = [_]?*const ui.Node{
            compact_actions,
            floating_sidebar_root,
        };
        const visible = self.active;
        const mounted = win_host.syncNotesWebSurface(.{
            .owner = self.owner,
            .surface = web,
            .slot = slot,
            .floating_root = floating_root,
            .extra_occlusions = &extra_occlusions,
            .motion = if (floating_root != null) self.floating_motion else .{},
            .visible = visible,
            .z_rank = if (floating_root != null) 1 else 0,
            .focus_entered = onWebFocusEntered,
            .focus_exited = onWebFocusExited,
            .left_press = onWebLeftPress,
            .input_context = self,
        });
        if (mounted and visible and self.web_focus_requested) {
            if (web.focus()) self.web_focus_requested = false;
        }

        const sidebar_slot: ?*ui.Node = if (self.floating_header) |fh| fh.sidebar_slot else null;
        const sidebar_animating = self.floating_sidebar_motion.active != 0;
        const want_sidebar_web = is_floating and visible and (self.floating_sidebar_open or sidebar_animating) and
            floating_sidebar_root != null and sidebar_slot != null and
            floating_sidebar_root.?.isDisplayedInTree();
        if (want_sidebar_web) {
            if (self.web_sidebar_editor == null and self.floating_sidebar_open and win_host.native_web_surface) {
                if (web_editor_mod.Surface.create(self.cx.allocator, self.store, View.onWebSidebarEvent, self)) |sw| {
                    self.web_sidebar_editor = sw;
                    self.web_sidebar_ready_seen = false;
                    self.web_sidebar_theme_dirty = true;
                    self.web_sidebar_workspace_dirty = true;
                } else |_| {}
            }
            if (self.web_sidebar_editor) |sw| {
                if (self.web_sidebar_theme_dirty) {
                    sw.setBackground(ui.Color.TRANSPARENT);
                    sw.setTheme(self.buildWebThemeOptions(compact, true)) catch {};
                    self.web_sidebar_theme_dirty = false;
                }
                if (self.web_sidebar_workspace_dirty) {
                    self.pushWebWorkspaceStateTo(sw, true);
                    self.web_sidebar_workspace_dirty = false;
                }
                const sidebar_grip: ?*const ui.Node = if (self.floating_header) |fh| fh.sidebar_grip else null;
                const sidebar_occlusions = [_]?*const ui.Node{sidebar_grip};
                _ = win_host.syncNotesWebSurface(.{
                    .owner = self.owner,
                    .surface = sw,
                    .slot = sidebar_slot.?,
                    .floating_root = floating_sidebar_root.?,
                    .extra_occlusions = &sidebar_occlusions,
                    .motion = self.floating_sidebar_motion,
                    .visible = true,
                    .input_enabled = self.floating_sidebar_open,
                    .z_rank = 2,
                    .focus_entered = onWebFocusEntered,
                    .focus_exited = onWebSidebarFocusExited,
                    .left_press = onWebLeftPress,
                    .input_context = self,
                });
            }
        } else if (self.web_sidebar_editor) |sw| {
            sw.hide();
        }
    }

    fn pushWebWorkspaceState(self: *View) void {
        if (self.web_editor) |web| {
            self.pushWebWorkspaceStateTo(web, false);
        }
        self.web_workspace_dirty = false;
        if (self.web_sidebar_editor) |sw| {
            if (self.floating_header != null and self.floating_sidebar_open and self.active) {
                self.pushWebWorkspaceStateTo(sw, true);
                self.web_sidebar_workspace_dirty = false;
            } else {
                self.web_sidebar_workspace_dirty = true;
            }
        } else {
            self.web_sidebar_workspace_dirty = true;
        }
    }

    fn pushWebWorkspaceStateTo(self: *View, web: *web_editor_mod.Surface, sidebar_only: bool) void {
        var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("workspace_state") catch return;
        jw.objectField("max_folder_depth") catch return;
        jw.write(model.max_folder_depth) catch return;
        jw.objectField("sidebar_only") catch return;
        jw.write(sidebar_only) catch return;
        jw.objectField("floating") catch return;
        jw.write(!sidebar_only and self.floating_header != null) catch return;
        jw.objectField("floating_sidebar_open") catch return;
        jw.write(!sidebar_only and self.floating_header != null and self.floating_sidebar_open) catch return;
        jw.objectField("active_note_key") catch return;
        if (self.key) |k| {
            const lh = std.fmt.bytesToHex(k.library_id.bytes, .lower);
            const nh = std.fmt.bytesToHex(k.note_id.bytes, .lower);
            const key_str = std.fmt.allocPrint(a, "{s}:{s}", .{ &lh, &nh }) catch return;
            jw.write(key_str) catch return;
        } else {
            jw.write(null) catch return;
        }
        jw.objectField("libraries") catch return;
        jw.beginArray() catch return;

        // Emit the persistent virtual「本地目录」library first.
        if (self.store.loadLocalLibraryState(a)) |local_parsed| {
            defer local_parsed.deinit();
            const ls = local_parsed.value;
            const local_lh = local_files.libraryIdHex();
            jw.beginObject() catch return;
            jw.objectField("id") catch return;
            jw.write(&local_lh) catch return;
            jw.objectField("name") catch return;
            jw.write(local_files.library_name) catch return;
            jw.objectField("virtual_kind") catch return;
            jw.write("local_files") catch return;
            jw.objectField("revision") catch return;
            jw.write(ls.revision) catch return;
            jw.objectField("ai_readable") catch return;
            jw.write(ls.ai_readable) catch return;
            jw.objectField("ai_writable") catch return;
            jw.write(ls.ai_writable) catch return;
            jw.objectField("folders") catch return;
            jw.beginArray() catch return;
            jw.endArray() catch return;
            jw.objectField("notes") catch return;
            jw.beginArray() catch return;
            var title_buf: [model.max_title * 4]u8 = undefined;
            for (ls.entries) |entry| {
                const nh = std.fmt.bytesToHex(entry.id.bytes, .lower);
                const is_active = if (self.active_local) |l| l.note_id.eql(entry.id) else false;
                var missing = false;
                var read_only = false;
                if (is_active) {
                    read_only = self.active_local.?.read_only;
                } else {
                    const parent_path = std.fs.path.dirname(entry.path) orelse "/";
                    const base = std.fs.path.basename(entry.path);
                    if (std.Io.Dir.openDirAbsolute(self.store.io, parent_path, .{})) |parent_const| {
                        var parent = parent_const;
                        defer parent.close(self.store.io);
                        if (parent.statFile(self.store.io, base, .{ .follow_symlinks = true })) |_| {} else |_| {
                            missing = true;
                        }
                    } else |_| {
                        missing = true;
                    }
                }
                jw.beginObject() catch return;
                jw.objectField("id") catch return;
                jw.write(&nh) catch return;
                jw.objectField("library_id") catch return;
                jw.write(&local_lh) catch return;
                jw.objectField("folder_id") catch return;
                jw.write(null) catch return;
                jw.objectField("title") catch return;
                jw.write(local_files.titleFromPath(entry.path, &title_buf)) catch return;
                jw.objectField("file_path") catch return;
                jw.write(entry.path) catch return;
                jw.objectField("read_only") catch return;
                jw.write(read_only) catch return;
                jw.objectField("missing") catch return;
                jw.write(missing) catch return;
                jw.objectField("updated_at") catch return;
                jw.write(entry.last_opened_at) catch return;
                jw.endObject() catch return;
            }
            jw.endArray() catch return;
            jw.endObject() catch return;
        } else |_| {}

        const lib_ids = self.store.listLibraryIds(a, .active) catch return;
        for (lib_ids) |lid| {
            var parsed = self.store.loadLibrary(a, lid, .active) catch continue;
            defer parsed.deinit();
            const lib = parsed.value;
            const lh = std.fmt.bytesToHex(lib.id.bytes, .lower);

            jw.beginObject() catch return;
            jw.objectField("id") catch return;
            jw.write(&lh) catch return;
            jw.objectField("name") catch return;
            jw.write(lib.name) catch return;
            jw.objectField("revision") catch return;
            jw.write(lib.revision) catch return;
            jw.objectField("ai_readable") catch return;
            jw.write(lib.ai_readable) catch return;
            jw.objectField("ai_writable") catch return;
            jw.write(lib.ai_writable) catch return;

            jw.objectField("folders") catch return;
            jw.beginArray() catch return;
            for (lib.folders) |folder| {
                if (!lib.folderVisible(folder.id)) continue;
                const fh = std.fmt.bytesToHex(folder.id.bytes, .lower);
                jw.beginObject() catch return;
                jw.objectField("id") catch return;
                jw.write(&fh) catch return;
                jw.objectField("parent_id") catch return;
                if (folder.parent_id) |pid| {
                    const ph = std.fmt.bytesToHex(pid.bytes, .lower);
                    jw.write(&ph) catch return;
                } else {
                    jw.write(null) catch return;
                }
                jw.objectField("name") catch return;
                jw.write(folder.name) catch return;
                jw.objectField("depth") catch return;
                jw.write(lib.folderDepth(folder.id) orelse 1) catch return;
                jw.endObject() catch return;
            }
            jw.endArray() catch return;

            jw.objectField("notes") catch return;
            jw.beginArray() catch return;
            const summaries = self.store.listNoteSummaries(a, lid, .active) catch &.{};
            const live_state = if (self.lease) |lease| (self.documents.state(lease) catch null) else null;
            for (summaries) |s| {
                if (s.deleted_at != null or !lib.folderVisible(s.folder_id)) continue;
                const is_active_live = if (self.key) |k| k.library_id.eql(lid) and k.note_id.eql(s.id) else false;
                const note_title = if (is_active_live) (if (live_state) |ls| ls.title else s.title) else s.title;
                const note_ro = if (is_active_live) (if (live_state) |ls| ls.read_only else s.read_only) else s.read_only;
                const nh = std.fmt.bytesToHex(s.id.bytes, .lower);
                jw.beginObject() catch return;
                jw.objectField("id") catch return;
                jw.write(&nh) catch return;
                jw.objectField("library_id") catch return;
                jw.write(&lh) catch return;
                jw.objectField("folder_id") catch return;
                if (s.folder_id) |fid| {
                    const fh = std.fmt.bytesToHex(fid.bytes, .lower);
                    jw.write(&fh) catch return;
                } else {
                    jw.write(null) catch return;
                }
                jw.objectField("title") catch return;
                jw.write(note_title) catch return;
                jw.objectField("read_only") catch return;
                jw.write(note_ro) catch return;
                jw.objectField("updated_at") catch return;
                jw.write(s.updated_at) catch return;
                jw.endObject() catch return;
            }
            jw.endArray() catch return;
            jw.endObject() catch return;
        }
        jw.endArray() catch return;
        jw.endObject() catch return;

        web.sendRawJson(out.written()) catch return;
    }

    fn pushWebSearchResults(self: *View, query_text: []const u8) void {
        if (self.web_editor == null and self.web_sidebar_editor == null) return;
        var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("search_results") catch return;
        jw.objectField("query") catch return;
        jw.write(query_text) catch return;
        jw.objectField("hits") catch return;
        jw.beginArray() catch return;

        const trimmed = std.mem.trim(u8, query_text, " \t\r\n");
        if (trimmed.len > 0) {
            const q = queries.Queries{ .store = self.store };
            if (q.search(a, .user, .{ .query = trimmed, .limit = 20 }, null)) |checked| {
                for (checked.value.entries) |hit| {
                    const lh = std.fmt.bytesToHex(hit.library_id.bytes, .lower);
                    const nh = std.fmt.bytesToHex(hit.note_id.bytes, .lower);
                    jw.beginObject() catch return;
                    jw.objectField("library_id") catch return;
                    jw.write(&lh) catch return;
                    jw.objectField("note_id") catch return;
                    jw.write(&nh) catch return;
                    jw.objectField("title") catch return;
                    jw.write(hit.title) catch return;
                    jw.objectField("excerpt") catch return;
                    jw.write(hit.excerpt) catch return;
                    jw.objectField("start_byte") catch return;
                    jw.write(hit.start_byte) catch return;
                    jw.objectField("end_byte") catch return;
                    jw.write(hit.end_byte) catch return;
                    jw.endObject() catch return;
                }
            } else |_| {}
        }
        jw.endArray() catch return;
        jw.endObject() catch return;
        if (self.web_editor) |web| web.sendRawJson(out.written()) catch {};
        if (self.web_sidebar_editor) |sw| {
            if (self.floating_header != null and self.floating_sidebar_open) sw.sendRawJson(out.written()) catch {};
        }
    }

    fn pushWebNoteVersions(self: *View, key: model.NoteKey) void {
        const web = self.web_editor orelse return;
        if (local_files.isLocalLibrary(key.library_id)) return;
        var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const versions = self.store.listNoteVersions(a, key) catch |err| {
            self.postWebToast(@errorName(err), true);
            return;
        };
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        const nh = std.fmt.bytesToHex(key.note_id.bytes, .lower);
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("note_versions") catch return;
        jw.objectField("note_id") catch return;
        jw.write(&nh) catch return;
        jw.objectField("versions") catch return;
        jw.beginArray() catch return;
        for (versions) |v| {
            jw.beginObject() catch return;
            jw.objectField("id") catch return;
            jw.write(&v.id) catch return;
            jw.objectField("version_number") catch return;
            jw.write(v.version_number) catch return;
            jw.objectField("label") catch return;
            jw.write(v.label) catch return;
            jw.objectField("auto_backup") catch return;
            jw.write(v.auto_backup) catch return;
            jw.objectField("source_revision") catch return;
            jw.write(v.source_revision) catch return;
            jw.objectField("title") catch return;
            jw.write(v.title) catch return;
            jw.objectField("created_at") catch return;
            jw.write(v.created_at) catch return;
            jw.objectField("body_bytes") catch return;
            jw.write(v.body_bytes) catch return;
            jw.endObject() catch return;
        }
        jw.endArray() catch return;
        jw.endObject() catch return;
        web.sendRawJson(out.written()) catch {};
    }

    fn postWebToast(self: *View, message: []const u8, is_error: bool) void {
        const web = self.web_editor orelse return;
        const Payload = struct {
            type: []const u8 = "toast",
            message: []const u8,
            is_error: bool,
        };
        const json = std.json.Stringify.valueAlloc(self.cx.allocator, Payload{
            .message = message,
            .is_error = is_error,
        }, .{}) catch return;
        defer self.cx.allocator.free(json);
        web.sendRawJson(json) catch {};
    }

    fn onWebFocusEntered(raw: ?*anyopaque) callconv(.c) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        if (self.disposed) return;
        self.cx.clearFocus();
        self.redraw();
    }

    fn onWebFocusExited(raw: ?*anyopaque) callconv(.c) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        if (self.disposed) return;
        if (self.web_editor) |web| {
            web.execCommand("flush_now", null) catch {};
        }
        self.scheduleFastSave();
    }

    fn onWebSidebarFocusExited(_: ?*anyopaque) callconv(.c) void {}

    fn onWebSidebarEvent(raw: *anyopaque, event: web_editor_mod.InboundEvent) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed or self.flushing_web) return;
        switch (event) {
            .ready => {
                self.web_sidebar_ready_seen = true;
                self.web_sidebar_theme_dirty = true;
                self.web_sidebar_workspace_dirty = true;
                self.redraw();
            },
            .request_workspace => {
                if (self.web_sidebar_editor) |sw| {
                    self.pushWebWorkspaceStateTo(sw, true);
                    self.web_sidebar_workspace_dirty = false;
                }
            },
            .layout_state => {},
            .request_dismiss, .close_floating_sidebar => {
                self.setFloatingSidebarOpenImpl(false);
                self.focusDocument();
            },
            .toggle_floating_sidebar => {
                self.setFloatingSidebarOpenImpl(!self.floating_sidebar_open);
            },
            else => onWebEditorEvent(raw, event),
        }
    }

    fn onWebLeftPress(raw: ?*anyopaque) callconv(.c) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        if (self.disposed) return;
        if (self.insert_menu.open.peek()) self.insert_menu.open.set(false);
    }

    fn scheduleFastSave(self: *View) void {
        const lease = self.lease orelse return;
        const snap = self.documents.snapshot(lease) catch return;
        if (!snap.dirty) return;
        self.cancelSaveTimer();
        const delay = 80 * std.time.ns_per_ms;
        self.save_timer = self.cx.setTimer(delay, saveDue, self) catch {
            self.startSave();
            return;
        };
        self.save_deadline_ns = std.Io.Clock.awake.now(self.store.io).toNanoseconds() + delay;
    }

    fn pasteImageFromWeb(self: *View) void {
        if (!self.acceptsNewEdits()) return;
        const lease = self.lease orelse return;
        const document = self.documents.snapshot(lease) catch return;
        if (document.read_only or self.reading_mode or self.lock_mode != null) return;
        if (self.web_ime_composing) return;
        var pasted = (editor_clipboard.read(self.cx) catch |err| {
            self.importFailed(err);
            return;
        }) orelse return;
        defer pasted.deinit();
        self.queueImport(pasted.input) catch |err| self.importFailed(err);
    }

    fn previewWebAssetImage(self: *View, relative_path: []const u8, alt: []const u8) void {
        const backend = self.texture_backend orelse return;
        const key = self.key orelse return;
        const body_scope = self.body_scope orelse return;
        var raw_buf: [512]u8 = undefined;
        const raw_line = std.fmt.bufPrint(&raw_buf, "![{s}]({s})", .{ alt, relative_path }) catch return;
        const source = assets.parseImageLine(raw_line) orelse return;
        self.clearEditorImage();
        const scope = body_scope.childScope() catch return;
        const image = editor_images.Image.mount(
            self.cx,
            scope,
            self.store,
            key.library_id,
            backend,
            raw_line,
            source,
            self.body_content,
            .{ .context = self, .show = showImage },
        ) catch {
            scope.dispose();
            return;
        };
        image.node.setDisplay(.none);
        self.editor_image = .{ .scope = scope, .image = image };
        self.redraw();
    }

    fn onWebEditorEvent(raw: *anyopaque, event: web_editor_mod.InboundEvent) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed) return;
        if (self.flushing_web and event != .doc_mutated and event != .title_changed) return;
        switch (event) {
            .ready => {
                if (self.web_ready_seen) {
                    self.web_loaded_key = null;
                    self.web_loaded_generation = null;
                    self.web_loaded_read_only = null;
                    self.web_loaded_source = null;
                    self.web_ime_composing = false;
                    self.web_active_code = false;
                    self.web_insert_byte = null;
                    if (self.key != null) self.body_dirty = true;
                }
                self.web_ready_seen = true;
                self.web_theme_version = 0;
                self.web_notes_prefs_version = 0;
                self.web_theme_compact = null;
                self.web_bg_floating = null;
                self.web_workspace_dirty = true;
                self.redraw();
            },
            .ime_state => |composing| {
                self.web_ime_composing = composing;
            },
            .doc_mutated => |mut| {
                self.web_dirty_pending = false;
                if (mut.doc_session_id != self.web_doc_session_id) return;
                self.web_insert_byte = mut.insert_byte;
                if (self.active_local) |*local| {
                    if (local.read_only or self.reading_mode) return;
                    if (std.mem.eql(u8, local.draft, mut.markdown)) return;
                    const copy = self.cx.allocator.dupe(u8, mut.markdown) catch return;
                    self.cx.allocator.free(local.draft);
                    local.draft = copy;
                    local.dirty = true;
                    self.pushWebSaveStatus("dirty");
                    return;
                }
                const lease = self.lease orelse return;
                const current = self.documents.state(lease) catch return;
                if (current.read_only or self.reading_mode) return;
                const snap = self.documents.snapshot(lease) catch return;
                const diff = computeMinimalUtf8Diff(snap.body_md, mut.markdown);
                if (!diff.changed) return;
                const landed = self.documents.replaceBody(
                    current.stamp,
                    .{ .range = .{ .start = diff.start, .end = diff.old_end }, .text = diff.insert },
                    .{ .anchor = 0, .head = 0 },
                    .{ .anchor = 0, .head = 0 },
                ) catch |err| {
                    if (self.active) self.showError(err);
                    return;
                };
                self.web_loaded_generation = landed.after.revision;
                self.afterDocumentChange(landed.after.revision);
            },
            .outline_changed => |out| {
                if (out.doc_session_id != self.web_doc_session_id) return;
                const a = self.cx.allocator;
                self.clearWebOutline();
                for (out.headings) |h| {
                    const text_copy = a.dupe(u8, h.text) catch break;
                    const num_copy = a.dupe(u8, h.number) catch {
                        a.free(text_copy);
                        break;
                    };
                    self.web_outline.append(a, .{
                        .level = h.level,
                        .text = text_copy,
                        .number = num_copy,
                        .block_index = h.block_index,
                        .byte_offset = h.byte_offset,
                    }) catch {
                        a.free(text_copy);
                        a.free(num_copy);
                        break;
                    };
                }
                if (self.card == .outline) {
                    self.outline_dirty = true;
                    self.redraw();
                }
            },
            .find_status => |st| {
                if (self.card == .search) {
                    self.find_model.external_counts = .{ .count = st.count, .active = st.active };
                    self.find_view.refresh();
                    self.redraw();
                }
            },
            .paste_image => |sid| {
                if (sid != 0 and sid != self.web_doc_session_id) return;
                self.pasteImageFromWeb();
            },
            .request_insert_image => |sid| {
                if (sid != 0 and sid != self.web_doc_session_id) return;
                self.chooseImage();
            },
            .open_external_url => |url| {
                _ = web_editor_mod.openExternalUrl(url);
            },
            .open_notes_settings => {
                if (PluginWindowHost.forCx(self.cx)) |win_host| win_host.openNotesSettings();
            },
            .notes_backup_export => {
                if (PluginWindowHost.forCx(self.cx)) |win_host| win_host.notesBackupExport();
            },
            .notes_backup_import => {
                if (PluginWindowHost.forCx(self.cx)) |win_host| win_host.notesBackupImport();
            },
            .update_notes_pref => |pref| {
                const win_host = PluginWindowHost.forCx(self.cx) orelse return;
                const cfg_mod = @import("../../config/config.zig");
                if (std.mem.eql(u8, pref.key, "page_width")) {
                    if (std.meta.stringToEnum(cfg_mod.NotesPageWidth, pref.value)) |w| {
                        win_host.updateNotesPref(.{ .page_width = w });
                    }
                } else if (std.mem.eql(u8, pref.key, "heading_numbering")) {
                    if (std.mem.eql(u8, pref.value, "true")) {
                        win_host.updateNotesPref(.{ .heading_numbering = true });
                    } else if (std.mem.eql(u8, pref.value, "false")) {
                        win_host.updateNotesPref(.{ .heading_numbering = false });
                    }
                } else if (std.mem.eql(u8, pref.key, "toc_mode")) {
                    if (std.meta.stringToEnum(cfg_mod.NotesTocMode, pref.value)) |m| {
                        win_host.updateNotesPref(.{ .toc_mode = m });
                    }
                }
            },
            .force_save_external => {
                if (self.active_local != null) {
                    self.saveActiveLocal(true) catch {};
                }
            },
            .reload_external => {
                if (self.active_local != null) {
                    self.reloadActiveLocal(true);
                }
            },
            .reveal_external_in_finder => {
                if (self.active_local) |local| {
                    if (self.reveal_in_finder) |reveal| _ = reveal(local.file_path);
                }
            },
            .import_external_to_library => |req| {
                self.importLocalFileToLibrary(req.note_id, req.library_id);
            },
            .copy_note_content => |req| {
                const a = self.cx.allocator;
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                if (self.key != null and std.meta.eql(self.key.?, key)) {
                    self.flushWebDraftSync();
                    if (self.disposed) return;
                }
                var text_to_copy: ?[]const u8 = null;
                var loaded_note: ?std.json.Parsed(model.Note) = null;
                defer if (loaded_note) |*n| n.deinit();
                if (self.active_local) |local| {
                    if (local_files.isLocalLibrary(lid) and local.note_id.eql(nid)) {
                        text_to_copy = local.draft;
                    }
                }
                if (text_to_copy == null) if (self.lease) |lease| {
                    if (std.meta.eql(lease.key, key)) {
                        if (self.documents.snapshot(lease)) |snap| text_to_copy = snap.body_md else |_| {}
                    }
                };
                if (text_to_copy == null) {
                    loaded_note = self.store.loadNote(a, key, .active) catch {
                        self.postWebToast("读取文档内容失败", true);
                        return;
                    };
                    text_to_copy = loaded_note.?.value.body_md;
                }
                if (ui.platform_services.clipboardSetText(self.cx.system_sdk, text_to_copy.?)) {
                    self.postWebToast("已复制文件内容", false);
                } else {
                    self.postWebToast("无法访问系统剪贴板", true);
                }
            },
            .copy_note_reference => |req| {
                const a = self.cx.allocator;
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                var title_buf: [model.max_title * 4]u8 = undefined;
                var title: ?[]const u8 = null;
                var loaded_note: ?std.json.Parsed(model.Note) = null;
                defer if (loaded_note) |*n| n.deinit();
                var owned_path: ?[]u8 = null;
                defer if (owned_path) |p| a.free(p);
                if (local_files.isLocalLibrary(lid)) {
                    owned_path = self.store.resolveLocalFilePath(a, nid) catch return;
                    title = local_files.titleFromPath(owned_path.?, &title_buf);
                } else {
                    loaded_note = self.store.loadNote(a, key, .active) catch return;
                    title = loaded_note.?.value.title;
                }
                self.copyReference(key, title.?) catch {
                    self.postWebToast("复制引用失败", true);
                    return;
                };
                self.postWebToast("已复制笔记引用", false);
            },
            .reveal_local_file => |raw_nid| {
                const nid = model.NoteId.parse(raw_nid) catch return;
                const path = self.store.resolveLocalFilePath(self.cx.allocator, nid) catch {
                    self.postWebToast("无法定位本地文件", true);
                    return;
                };
                defer self.cx.allocator.free(path);
                if (self.reveal_in_finder) |reveal| {
                    if (!reveal(path)) self.postWebToast("无法在访达中显示该文件", true);
                }
            },
            .remove_local_file => |raw_nid| {
                const nid = model.NoteId.parse(raw_nid) catch return;
                const removing_active = if (self.active_local) |l| l.note_id.eql(nid) else false;
                if (removing_active) {
                    self.flushWebDraftSync();
                    if (self.disposed) return;
                    if (self.active_local) |l| if (l.dirty) {
                        self.saveActiveLocal(false) catch return;
                    };
                }
                self.store.removeLocalFile(nid) catch {
                    self.postWebToast("移除失败", true);
                    return;
                };
                if (removing_active) {
                    self.clearDocument();
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.postWebToast("已从「本地目录」移除（未删除原文件）", false);
                self.redraw();
            },
            .clear_local_files => {
                const clearing_active = self.active_local != null;
                if (clearing_active) {
                    self.flushWebDraftSync();
                    if (self.disposed) return;
                    if (self.active_local) |l| if (l.dirty) {
                        self.saveActiveLocal(false) catch return;
                    };
                }
                self.store.clearLocalFiles() catch {
                    self.postWebToast("清空失败", true);
                    return;
                };
                if (clearing_active) {
                    self.clearDocument();
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.postWebToast("已清空「本地目录」（未删除原文件）", false);
                self.redraw();
            },
            .toggle_note_read_only => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                if (local_files.isLocalLibrary(lid)) return;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                if (self.key != null and std.meta.eql(self.key.?, key)) {
                    self.enqueue(.toggle_read_only);
                    return;
                }
                self.documents.requireUnleasedNote(key) catch {
                    self.postWebToast("笔记正在其他窗口编辑", true);
                    return;
                };
                var note = self.store.loadNote(self.cx.allocator, key, .active) catch return;
                defer note.deinit();
                const change: @import("store.zig").NoteChange = if (note.value.read_only)
                    .unlock
                else
                    .{ .lock = .{ .title = note.value.title, .body_md = note.value.body_md } };
                _ = self.store.changeNote(key, note.value.revision, change) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .set_library_ai_permission => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                var rev = parsed.value.revision;
                if (parsed.value.ai_readable != req.ai_readable) {
                    rev = self.store.changeLibrary(lid, rev, .{ .ai_readable = req.ai_readable }) catch |err| {
                        self.postWebToast(@errorName(err), true);
                        return;
                    };
                }
                const want_write = req.ai_readable and req.ai_writable;
                if (parsed.value.ai_writable != want_write) {
                    _ = self.store.changeLibrary(lid, rev, .{ .ai_writable = want_write }) catch |err| {
                        self.postWebToast(@errorName(err), true);
                        return;
                    };
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.postWebToast("已更新 AI 访问权限", false);
                self.redraw();
            },
            .download_code_block => |req| {
                if (self.web_editor) |web| _ = web.saveTextFile(req.code, req.suggested_name);
            },
            .send_code_to_terminal,
            .undo_clear_scratchpad,
            => {},
            .preview_image => |img| {
                self.previewWebAssetImage(img.relative_path, img.alt);
            },
            .active_code_changed => |st| {
                if (self.web_active_code != st.active or self.web_code_wrap != st.wrap or self.web_code_folded != st.folded) {
                    self.web_active_code = st.active;
                    self.web_code_wrap = st.wrap;
                    self.web_code_folded = st.folded;
                    self.redraw();
                }
            },
            .request_dismiss => {
                if (self.card != .none) {
                    self.enqueue(.dismiss_card);
                } else if (self.floating_header != null) {
                    if (PluginWindowHost.forCx(self.cx)) |win_host| {
                        if (win_host.application.workspace.dismiss_notes_float) |dismiss| dismiss.invoke();
                    }
                }
            },
            .open_in_tab => {
                if (self.floating_header) |fh| {
                    if (fh.open_in_tab) |handler| handler.invoke();
                }
            },
            .toggle_floating_sidebar => {
                self.setFloatingSidebarOpenImpl(!self.floating_sidebar_open);
            },
            .close_floating_sidebar => {
                self.setFloatingSidebarOpenImpl(false);
                self.focusDocument();
            },
            .dirty_state => |dirty| {
                self.web_dirty_pending = dirty;
            },
            .open_find => {},
            .save_now => {
                if (self.active_local != null) {
                    self.saveActiveLocal(false) catch {};
                } else {
                    self.scheduleFastSave();
                    self.retrySave();
                }
            },
            .request_workspace => {
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
            },
            .select_note => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                self.selectNote(.{ .library_id = lid, .note_id = nid }) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    self.pushWebWorkspaceState();
                    return;
                };
                self.redraw();
            },
            .title_changed => |req| {
                if (req.doc_session_id != 0 and req.doc_session_id != self.web_doc_session_id) return;
                const lease = self.lease orelse return;
                const current = self.documents.state(lease) catch return;
                if (current.read_only or self.reading_mode) return;
                const clean = model.normalizeName(req.title, model.max_title) catch return;
                self.documents.editTitle(current.stamp, clean) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.title_dirty = true;
                self.web_workspace_dirty = true;
                self.scheduleSave();
                self.redraw();
            },
            .create_library => |name| {
                _ = self.store.createLibrary(name) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .rename_library => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                _ = self.store.changeLibrary(lid, parsed.value.revision, .{ .rename = req.name }) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .delete_library => |raw_lid| {
                const lid = model.LibraryId.parse(raw_lid) catch return;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                const deleting_active = if (self.key) |k| k.library_id.eql(lid) else false;
                if (deleting_active) {
                    self.flushDraft() catch |err| {
                        if (!self.disposed) self.postWebToast(@errorName(err), true);
                        return;
                    };
                    if (self.disposed) return;
                }
                self.documents.requireUnleasedSubtreeExcept(parsed.value, null, if (deleting_active) self.lease else null) catch |err| {
                    self.postWebToast(if (err == error.DocumentInUse or err == error.NoteOccupied or err == error.Busy) "笔记库内有笔记正在其他窗口编辑" else @errorName(err), true);
                    return;
                };
                _ = self.store.changeLibrary(lid, parsed.value.revision, .delete) catch |err| {
                    const msg = if (err == error.ProtectedDocument) "笔记库包含只读笔记，无法删除" else @errorName(err);
                    self.postWebToast(msg, true);
                    return;
                };
                if (deleting_active) {
                    if (self.lease) |lease| self.documents.release(lease) catch {};
                    self.clearDocument();
                }
                if (self.directory) |selected| {
                    if (selected.library.eql(lid)) self.directory = null;
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .create_folder => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const parent_id: ?model.FolderId = if (req.parent_id) |raw_pid| (model.FolderId.parse(raw_pid) catch return) else null;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                _ = self.store.createFolder(lid, parent_id, req.name, parsed.value.revision) catch |err| {
                    const msg = switch (err) {
                        error.FolderDepthExceeded => "已达到最大目录层级",
                        error.NameConflict => "当前位置已存在同名目录",
                        else => @errorName(err),
                    };
                    self.postWebToast(msg, true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .rename_folder => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const fid = model.FolderId.parse(req.folder_id) catch return;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                _ = self.store.changeFolder(lid, fid, parsed.value.revision, .{ .rename = req.name }) catch |err| {
                    const msg = if (err == error.NameConflict) "当前位置已存在同名目录" else @errorName(err);
                    self.postWebToast(msg, true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .move_folder => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const fid = model.FolderId.parse(req.folder_id) catch return;
                const parent_id: ?model.FolderId = if (req.parent_id) |raw_pid| (model.FolderId.parse(raw_pid) catch return) else null;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                _ = self.store.changeFolder(lid, fid, parsed.value.revision, .{ .move = parent_id }) catch |err| {
                    const msg = switch (err) {
                        error.FolderDepthExceeded => "无法移入自身子目录或超过最大层级",
                        error.NameConflict => "目标位置已存在同名目录",
                        error.ProtectedDocument => "目录包含只读笔记，无法移动",
                        else => @errorName(err),
                    };
                    self.postWebToast(msg, true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .delete_folder => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const fid = model.FolderId.parse(req.folder_id) catch return;
                var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch return;
                defer parsed.deinit();
                var deleting_active = false;
                if (self.key) |k| {
                    if (k.library_id.eql(lid)) {
                        if (self.lease) |lease| {
                            if (self.documents.snapshot(lease)) |snap| {
                                deleting_active = parsed.value.containsFolder(fid, snap.folder_id);
                            } else |_| {}
                        } else if (self.store.loadNote(self.cx.allocator, k, .active)) |note| {
                            defer note.deinit();
                            deleting_active = parsed.value.containsFolder(fid, note.value.folder_id);
                        } else |_| {}
                    }
                }
                if (deleting_active) {
                    self.flushDraft() catch |err| {
                        if (!self.disposed) self.postWebToast(@errorName(err), true);
                        return;
                    };
                    if (self.disposed) return;
                }
                self.documents.requireUnleasedSubtreeExcept(parsed.value, fid, if (deleting_active) self.lease else null) catch |err| {
                    self.postWebToast(if (err == error.DocumentInUse or err == error.NoteOccupied or err == error.Busy) "目录内有笔记正在其他窗口编辑" else @errorName(err), true);
                    return;
                };
                const parent_fallback: @TypeOf(self.directory) = if (parsed.value.folderIndex(fid)) |idx| blk: {
                    const parent = parsed.value.folders[idx].parent_id;
                    break :blk .{ .library = lid, .folder = parent, .depth = parsed.value.folderDepth(parent) orelse 0 };
                } else null;
                _ = self.store.changeFolder(lid, fid, parsed.value.revision, .delete) catch |err| {
                    const msg = if (err == error.ProtectedDocument) "目录包含只读笔记，无法删除" else @errorName(err);
                    self.postWebToast(msg, true);
                    return;
                };
                if (deleting_active) {
                    if (self.lease) |lease| self.documents.release(lease) catch {};
                    self.clearDocument();
                }
                if (self.directory) |selected| {
                    if (selected.library.eql(lid) and parsed.value.containsFolder(fid, selected.folder)) {
                        self.directory = parent_fallback;
                    }
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .create_note => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const fid: ?model.FolderId = if (req.folder_id) |raw_fid| (model.FolderId.parse(raw_fid) catch return) else null;
                const key = self.store.createNote(lid, fid, req.title) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.selectNote(key) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .rename_note => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                if (self.key != null and std.meta.eql(self.key.?, key)) {
                    const lease = self.lease orelse {
                        self.postWebToast("笔记正在其他窗口编辑", true);
                        return;
                    };
                    const current = self.documents.state(lease) catch return;
                    self.documents.editTitle(current.stamp, req.title) catch |err| {
                        self.postWebToast(@errorName(err), true);
                        return;
                    };
                    self.title_dirty = true;
                    self.scheduleSave();
                } else {
                    self.documents.requireUnleasedNote(key) catch {
                        self.postWebToast("笔记正在其他窗口编辑", true);
                        return;
                    };
                    var note = self.store.loadNote(self.cx.allocator, key, .active) catch return;
                    defer note.deinit();
                    _ = self.store.changeNote(key, note.value.revision, .{ .save = .{ .title = req.title, .body_md = note.value.body_md } }) catch |err| {
                        self.postWebToast(@errorName(err), true);
                        return;
                    };
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .move_note => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                const fid: ?model.FolderId = if (req.folder_id) |raw_fid| (model.FolderId.parse(raw_fid) catch return) else null;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                if (self.key != null and std.meta.eql(self.key.?, key)) {
                    const lease = self.lease orelse {
                        self.postWebToast("笔记正在其他窗口编辑", true);
                        return;
                    };
                    self.flushWebDraftSync();
                    if (self.disposed) return;
                    self.settleSave() catch |err| {
                        if (!self.disposed) self.postWebToast(@errorName(err), true);
                        return;
                    };
                    const snap = self.documents.snapshot(lease) catch return;
                    self.documents.move(snap.stamp, fid) catch |err| {
                        self.postWebToast(@errorName(err), true);
                        return;
                    };
                    var parsed = self.store.loadLibrary(self.cx.allocator, lid, .active) catch null;
                    defer if (parsed) |*p| p.deinit();
                    const depth: u8 = if (parsed) |p| (p.value.folderDepth(fid) orelse 0) else 0;
                    self.directory = .{ .library = lid, .folder = fid, .depth = depth };
                } else {
                    self.documents.requireUnleasedNote(key) catch {
                        self.postWebToast("笔记正在其他窗口编辑", true);
                        return;
                    };
                    var note = self.store.loadNote(self.cx.allocator, key, .active) catch return;
                    defer note.deinit();
                    _ = self.store.changeNote(key, note.value.revision, .{ .move = fid }) catch |err| {
                        self.postWebToast(@errorName(err), true);
                        return;
                    };
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .delete_note => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                if (self.key != null and std.meta.eql(self.key.?, key)) {
                    const lease = self.lease orelse {
                        self.postWebToast("笔记正在其他窗口编辑", true);
                        return;
                    };
                    self.flushWebDraftSync();
                    if (self.disposed) return;
                    self.settleSave() catch |err| {
                        if (!self.disposed) self.postWebToast(@errorName(err), true);
                        return;
                    };
                    const snap = self.documents.snapshot(lease) catch return;
                    self.documents.delete(snap.stamp) catch |err| {
                        const msg = if (err == error.ProtectedDocument or err == error.ReadOnly) "只读笔记无法删除" else @errorName(err);
                        self.postWebToast(msg, true);
                        return;
                    };
                    self.clearDocument();
                } else {
                    self.documents.requireUnleasedNote(key) catch {
                        self.postWebToast("笔记正在其他窗口编辑", true);
                        return;
                    };
                    var note = self.store.loadNote(self.cx.allocator, key, .active) catch return;
                    defer note.deinit();
                    _ = self.store.changeNote(key, note.value.revision, .delete) catch |err| {
                        const msg = if (err == error.ProtectedDocument or err == error.ReadOnly) "只读笔记无法删除" else @errorName(err);
                        self.postWebToast(msg, true);
                        return;
                    };
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.redraw();
            },
            .toggle_read_only => {
                self.enqueue(.toggle_read_only);
            },
            .archive_note_version => |req| {
                const lease = self.lease orelse {
                    self.postWebToast("仅受管笔记支持版本存档", true);
                    return;
                };
                if (local_files.isLocalLibrary(lease.key.library_id)) {
                    self.postWebToast("仅受管笔记支持版本存档", true);
                    return;
                }
                self.flushWebDraftSync();
                self.settleSave() catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.documents.flush(lease) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                const summary = self.store.archiveNoteVersion(self.cx.allocator, lease.key, req.label, false) catch |err| {
                    const msg = if (err == error.VersionLimitReached)
                        "该笔记已达存档上限（100 个），请先删除旧版本"
                    else
                        @errorName(err);
                    self.postWebToast(msg, true);
                    return;
                };
                defer summary.deinit(self.cx.allocator);
                self.pushWebNoteVersions(lease.key);
                const msg = std.fmt.allocPrint(self.cx.allocator, "已存档版本：{s}", .{summary.label}) catch "已存档版本";
                defer if (!std.mem.eql(u8, msg, "已存档版本")) self.cx.allocator.free(msg);
                self.postWebToast(msg, false);
            },
            .list_note_versions => {
                const lease = self.lease orelse {
                    self.postWebToast("仅受管笔记支持版本历史", true);
                    return;
                };
                if (local_files.isLocalLibrary(lease.key.library_id)) {
                    self.postWebToast("仅受管笔记支持版本历史", true);
                    return;
                }
                self.pushWebNoteVersions(lease.key);
            },
            .load_note_version => |req| {
                const lease = self.lease orelse return;
                if (local_files.isLocalLibrary(lease.key.library_id)) return;
                const web = self.web_editor orelse return;
                const parsed = self.store.loadNoteVersion(self.cx.allocator, lease.key, req.version_id) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                defer parsed.deinit();
                const v = parsed.value;
                var arena = std.heap.ArenaAllocator.init(self.cx.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var out: std.Io.Writer.Allocating = .init(a);
                defer out.deinit();
                var jw: std.json.Stringify = .{ .writer = &out.writer };
                jw.beginObject() catch return;
                jw.objectField("type") catch return;
                jw.write("note_version_preview") catch return;
                jw.objectField("version") catch return;
                jw.beginObject() catch return;
                jw.objectField("id") catch return;
                jw.write(v.id) catch return;
                jw.objectField("version_number") catch return;
                jw.write(v.version_number) catch return;
                jw.objectField("label") catch return;
                jw.write(v.label) catch return;
                jw.objectField("auto_backup") catch return;
                jw.write(v.auto_backup) catch return;
                jw.objectField("source_revision") catch return;
                jw.write(v.source_revision) catch return;
                jw.objectField("title") catch return;
                jw.write(v.title) catch return;
                jw.objectField("body_md") catch return;
                jw.write(v.body_md) catch return;
                jw.objectField("created_at") catch return;
                jw.write(v.created_at) catch return;
                jw.endObject() catch return;
                jw.endObject() catch return;
                web.sendRawJson(out.written()) catch {};
            },
            .switch_note_version => |req| {
                const lease = self.lease orelse return;
                if (local_files.isLocalLibrary(lease.key.library_id)) {
                    self.postWebToast("仅受管笔记支持切换版本", true);
                    return;
                }
                const st_before = self.documents.state(lease) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                if (st_before.read_only or self.reading_mode) {
                    self.postWebToast("只读笔记无法切换版本，请先解锁", true);
                    return;
                }
                self.flushWebDraftSync();
                self.settleSave() catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.documents.flush(lease) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                const parsed = self.store.loadNoteVersion(self.cx.allocator, lease.key, req.version_id) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                defer parsed.deinit();
                const ver = parsed.value;
                const snap = self.documents.snapshot(lease) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                const differs = !std.mem.eql(u8, snap.title, ver.title) or !std.mem.eql(u8, snap.body_md, ver.body_md);
                if (differs) {
                    if (self.store.archiveNoteVersion(self.cx.allocator, lease.key, "切换前自动备份", true)) |bak| {
                        bak.deinit(self.cx.allocator);
                    } else |err| {
                        if (err != error.VersionLimitReached) {
                            self.postWebToast(@errorName(err), true);
                            return;
                        }
                    }
                }
                self.documents.edit(snap.stamp, .{ .title = ver.title, .body_md = ver.body_md }) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.documents.flush(lease) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.web_loaded_key = null;
                self.web_loaded_generation = 0;
                if (self.body_mode) |mode| {
                    self.mountDocument(mode, ver.title, ver.body_md) catch {};
                }
                self.tree_dirty = true;
                self.web_workspace_dirty = true;
                self.pushWebWorkspaceState();
                self.pushWebNoteVersions(lease.key);
                const msg = std.fmt.allocPrint(self.cx.allocator, "已切换到版本：{s}", .{ver.label}) catch "已切换版本";
                defer if (!std.mem.eql(u8, msg, "已切换版本")) self.cx.allocator.free(msg);
                self.postWebToast(msg, false);
                self.redraw();
            },
            .delete_note_version => |req| {
                const lease = self.lease orelse return;
                if (local_files.isLocalLibrary(lease.key.library_id)) return;
                self.store.deleteNoteVersion(lease.key, req.version_id) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                self.pushWebNoteVersions(lease.key);
                self.postWebToast("已删除存档版本", false);
            },
            .export_note => |req| {
                const fmt: document_export.Format = if (std.mem.eql(u8, req.format, "html"))
                    .html
                else if (std.mem.eql(u8, req.format, "pdf"))
                    .pdf
                else
                    .markdown;
                const target_key: ?model.NoteKey = if (req.library_id != null and req.note_id != null) blk: {
                    const lid = model.LibraryId.parse(req.library_id.?) catch return;
                    const nid = model.NoteId.parse(req.note_id.?) catch return;
                    break :blk .{ .library_id = lid, .note_id = nid };
                } else null;
                self.chooseExportTarget(fmt, target_key) catch |err| {
                    self.postWebToast(@errorName(err), true);
                };
            },
            .search_notes => |q| {
                self.pushWebSearchResults(q);
            },
            .open_search_hit => |req| {
                const lid = model.LibraryId.parse(req.library_id) catch return;
                const nid = model.NoteId.parse(req.note_id) catch return;
                const key: model.NoteKey = .{ .library_id = lid, .note_id = nid };
                self.selectNote(key) catch |err| {
                    self.postWebToast(@errorName(err), true);
                    return;
                };
                if (self.web_editor) |web| {
                    const lh = std.fmt.bytesToHex(lid.bytes, .lower);
                    const nh = std.fmt.bytesToHex(nid.bytes, .lower);
                    var key_buf: [65]u8 = undefined;
                    const note_key_str = std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ &lh, &nh }) catch "";
                    web.revealRange(note_key_str, req.start_byte, req.end_byte, req.query) catch {};
                }
                self.web_workspace_dirty = true;
                self.redraw();
            },
            .layout_state => |ls| {
                if (self.floating_header != null) return;
                const clamped_w = std.math.clamp(ls.sidebar_width, 200, 360);
                if (self.web_sidebar_open != ls.sidebar_open or
                    self.web_sidebar_overlay != ls.sidebar_overlay or
                    @abs(self.web_sidebar_width - clamped_w) > 0.5)
                {
                    self.web_sidebar_open = ls.sidebar_open;
                    self.web_sidebar_overlay = ls.sidebar_overlay;
                    self.web_sidebar_width = clamped_w;
                    self.syncWebCardsBackdrop();
                    self.redraw();
                }
            },
        }
    }
};

const TreeBranch = struct {
    view: *View,
    directory: Directory,
    descendants: *ui.Node,
    icon: *ui.Signal(?ui.SvgAsset),
    label: *ui.Signal([]const u8),
    filtered: bool = false,

    fn present(self: *TreeBranch, collapsed: bool) void {
        self.descendants.setDisplay(if (collapsed) .none else .flex);
        self.icon.set(if (collapsed) ui.icons.chevron_right else ui.icons.chevron_down);
        self.label.set(if (collapsed) "展开子项" else "收起子项");
    }

    fn toggle(self: *TreeBranch) void {
        const view = self.view;
        if (self.filtered) {
            self.present(self.descendants.style.display != .none);
            return view.redraw();
        }
        if (view.collapsedIndex(self.directory)) |i| {
            _ = view.collapsed_branches.swapRemove(i);
            self.present(false);
        } else {
            view.collapsed_branches.append(view.cx.allocator, self.directory) catch |err| return view.showError(err);
            self.present(true);
        }
        view.redraw();
    }
};

const TreeActions = struct {
    view: *View,
    row: *ui.Node,
    controls: *ui.Node,
    menu: MoreMenu,
    hovered: bool = false,

    fn enter(self: *TreeActions) void {
        self.hovered = true;
        self.view.redraw();
    }

    fn leave(self: *TreeActions) void {
        self.hovered = false;
        self.view.redraw();
    }
};

const TitleEdit = struct {
    view: *View,
    value: *ui.Signal([]const u8),

    fn accept(self: *TitleEdit, text: []const u8) void {
        if (!self.view.acceptsNewEdits()) return;
        const count = std.unicode.utf8CountCodepoints(text) catch return;
        const message = if (count > model.max_title)
            "标题最多 120 个字符"
        else if (std.mem.indexOfAny(u8, text, "\r\n") != null)
            "请输入单行标题"
        else {
            self.value.set(text);
            return;
        };
        self.view.title_rejected = true;
        self.view.setBanner(message, false);
    }
};

const Click = struct {
    view: *View,
    action: Action,

    fn invoke(self: *Click) void {
        self.view.enqueue(self.action);
    }
};

const SettingsClick = struct {
    view: *View,
    library: model.LibraryId,
    node: *ui.Node = undefined,

    fn invoke(self: *SettingsClick) void {
        const view = self.view;
        view.settings.show(self.library, view.cx.node_registry.handleFor(self.node)) catch |err| view.showError(err);
    }
};

const vtable: contract.RendererInstance.VTable = .{
    .update = View.update,
    .focus_changed = View.focusChanged,
    .unmount = View.unmount,
    .prepare_close = View.prepareClose,
    .presentation_changed = View.presentationChanged,
    .set_workspace_rail_host = View.setWorkspaceRailHost,
    .toggle_workspace_rail = View.toggleWorkspaceRail,
    .workspace_rail_toggle_label = View.workspaceRailToggleLabel,
    .workspace_rail_toggle_node = View.workspaceRailToggleNode,
    .workspace_rail_open = View.workspaceRailOpen,
    .uses_split_cards = View.usesSplitCards,
};

fn from(instance: contract.RendererInstance) ?*View {
    if (instance.vtable != &vtable) return null;
    return @ptrCast(@alignCast(instance.context));
}

pub fn rootNode(instance: contract.RendererInstance) ?*ui.Node {
    return (from(instance) orelse return null).root;
}

pub const FloatingHeader = struct {
    breadcrumb: *ui.Node,
    separator: *ui.Node,
    editing: *ui.Node,
    document: *ui.Node,
    directory: *ui.Node,
    panel_root: ?*ui.Node = null,
    sidebar_root: ?*ui.Node = null,
    sidebar_slot: ?*ui.Node = null,
    sidebar_grip: ?*const ui.Node = null,
    compact_actions: ?*ui.Node = null,
    open_in_tab: ?ui.HandlerRef = null,
};

pub const FloatingMotion = web_editor_mod.Motion;

pub fn usesWebEditor(instance: contract.RendererInstance) bool {
    const view = from(instance) orelse return false;
    return !view.disposed and view.web_editor != null;
}

pub fn hasNativeFocus(instance: contract.RendererInstance) bool {
    const view = from(instance) orelse return false;
    if (view.disposed) return false;
    if (view.web_editor) |web| if (web.hasFocus()) return true;
    if (view.web_sidebar_editor) |sw| if (sw.hasFocus()) return true;
    return false;
}

pub fn isFloatingSidebarOpen(instance: contract.RendererInstance) bool {
    const view = from(instance) orelse return false;
    if (view.disposed or view.web_editor == null) return false;
    return view.floating_sidebar_open;
}

pub fn setFloatingSidebarOpen(instance: contract.RendererInstance, open: bool) void {
    const view = from(instance) orelse return;
    if (view.disposed or view.web_editor == null) return;
    view.setFloatingSidebarOpenImpl(open);
}

pub fn setFloatingSidebarMotion(instance: contract.RendererInstance, motion_state: FloatingMotion) void {
    const view = from(instance) orelse return;
    if (view.disposed) return;
    view.floating_sidebar_motion = motion_state;
    view.redraw();
}

pub fn setFloatingHeader(instance: contract.RendererInstance, header: ?FloatingHeader) void {
    const view = from(instance) orelse return;
    view.setFloatingHeader(header);
}

pub fn setFloatingMotion(instance: contract.RendererInstance, motion_state: FloatingMotion) void {
    const view = from(instance) orelse return;
    if (view.disposed) return;
    view.floating_motion = motion_state;
    view.redraw();
}

pub fn toggleDirectory(instance: contract.RendererInstance) bool {
    const view = from(instance) orelse return false;
    if (!view.active) return false;
    view.enqueue(.toggle_tree);
    return true;
}

pub fn handleKey(instance: contract.RendererInstance, key: ui.events.KeyCode, mods: ui.events.Modifiers) ui.events.EventResult {
    const view = from(instance) orelse return .ignored;
    return view.handleKey(key, mods);
}

pub fn focus(instance: contract.RendererInstance) bool {
    const view = from(instance) orelse return false;
    if (!view.active or view.disposed) return false;
    view.focusDocument();
    return true;
}

pub fn openSource(instance: contract.RendererInstance, source: queries.SourceRef) bool {
    const view = from(instance) orelse return false;
    if (view.disposed) return false;
    view.pending = .{ .source_ref = source };
    view.redraw();
    return true;
}

pub fn openNote(instance: contract.RendererInstance, key: model.NoteKey) bool {
    const view = from(instance) orelse return false;
    if (view.disposed) return false;
    view.pending = .{ .select_note = key };
    view.redraw();
    return true;
}

/// Called on the controller thread after an assistant commit. Layout owns the
/// refresh so node event handlers never replace their own subtrees.
pub fn notifyCommitted(instance: contract.RendererInstance) void {
    const view = from(instance) orelse return;
    if (view.disposed) return;
    view.tree_dirty = true;
    view.committed_dirty = true;
    view.web_workspace_dirty = true;
    view.redraw();
}

/// The native application loop also advances storage and import work when the
/// compositor withholds frames and Zenit's frame-driven timers cannot fire.
pub fn advanceBackgroundWork(instance: contract.RendererInstance, now_ns: i128) void {
    if (from(instance)) |view| view.advanceBackgroundWork(now_ns);
}

pub fn mount(request: contract.ContentMount, store: *Store, documents: *sessions.Sessions) !contract.RendererInstance {
    return mountWithReveal(request, store, documents, null);
}

pub fn mountWithReveal(request: contract.ContentMount, store: *Store, documents: *sessions.Sessions, reveal_in_finder: ?*const fn ([]const u8) bool) !contract.RendererInstance {
    const cx = request.cx;
    const scope = request.scope;
    const self = try scope.createState(View, .{
        .cx = cx,
        .scope = scope,
        .store = store,
        .documents = documents,
        .owner = request.owner,
        .source_mode = S.theme.notesPreferences().default_mode == .source,
        .save_feedback = request.save_feedback,
        .focus_content = request.focus_content,
        .reveal_in_finder = reveal_in_finder,
        .find_model = terminal_search.Model.init(cx.allocator),
        .texture_backend = if (request.frame_sink) |sink| sink.backend else null,
        .image_open = try scope.createSignal(bool, false),
        .image_disabled = try scope.createSignal(bool, true),
        .edit_disabled = try scope.createSignal(bool, false),
        .lock_choice = try scope.createSignal(bool, false),
        .name_open = try scope.createSignal(bool, false),
        .name_title = try scope.createText("", .{}),
        .name_value = try scope.createText("", .{}),
        .tree_query = try scope.createText("", .{}),
    });
    try scope.onCleanup(View, self, View.dispose);
    self.root = try ui.box(cx, S.root(), .{});
    self.root.meta.ownership.meta.test_id = "notes.workspace";
    self.root.behavior.interaction.focusable = true;
    self.root.behavior.interaction.tab_index = -1;
    self.root.behavior.events.capture_context = self;
    self.root.behavior.events.on_event_capture = View.keyEvent;
    self.root.addBeforeRender(View.prepareEditorSyntax);
    self.main = try ui.box(cx, S.main(), .{});
    try self.root.appendChild(cx.allocator, self.main);

    const toolbar = try ui.box(cx, S.workspaceToolbar(), .{});
    toolbar.meta.ownership.meta.component_name = "WorkspaceGlass";
    self.toolbar = toolbar;
    try scope.createEffect(.{ .view = self, .publication = try cx.themeSignal(scope) }, struct {
        fn paint(ctx: anytype) void {
            _ = ctx.publication.get();
            const view = ctx.view;
            if (view.floating_header != null) return;
            const style = S.workspaceToolbar();
            view.toolbar.setStyleInline(view.cx.allocator, .{ .background = style.background, .glass = style.glass, .border = style.border, .shadow = style.shadow });
        }
    }.paint);
    toolbar.meta.ownership.meta.test_id = "notes.document.toolbar";
    try self.main.appendChild(cx.allocator, toolbar);
    self.search_back_button = try self.actionButton(scope, .search, "返回搜索结果", ui.icons.arrow_left, true, "notes.search.return");
    self.search_back_button.setDisplay(.none);
    try toolbar.appendChild(cx.allocator, self.search_back_button);
    try self.mountPath();
    self.lock_status = try ui.text(cx, "", S.text(12, 400, S.theme.current().fg_2));
    S.theme.bindInk(self.lock_status, "fg_2");
    self.lock_status.behavior.interaction.a11y = .{ .role = .status, .live = "polite" };
    self.lock_status.meta.ownership.meta.test_id = "notes.read-only.status";
    self.lock_status.setDisplay(.none);
    try toolbar.appendChild(cx.allocator, self.lock_status);
    self.search_button = try self.toolHint(try self.actionButton(scope, .search, "搜索笔记库", ui.icons.file_search, true, "notes.search.open"), "搜索笔记库");
    try toolbar.appendChild(cx.allocator, self.search_button);
    self.image_button = try ui.widgets.Button(.{
        .variant = .ghost,
        .icon_only = true,
        .icon_asset = ui.icons.image,
        .disabled = self.image_disabled,
        .icon_size = @as(f32, 16),
        .a11y_label = "插入图片",
        .base_style = S.tool(),
        .on_click = cx.on(View, self, View.chooseImage),
    }).mount(scope, cx);
    self.image_button.meta.ownership.meta.test_id = "notes.document.insert-image";
    self.image_button = try self.toolHint(self.image_button, "插入图片");
    self.image_button.setDisplay(.none);
    try toolbar.appendChild(cx.allocator, self.image_button);
    const format_specs = [_]struct { mark: editor.InlineMark, label: []const u8, asset: ui.SvgAsset, id: []const u8 }{
        .{ .mark = .bold, .label = "加粗 (⌘B)", .asset = ui.icons.bold, .id = "notes.format.bold" },
        .{ .mark = .italic, .label = "斜体 (⌘I)", .asset = ui.icons.italic, .id = "notes.format.italic" },
        .{ .mark = .strikethrough, .label = "删除线 (⌘⇧X)", .asset = ui.icons.strikethrough, .id = "notes.format.strikethrough" },
        .{ .mark = .code, .label = "行内代码 (⌘`)", .asset = ui.icons.code_xml, .id = "notes.format.code" },
        .{ .mark = .bold, .label = "插入链接 (⌘K)", .asset = ui.icons.link_2, .id = "notes.format.link" },
    };
    for (format_specs, 0..) |spec, i| {
        const action: Action = if (i == 4) .insert_link else .{ .format_inline = spec.mark };
        const state = try scope.createState(Click, .{ .view = self, .action = action });
        const button = try ui.widgets.Button(.{
            .variant = .ghost,
            .icon_only = true,
            .icon_asset = spec.asset,
            .disabled = self.edit_disabled,
            .icon_size = @as(f32, 16),
            .a11y_label = spec.label,
            .base_style = S.tool(),
            .on_click = cx.on(Click, state, Click.invoke),
        }).mount(scope, cx);
        button.meta.ownership.meta.test_id = spec.id;
        // Textarea clears its selection on blur, before the click is handled.
        button.behavior.interaction.pointer_down_focus = .preserve;
        const wrapper = try self.toolHint(button, spec.label);
        wrapper.setDisplay(.none);
        self.format_buttons[i] = wrapper;
        try toolbar.appendChild(cx.allocator, wrapper);
    }
    self.insert_menu = try self.mountInsertMenu(scope, toolbar);
    self.insert_menu.wrapper.setDisplay(.none);
    const code_specs = [_]struct { action: Action, label: []const u8, icon: ui.SvgAsset, id: []const u8 }{
        .{ .action = .copy_code_block, .label = "复制代码块", .icon = ui.icons.copy, .id = "notes.code.copy" },
        .{ .action = .toggle_code_wrap, .label = "切换代码换行", .icon = ui.icons.wrap_text, .id = "notes.code.wrap" },
    };
    for (code_specs, 0..) |spec, i| {
        const button = try self.toolHint(try self.actionButton(scope, spec.action, spec.label, spec.icon, true, spec.id), spec.label);
        button.behavior.interaction.pointer_down_focus = .preserve;
        button.setDisplay(.none);
        self.code_buttons[i] = button;
        try toolbar.appendChild(cx.allocator, button);
    }
    const lock_click = try scope.createState(Click, .{ .view = self, .action = .toggle_read_only });
    self.lock = try ui.widgets.Button(.{
        .variant = .ghost,
        .a11y_label = "设为只读",
        .icon_asset = ui.icons.lock_open,
        .icon_size = @as(f32, 16),
        .icon_only = true,
        .disabled = self.edit_disabled,
        .base_style = S.tool(),
        .on_click = cx.on(Click, lock_click, Click.invoke),
    }).mount(scope, cx);
    self.unlock = try ui.widgets.Button(.{
        .variant = .ghost,
        .label = "只读",
        .a11y_label = "解除只读",
        .icon_asset = ui.icons.lock,
        .icon_size = @as(f32, 16),
        .disabled = self.edit_disabled,
        .base_style = try S.theme.paintSignal(ui.BoxStyle, cx, scope, struct {
            fn paint() ui.BoxStyle {
                return .{ .width = .{ .px = 76 }, .height = .{ .px = 28 }, .padding = .{}, .border = .{ .radius = 14 }, .background = S.theme.current().selection };
            }
        }.paint, .{}),
        .on_click = cx.on(Click, lock_click, Click.invoke),
    }).mount(scope, cx);
    for ([_]*ui.Node{ self.lock, self.unlock }) |button| {
        button.meta.ownership.meta.test_id = "notes.read-only.toggle";
    }
    self.lock = try self.toolHint(self.lock, "设为只读");
    self.unlock = try self.toolHint(self.unlock, "解除只读");
    self.unlock.setStyleInline(cx.allocator, .{ .width = .{ .px = 76 } });
    for ([_]*ui.Node{ self.lock, self.unlock }) |wrapper| {
        wrapper.setDisplay(.none);
        try toolbar.appendChild(cx.allocator, wrapper);
    }
    const document_menu = try self.mountMore(scope, toolbar, &.{
        try self.menuItem(scope, "切换阅读模式", .toggle_reading_mode, false),
        try self.menuItem(scope, "查看源码", .toggle_source, false),
        try self.menuItem(scope, "查看当前图片", .preview_editor_image, false),
        try self.menuItem(scope, "导出 HTML…", .{ .export_document = .{ .format = .html } }, false),
        try self.menuItem(scope, "导出 PDF…", .{ .export_document = .{ .format = .pdf } }, false),
        try self.menuItem(scope, "另存为 Markdown…", .{ .export_document = .{ .format = .markdown } }, false),
        try self.menuItem(scope, "最近删除", .{ .manage = .recent }, false),
    }, "notes.document.toolbar.more");
    document_menu.button.behavior.interaction.pointer_down_focus = .preserve;
    self.document_menu = document_menu.wrapper;
    const reading_btn = try self.actionButton(scope, .toggle_reading_mode, "切换阅读模式 (⌘E)", ui.icons.book_open, true, "notes.document.reading");
    reading_btn.behavior.interaction.pointer_down_focus = .preserve;
    self.reading_button = try self.toolHint(reading_btn, "切换阅读模式 (⌘E)");
    self.reading_button.setStyle(cx.allocator, .corner_radius, .{ .all = 14 });
    self.reading_button.setDisplay(.none);
    try toolbar.insertChildBefore(cx.allocator, self.reading_button, self.lock);
    self.find_button = try self.toolHint(try self.actionButton(scope, .find_document, "搜索当前文档", ui.icons.search, true, "notes.find.open"), "搜索当前文档 (⌘F)");
    self.source_button = try self.toolHint(try self.actionButton(scope, .toggle_source, "切换 Markdown 源码", ui.icons.file_code, true, "notes.document.source"), "切换 Markdown 源码");
    self.source_button.behavior.interaction.pointer_down_focus = .preserve;
    self.recent_button = try self.toolHint(try self.actionButton(scope, .{ .manage = .recent }, "最近删除", ui.icons.trash_2, true, "notes.document.recent"), "最近删除");
    const export_menu = try self.mountExportMenu(scope, toolbar);
    export_menu.button.behavior.interaction.pointer_down_focus = .preserve;
    self.export_button = export_menu.wrapper;
    self.find_button.setDisplay(.none);
    try toolbar.insertChildBefore(cx.allocator, self.find_button, self.lock);
    const copy_ref = try self.actionButton(scope, .copy_note_reference, "复制笔记引用", @import("../../ui/note_reference_icon.zig").asset, true, "notes.document.copy-reference");
    copy_ref.setPointerDownFocus(.preserve);
    self.copy_reference_button = try self.toolHint(copy_ref, "复制笔记引用");
    self.copy_reference_button.setDisplay(.none);
    try toolbar.appendChild(cx.allocator, self.copy_reference_button);
    self.export_button.setDisplay(.none);
    for ([_]*ui.Node{ self.source_button, self.recent_button }) |button| {
        button.setDisplay(.none);
        try toolbar.appendChild(cx.allocator, button);
    }

    self.banner = try ui.box(cx, S.row(38, 8), .{});
    self.banner.setStyleInline(cx.allocator, .{
        .width = .{ .fit = .{} },
        .align_self = .stretch,
        .margin = .{ .left = 24, .right = 24 },
        .padding = .{ .left = 12, .right = 4 },
        .background = S.theme.states().feedback_warn,
        .border = .{ .radius = 8 },
    });
    self.banner.setDisplay(.none);
    try self.main.appendChild(cx.allocator, self.banner);
    const error_icon = try ui.iconTint(cx, ui.icons.circle_alert, S.theme.current().warn_ink, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .flex_shrink = 0 });
    try self.banner.appendChild(cx.allocator, error_icon);
    try scope.createEffect(.{ .banner = self.banner, .icon = error_icon, .theme = try cx.themeSignal(scope) }, struct {
        fn run(ctx: anytype) void {
            _ = ctx.theme.get();
            ctx.banner.setBackground(S.theme.states().feedback_warn);
            _ = ctx.icon.setTint(S.theme.current().warn_ink);
        }
    }.run);
    self.error_text = try ui.text(cx, "", S.text(13, 500, S.theme.current().warn_ink));
    S.theme.bindInk(self.error_text, "warn_ink");
    self.error_text.setStyleInline(cx.allocator, .{ .width = .fill(), .min_width = 0 });
    self.error_text.meta.ownership.meta.test_id = "notes.save.error";
    try self.banner.appendChild(cx.allocator, self.error_text);
    self.retry = try ui.widgets.Button(.{
        .variant = .ghost,
        .label = "重试",
        .a11y_label = "重试保存",
        .icon_asset = ui.icons.refresh_cw,
        .icon_size = @as(f32, 16),
        .base_style = ui.BoxStyle{ .width = .{ .px = 72 }, .height = .{ .px = 28 }, .padding = .{}, .border = .{ .radius = 14 } },
        .on_click = cx.on(View, self, View.retrySave),
    }).mount(scope, cx);
    self.retry.meta.ownership.meta.test_id = "notes.save.retry";
    try self.banner.appendChild(cx.allocator, self.retry);
    self.export_status = try ui.text(cx, "", S.text(13, 500, S.theme.current().fg_2));
    S.theme.bindInk(self.export_status, "fg_2");
    self.export_status.setStyle(cx.allocator, .margin, .{ .left = 24, .right = 24 });
    self.export_status.meta.ownership.meta.test_id = "notes.export.status";
    self.export_status.setDisplay(.none);
    try self.main.appendChild(cx.allocator, self.export_status);

    const body_scroll = try ui.widgets.ScrollArea(.{ .rubber_band_y = false }).mount(scope, cx);
    self.body_scroll = body_scroll;
    body_scroll.container.behavior.events.on_click = cx.on(View, self, View.clickBodyBackground);
    body_scroll.container.behavior.events.on_drop = ui.Cx.dropHandlerFrom(View, self, View.onDropFiles);
    body_scroll.container.meta.ownership.meta.test_id = "notes.document.scroll";
    body_scroll.content.style.flex_shrink = 0;
    self.body = try ui.box(cx, S.stack(18), .{});
    try body_scroll.content.appendChild(cx.allocator, self.body);
    self.body_content = self.body;
    try self.main.appendChild(cx.allocator, body_scroll.container);
    if (PluginWindowHost.forCx(cx)) |win_host| {
        if (win_host.native_web_surface) {
            if (web_editor_mod.Surface.create(cx.allocator, store, View.onWebEditorEvent, self)) |web| {
                self.web_editor = web;
                const slot = try ui.box(cx, .{
                    .width = .fill(),
                    .height = .fill(),
                    .flex = 1,
                    .min_height = 0,
                    .display = .none,
                }, .{});
                slot.meta.ownership.meta.test_id = "notes.editor.web";
                slot.behavior.interaction.focusable = true;
                slot.behavior.interaction.tab_index = 0;
                slot.behavior.events.on_drop = ui.Cx.dropHandlerFrom(View, self, View.onDropFiles);
                try self.main.appendChild(cx.allocator, slot);
                self.web_slot = slot;
                const cards_backdrop = try ui.box(cx, .{
                    .position = .absolute,
                    .inset = .{ .top = .{ .px = 0 }, .right = .{ .px = 0 }, .bottom = .{ .px = 0 }, .left = .{ .px = 0 } },
                    .width = .fill(),
                    .height = .fill(),
                    .direction = .row,
                    .gap = S.shell_styles.layoutMetrics().gap,
                    .hit_behavior = .pass_through,
                    .z_index = 0,
                }, .{});
                cards_backdrop.meta.ownership.meta.test_id = "notes.cards.backdrop";
                const side_card = try ui.boxStyled(cx, S.shell_styles.sidebar, .{});
                side_card.meta.ownership.meta.test_id = "notes.card.sidebar";
                S.shell_styles.markGlass(side_card);
                side_card.setStyleInline(cx.allocator, .{
                    .width = .{ .px = S.directory_width },
                    .height = .fill(),
                    .flex_shrink = 0,
                    .hit_behavior = .pass_through,
                });
                const content_card = try ui.boxStyled(cx, S.shell_styles.pane, .{});
                content_card.meta.ownership.meta.test_id = "notes.card.content";
                S.shell_styles.markGlass(content_card);
                content_card.setStyleInline(cx.allocator, .{
                    .width = .fill(),
                    .height = .fill(),
                    .flex = 1,
                    .min_width = 0,
                    .min_height = 0,
                    .hit_behavior = .pass_through,
                });
                try cards_backdrop.appendChild(cx.allocator, side_card);
                try cards_backdrop.appendChild(cx.allocator, content_card);
                try self.root.insertChildBefore(cx.allocator, cards_backdrop, self.main);
                self.web_cards_backdrop = cards_backdrop;
                self.web_sidebar_card = side_card;
                self.web_content_card = content_card;
                self.syncWebCardsBackdrop();
                self.toolbar.setDisplay(.none);
                body_scroll.container.setDisplay(.none);
                slot.setDisplay(.flex);
            } else |_| {}
        }
    }
    self.search = try search_view.Search.mount(cx, scope, store, .{ .context = self, .back = View.searchBack, .open = View.searchOpen });
    try self.root.appendChild(cx.allocator, self.search.root);

    // A dismiss barrier owns pointer hits, not button visuals. applyLayout owns
    // its live bounds and visibility in all header and directory modes.
    self.directory_shield = try ui.box(cx, .{
        .position = .absolute,
        .display = .none,
        .width = .fill(),
        .height = .fill(),
        .background = ui.Color.TRANSPARENT,
        .hit_behavior = .@"opaque",
        .z_index = 1,
    }, .{});
    self.directory_shield.meta.ownership.meta.test_id = "notes.navigation.dismiss";
    self.directory_shield.behavior.interaction.a11y = .{ .role = .button, .label = "收起目录" };
    self.directory_shield.behavior.events.on_click = cx.on(View, self, struct {
        fn click(view: *View) void {
            view.enqueue(.dismiss_card);
        }
    }.click);
    try self.root.appendChild(cx.allocator, self.directory_shield);

    self.tree = try ui.box(cx, S.navigation(false), .{});
    self.tree.meta.ownership.meta.test_id = "notes.navigation";
    self.tree.behavior.interaction.focusable = true;
    self.tree.behavior.interaction.tab_index = -1;
    try S.theme.bindMaterial(cx, scope, self.tree, "surface_1");
    self.tree.setDisplay(.none);
    const header = try ui.box(cx, S.row(S.directory_header_height, 6), .{});
    self.directory_header = header;
    header.meta.ownership.meta.test_id = "notes.navigation.legacy-header";
    header.setStyleInline(cx.allocator, .{ .padding = .{ .left = 16, .right = 8 } });
    const label = try ui.text(cx, "笔记库", S.text(14, 650, S.theme.current().fg_1));
    S.theme.bindInk(label, "fg_1");
    label.setStyleInline(cx.allocator, .{ .width = .fill() });
    try header.appendChild(cx.allocator, label);
    self.directory_add = try self.actionButton(scope, .{ .create = .library }, "新建目录", ui.icons.plus, true, "notes.directory.add");
    try header.appendChild(cx.allocator, self.directory_add);
    try self.tree.appendChild(cx.allocator, header);
    const create_library = try scope.createState(Click, .{ .view = self, .action = .{ .create = .library } });
    self.tree_header = try sidebar_header.View.mount(cx, scope, .{
        .icon = ui.icons.notebook,
        .title = "笔记库",
        .on_create = cx.on(Click, create_library, Click.invoke),
        .on_search_changed = cx.on(View, self, View.treeSearchChanged),
        .value = self.tree_query,
        .id_prefix = "notes.navigation",
        .search_label = "搜索目录和笔记",
        .search_placeholder = "搜索目录或笔记…",
        .create_label = "新建目录",
    });
    self.tree_header.title.meta.ownership.meta.test_id = "notes.navigation.title";
    self.tree_header.icon.meta.ownership.meta.test_id = "notes.navigation.icon";
    self.tree_header.create_button.meta.ownership.meta.test_id = "notes.directory.add";
    self.tree_header.root.setDisplay(.none);
    try self.tree.insertChildBefore(cx.allocator, self.tree_header.root, header);
    const tree_scroll = try ui.widgets.ScrollArea(.{ .padding = .{ .left = 8, .right = 8, .bottom = 8 } }).mount(scope, cx);
    self.tree_scroll = tree_scroll;
    tree_scroll.container.meta.ownership.meta.test_id = "notes.navigation.scroll";
    self.tree_content = try ui.box(cx, S.stack(2), .{});
    try tree_scroll.content.appendChild(cx.allocator, self.tree_content);
    try self.tree.appendChild(cx.allocator, tree_scroll.container);
    try self.root.insertChildBefore(cx.allocator, self.tree, self.main);

    self.outline_card = try ui.box(cx, .{}, .{});
    self.outline_card.meta.ownership.meta.test_id = "notes.outline";
    try S.theme.bindMaterial(cx, scope, self.outline_card, "surface_1");
    self.outline_card.setDisplay(.none);
    var outline_header_style = S.row(S.outline_header_height, 0);
    outline_header_style.padding = .{ .left = 14, .right = 14 };
    const outline_header = try ui.box(cx, outline_header_style, .{});
    const outline_title = try ui.text(cx, "目录", S.text(13, 650, S.theme.current().fg_1));
    outline_title.meta.ownership.meta.test_id = "notes.outline.title";
    S.theme.bindInk(outline_title, "fg_1");
    try outline_header.appendChild(cx.allocator, outline_title);
    try self.outline_card.appendChild(cx.allocator, outline_header);
    const outline_scroll = try ui.widgets.ScrollArea(.{ .padding = ui.Padding.all(S.outline_padding), .rubber_band_y = false }).mount(scope, cx);
    self.outline_rows = try ui.box(cx, S.stack(S.outline_row_gap), .{});
    try outline_scroll.content.appendChild(cx.allocator, self.outline_rows);
    try self.outline_card.appendChild(cx.allocator, outline_scroll.container);
    try self.root.insertChildBefore(cx.allocator, self.outline_card, self.tree);
    self.outline_button = try self.actionButton(scope, .toggle_outline, "文档标题目录", ui.icons.list_tree, true, "notes.outline.toggle");
    self.outline_hint = try self.toolHint(self.outline_button, "文档标题目录");
    self.outline_hint.setDisplay(.none);
    try toolbar.appendChild(cx.allocator, self.outline_hint);
    self.find_view = try terminal_search.mount(cx, scope, &self.find_model, .{
        .context = self,
        .placeholder = "搜索当前文档…",
        .input_label = "搜索当前文档",
        .on_query = View.findQuery,
        .on_next = View.findNext,
        .on_previous = View.findPrevious,
        .on_close = View.findClose,
    });
    self.find_view.root.meta.ownership.meta.test_id = "notes.find";
    self.find_view.input_result.input_container.meta.ownership.meta.test_id = "notes.find.query";
    self.find_view.count.meta.ownership.meta.test_id = "notes.find.count";
    for (self.find_view.actions, [_][]const u8{ "notes.find.previous", "notes.find.next", "notes.find.close" }) |button, id| button.meta.ownership.meta.test_id = id;
    self.find_view.root.setStyle(cx.allocator, .inset, .{ .top = .{ .px = 4 }, .right = .{ .px = 8 } });
    self.find_view.root.setDisplay(.none);
    try self.root.appendChild(cx.allocator, self.find_view.root);

    self.toggle = try self.actionButton(scope, .toggle_tree, "显示或隐藏笔记库", ui.icons.panel_left, true, "notes.navigation.toggle");
    self.toggle.setStyleInline(cx.allocator, View.directoryTogglePosition());
    try self.root.appendChild(cx.allocator, self.toggle);
    self.settings = try editor_settings.Settings.mount(cx, scope, store, cx.on(View, self, View.settingsChanged));
    self.settings.popup.wrapper.setStyleInline(cx.allocator, .{ .position = .absolute });
    try self.root.appendChild(cx.allocator, self.settings.popup.wrapper);
    self.manager = try management.Manager.mount(cx, scope, self.root, store, .{ .context = self, .apply = View.applyManagement });
    try self.mountModal();
    try self.mountLockChoice();
    const image_modal = try ui.widgets.Modal(.{
        .open = self.image_open,
        .width = @max(240, cx.viewport.width - 64),
        .max_height = @max(160, cx.viewport.height - 32),
        .managed_focus = false,
        .on_open_change = cx.on(View, self, View.imageModalChanged),
    }).mount(scope, cx);
    if (!image_modal.portaled) try self.root.appendChild(cx.allocator, image_modal.overlay);
    _ = try scoped_modal.bind(cx, scope, image_modal, .{ .owner = .{ .node = self.root } });
    image_modal.dialog.meta.ownership.meta.test_id = "notes.document.image-viewer";
    self.image_modal_dialog = image_modal.dialog;
    self.image_modal_node = try ui.box(cx, .{ .flex_shrink = 0 }, .{});
    try image_modal.body.appendChild(cx.allocator, self.image_modal_node);
    try request.slot.appendChild(cx.allocator, self.root);
    try cx.addAfterLayoutHook(self, View.afterLayout);
    return .{ .context = self, .vtable = &vtable };
}

test {
    _ = editor;
    _ = rich_projection;
    _ = editor_images;
    _ = management;
    _ = document_export;
}

test "notes assistant commits refresh the live canvas and tree while retaining focus and local drafts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("工作");
    _ = try store.changeLibrary(library, 1, .{ .ai_writable = true });
    const created = try store.createAssistantNote(library, null, .{ .title = "原文", .body_md = "原文内容" }, null);
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 828);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, created.key));
    layoutTestFrames(cx);
    const input = view.input.?;
    const lease = view.lease.?;
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection(3, 3));

    const updated = try store.updateAssistantNote(created.key, created.revision, .{ .title = "更新标题", .body_md = "更新后的正文" }, null);
    _ = try store.createAssistantNote(library, null, .{ .title = "新笔记", .body_md = "完整的新正文" }, null);
    notifyCommitted(instance);
    layoutTestFrames(cx);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(input.input, cx.focus_manager.getFocused().?);
    try std.testing.expectEqual(lease, view.lease.?);
    try std.testing.expectEqualStrings("更新后的正文", input.state.getText());
    try std.testing.expectEqualStrings("更新标题", view.title_value.?.peek());
    try std.testing.expectEqual(@as(usize, 3), input.state.cursor.offset);
    try std.testing.expectEqual(@as(usize, 2), view.tree_content.children.items[1].children.items.len);

    instance.vtable.presentation_changed.?(instance.context, .hidden);
    const hidden = try store.updateAssistantNote(created.key, updated.revision, .{ .title = "后台更新", .body_md = "隐藏时更新的内容" }, null);
    notifyCommitted(instance);
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("更新后的正文", input.state.getText());
    instance.vtable.presentation_changed.?(instance.context, .active);
    cx.advanceFrameClock();
    cx.layout();
    _ = View.afterLayout(view, 0, false);
    // The reactivated document is refreshed at layout time. The accessibility
    // view must already refer to the live mirror even before the first paint.
    const updated_text = input.state.getText();
    const ax_value = input.input.behavior.interaction.a11y.?.value_text.?;
    try std.testing.expectEqual(updated_text.ptr, ax_value.ptr);
    try std.testing.expectEqual(updated_text.len, ax_value.len);
    try std.testing.expectEqualStrings("隐藏时更新的内容", updated_text);
    _ = cx.render();
    layoutTestFrames(cx);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqualStrings("隐藏时更新的内容", input.state.getText());

    cx.setFocus(input.input);
    cx.handleImePreedit("候选", "候选".len);
    const composing = try store.updateAssistantNote(created.key, hidden.revision, .{ .title = "组字期间更新", .body_md = "组字结束后显示" }, null);
    notifyCommitted(instance);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.imeIsComposing());
    try std.testing.expectEqual(hidden.revision, (try documents.state(lease)).stamp.base_revision);
    input.state.cancelImeComposition();
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("组字结束后显示", input.state.getText());

    try std.testing.expect(input.state.setAccessibilitySelection(0, 0));
    cx.handleTextInput("未保存的");
    view.cancelSaveTimer();
    const local = try a.dupe(u8, input.state.getText());
    defer a.free(local);
    _ = try store.updateAssistantNote(created.key, composing.revision, .{ .title = "再次更新", .body_md = "AI 已保存的新正文" }, null);
    notifyCommitted(instance);
    layoutTestFrames(cx);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqualStrings(local, input.state.getText());
    try std.testing.expectEqualStrings(local, (try documents.snapshot(lease)).body_md);
    try std.testing.expectError(error.RevisionChanged, documents.flush(lease));
    try std.testing.expect((try documents.state(lease)).dirty);
}

test "notes HTML and PDF view capture only landed local draft and reject a late menu click" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const lib = try store.createLibrary("笔记导出测试");
    const key = try store.createNote(lib, null, "导出测试");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "导出测试", .body_md = "已保存" } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection(0, 0));
    cx.handleTextInput("未保存的");
    const visible = try view.captureDocumentExport();
    defer visible.deinit();
    try std.testing.expectEqualStrings("未保存的已保存", visible.body);
    try std.testing.expect(view.export_picker == null and view.export_job == null);
    var committed = try store.loadNote(a, key, .active);
    defer committed.deinit();
    try std.testing.expectEqualStrings("已保存", committed.value.body_md);
    cx.handleImePreedit("候选", "候选".len);
    try std.testing.expectError(error.InputComposition, view.captureDocumentExport());
    input.state.cancelImeComposition();
    cx.handleTextInput("后来");
    try std.testing.expectEqualStrings("未保存的已保存", visible.body);
    try std.testing.expectEqualStrings("未保存的后来已保存", input.state.getText());
    view.enqueue(.{ .export_document = .{ .format = .pdf } });
    const click_on_original = view.pending.?;
    view.pending = null;
    view.enqueue(.{ .export_document = .{ .format = .markdown } });
    const save_original_markdown = view.pending.?;
    view.pending = null;
    const another = try store.createNote(lib, null, "另一笔记");
    try view.selectNote(another);
    try std.testing.expectError(error.RevisionChanged, view.perform(click_on_original));
    try std.testing.expectError(error.RevisionChanged, view.perform(save_original_markdown));
    try std.testing.expect(view.export_picker == null and view.export_job == null);
}

test "notes PDF view publishes a confirmed snapshot with supported math and does not mutate the draft" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "isolated", .default_dir);
    try temporary.dir.createDir(io, "output", .default_dir);
    var private = try temporary.dir.openDir(io, "isolated", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const lib = try store.createLibrary("导出测试");
    const key = try store.createNote(lib, null, "点击时正文");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "点击时正文", .body_md = "正文。\r\n\r\n公式 $x^2$" } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const text = view.input.?;
    const root = try temporary.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "output", "export.pdf" });
    defer a.free(path);
    var name: [192:0]u8 = undefined;
    const snapshot = try view.captureDocumentExport();
    try std.testing.expectEqualStrings("点击时正文.pdf", snapshot.suggestedName(.pdf, &name));
    try std.testing.expectEqualStrings("点击时正文.html", snapshot.suggestedName(.html, &name));
    try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(io, "output/export.pdf", .{}));

    // Simulate only the already-confirmed picker result; no real save panel.
    try view.acceptExportSelection(snapshot, .pdf, path);
    const job = view.export_job.?;
    try std.testing.expectEqualStrings("正在导出 PDF…", view.export_status.getText().?.content);
    cx.setFocus(text.input);
    try std.testing.expect(text.state.setAccessibilitySelection(0, 0));
    cx.handleTextInput("后来增加的");
    while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    try std.testing.expectEqual(@as(usize, 1), (try job.result).pages);
    try std.testing.expectEqual(@as(usize, 0), (try job.result).source_fallbacks);
    view.pollDocumentExport();
    try std.testing.expect(view.export_job == null);
    try std.testing.expectEqualStrings("PDF 已导出", view.export_status.getText().?.content);
    try std.testing.expect(std.mem.startsWith(u8, text.state.getText(), "后来增加的正文"));
    const bytes = try temporary.dir.readFileAlloc(io, "output/export.pdf", a, .limited(512 * 1024));
    defer a.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "%PDF-"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, bytes, "\r\n"), "%%EOF"));
    var committed = try store.loadNote(a, key, .active);
    defer committed.deinit();
    try std.testing.expectEqualStrings("正文。\r\n\r\n公式 $x^2$", committed.value.body_md);
    var status: [512]u8 = undefined;
    try std.testing.expectEqualStrings("已将「旧笔记」导出为 PDF，2 处保留为原文", View.exportFeedback(.pdf, .{ .source_fallbacks = 2 }, "旧笔记", &status));
}

test "notes window rail retains tree editor lease and selection outside the document root" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const key = try store.createNote(try store.createLibrary("工作"), null, "文档");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "文档", .body_md = "abcdef" } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = 12, .padding = ui.Padding.all(12) }, .{});
    const rail = try ui.box(cx, .{ .width = .{ .px = S.directory_width }, .height = .fill(), .flex_shrink = 0 }, .{});
    const pane = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .padding = .{ .top = 48, .left = 12 }, .min_width = 0 }, .{});
    try cx.root.?.appendChild(a, rail);
    try cx.root.?.appendChild(a, pane);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{ .cx = cx, .scope = scope, .slot = pane, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
    var mounted = true;
    defer if (mounted) instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    const input = view.input.?;
    const lease = view.lease.?;
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection(2, 4));
    const rail_host = instance.vtable.set_workspace_rail_host.?;
    try std.testing.expect(rail_host(instance.context, rail));
    try std.testing.expect(!rail_host(instance.context, rail));
    layoutTestFrames(cx);
    try std.testing.expectEqual(rail, view.tree.parent.?);
    for ([_]*ui.Node{ view.toggle, view.directory_add }) |button| {
        try std.testing.expectEqual(@as(f32, 8), button.style.border.radius);
        try std.testing.expectEqual(@as(f32, 8), button.style.hit_shape().rounded_rect);
        try std.testing.expectEqual(@as(f32, 8), button.style.clip_shape().rounded_rect);
    }
    // The fixed title bar owns the rail's show/hide control while the rail is
    // hosted, so the card keeps no duplicate of it.
    try std.testing.expect(instance.vtable.workspace_rail_toggle_node.?(instance.context) == null);
    try std.testing.expect(!view.toggle.isDisplayedInTree());
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(lease, view.lease.?);
    try std.testing.expectEqual(@as(usize, 4), input.state.cursor.offset);
    try std.testing.expectEqual(@as(?usize, 2), input.state.cursor.anchor);
    // The card starts on the content card's top edge: only the rail's own
    // inner padding sits above its header, not the title bar's height.
    try std.testing.expectApproxEqAbs(@as(f32, 12), view.tree.globalRect().y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 876), view.tree.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 21), view.tree_header.root.globalRect().y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 28), view.tree_header.root.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 35), view.tree_header.icon.globalRect().y + view.tree_header.icon.globalRect().h / 2, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 274), view.root.globalRect().x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 60), view.root.globalRect().y, 0.01);
    try std.testing.expect(toggleDirectory(instance));
    layoutTestFrames(cx);
    try std.testing.expect(!view.tree_open);
    try std.testing.expect(instance.vtable.workspace_rail_toggle_node.?(instance.context) == null);
    try std.testing.expectEqual(input.input, cx.focus_manager.getFocused().?);
    view.enqueue(.browse_tree);
    layoutTestFrames(cx);
    try std.testing.expect(view.tree_open and view.card == .none);
    try std.testing.expect(rail_host(instance.context, null));
    layoutTestFrames(cx);
    try std.testing.expectEqual(view.root, view.tree.parent.?);
    for ([_]*ui.Node{ view.toggle, view.directory_add }) |button| {
        try std.testing.expectEqual(@as(f32, 14), button.style.border.radius);
        try std.testing.expectEqual(@as(f32, 14), button.style.hit_shape().rounded_rect);
        try std.testing.expectEqual(@as(f32, 14), button.style.clip_shape().rounded_rect);
    }
    try std.testing.expect(instance.vtable.workspace_rail_toggle_node.?(instance.context) == null);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(lease, view.lease.?);
    try std.testing.expect(rail_host(instance.context, rail));
    layoutTestFrames(cx);
    mounted = false;
    instance.vtable.unmount(instance.context);
    try std.testing.expectEqual(@as(usize, 0), rail.children.items.len);
}

test "notes directory search retains matching ancestors and restores collapsed branches without replacing the editor" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const work = try store.createLibrary("工作");
    const deploy = try store.createFolder(work, null, "部署", 1);
    const database = try store.createFolder(work, deploy, "数据库", 2);
    const key = try store.createNote(work, database, "PostgreSQL 教程");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "PostgreSQL 教程", .body_md = "abcdef" } });
    _ = try store.createNote(work, null, "随笔");
    _ = try store.createNote(try store.createLibrary("生活"), null, "购物");
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1440, 900);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row }, .{});
    const rail = try ui.box(cx, .{ .width = .{ .px = 238 }, .height = .fill(), .flex_shrink = 0 }, .{});
    const pane = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    try cx.root.?.appendChild(a, rail);
    try cx.root.?.appendChild(a, pane);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{ .cx = cx, .scope = scope, .slot = pane, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    const view = from(instance).?;
    _ = View.setWorkspaceRailHost(view, rail);
    layoutTestFrames(cx);
    const input = view.input.?;
    const lease = view.lease.?;
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection(2, 4));
    try view.collapsed_branches.append(a, .{ .library = work });
    const metadata = view.tree_metadata.?;
    const revision = input.state.doc.revision;
    const counts = view.render_counts;
    view.treeSearchChanged("postgresql");
    layoutTestFrames(cx);
    for ([_][]const u8{ "工作", "部署", "数据库", "PostgreSQL 教程" }) |name| try std.testing.expect(NotePaintFrames.visible(view.tree_content, name));
    for ([_][]const u8{ "随笔", "生活", "购物" }) |name| try std.testing.expect(!NotePaintFrames.visible(view.tree_content, name));
    view.treeSearchChanged("部署");
    layoutTestFrames(cx);
    try std.testing.expect(NotePaintFrames.visible(view.tree_content, "PostgreSQL 教程"));
    view.treeSearchChanged("工作");
    layoutTestFrames(cx);
    try std.testing.expect(NotePaintFrames.visible(view.tree_content, "随笔"));
    view.treeSearchChanged("不存在");
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 0), view.tree_content.children.items.len);
    view.treeSearchChanged("");
    layoutTestFrames(cx);
    try std.testing.expect(NotePaintFrames.visible(view.tree_content, "生活"));
    try std.testing.expect(!NotePaintFrames.visible(view.tree_content, "PostgreSQL 教程"));
    try std.testing.expect(view.collapsedIndex(.{ .library = work }) != null);
    view.tree_header.setExpanded(true);
    layoutTestFrames(cx);
    try std.testing.expectEqual(view.tree_header.search_input.input_container, cx.focus_manager.getFocused().?);
    cx.handleTextInput("postgresql");
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("postgresql", view.treeQuery());
    try std.testing.expect(NotePaintFrames.visible(view.tree_content, "PostgreSQL 教程"));
    cx.handleKeyDown(.b, .{ .super = true });
    cx.handleKeyDown(.a, .{ .super = true });
    cx.handleImePreedit("ni", 2);
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("postgresql", view.treeQuery());
    cx.handleImeCommit("数据库");
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("数据库", view.treeQuery());
    cx.handleKeyDown(.delete, .{});
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("数据", view.treeQuery());
    // The clear control lives inside its hover-hint shell.
    const clear_button = view.tree_header.search_clear.children.items[0].children.items[0];
    clear_button.behavior.events.on_click.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("", view.treeQuery());
    try std.testing.expect(view.tree_header.expanded);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(lease, view.lease.?);
    try std.testing.expectEqual(@as(usize, 4), input.state.cursor.offset);
    try std.testing.expectEqual(@as(?usize, 2), input.state.cursor.anchor);
    try std.testing.expectEqualStrings("abcdef", input.state.getText());
    try std.testing.expectEqual(metadata, view.tree_metadata.?);
    try std.testing.expectEqual(revision, input.state.doc.revision);
    try std.testing.expectEqual(counts.parses, view.render_counts.parses);
    try std.testing.expectEqual(counts.mounts, view.render_counts.mounts);
    try std.testing.expectEqual(counts.decodes, view.render_counts.decodes);
    cx.handleKeyDown(.f, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqual(Card.search, view.card);
    try std.testing.expectEqualStrings("abcdef", input.state.getText());
}

test "notes empty renderer stays blank and restores existing documents when reactivated" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 828);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{ .cx = cx, .scope = scope, .slot = cx.root.?, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try std.testing.expect(view.key == null);
    try std.testing.expectEqual(@as(usize, 0), view.body_content.children.items.len);
    const empty = try store.listLibraryIds(a, .active);
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    // A retained empty float can precede notes imported or opened elsewhere.
    // No last-document record is required for the first upgrade restore.
    instance.vtable.presentation_changed.?(instance.context, .hidden);
    const key = try store.createNote(try store.createLibrary("工作"), null, "上次文档");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "上次文档", .body_md = "原有内容" } });
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try std.testing.expectEqual(key, view.key.?);
    const input = view.input.?;
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection(3, 6));
    instance.vtable.presentation_changed.?(instance.context, .hidden);
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(@as(usize, 6), input.state.cursor.offset);
    try std.testing.expectEqual(@as(?usize, 3), input.state.cursor.anchor);
}

fn findTestId(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |actual| if (std.mem.eql(u8, actual, id)) return node;
    for (node.children.items) |child| if (findTestId(child, id)) |found| return found;
    return null;
}

test "notes renderer preserves the live Textarea and blocks navigation on save failure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    var feedback: TestFeedback = .{};
    const library = try store.createLibrary("运维");
    const first = try store.createNote(library, null, "生产证书");
    const second = try store.createNote(library, null, "故障记录");

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 828);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(1), .generation = 1 };
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = owner,
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
        .save_feedback = cx.on(TestFeedback, &feedback, TestFeedback.report),
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    const view = from(instance).?;
    try std.testing.expect(openNote(instance, first));
    try cx.setTestFrameStep(16);
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(S.directory_width, view.tree.globalRect().w);
    try std.testing.expectEqual(@as(f32, 904), view.main.globalRect().w);
    try std.testing.expectEqual(view.root.globalRect().x, view.tree.globalRect().x);
    try std.testing.expectEqual(view.tree.globalRect().x + view.tree.globalRect().w + S.directory_gap, view.main.globalRect().x);
    try std.testing.expectApproxEqAbs(S.toolbar_height, view.toolbar.globalRect().h, 0.01);
    try std.testing.expectApproxEqAbs(view.main.globalRect().x + S.floating_header_padding, view.path_library_icon.globalRect().x, 0.01);
    try std.testing.expectApproxEqAbs(view.main.globalRect().x + S.floating_title_left, view.path_library.globalRect().x, 0.01);
    const root_directory = view.tree_content.children.items[0];
    const descendants = view.tree_content.children.items[1];
    const branch = findTestId(root_directory, "notes.directory.branch") orelse return error.MissingBranch;
    branch.behavior.events.on_click.?.invoke();
    try std.testing.expectEqual(.none, descendants.style.display);
    branch.behavior.events.on_click.?.invoke();
    try std.testing.expectEqual(.flex, descendants.style.display);
    const controls = view.tree_actions.items[0].controls;
    try std.testing.expectEqual(.none, controls.style.display);
    root_directory.behavior.events.on_hover.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expectEqual(.flex, controls.style.display);
    root_directory.behavior.events.on_leave.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expectEqual(.none, controls.style.display);
    const active = view.input.?.input;
    cx.setFocus(active);
    cx.handleTextInput("运行 `nginx -t`");
    for (0..12) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(active, view.input.?.input);
    try std.testing.expectEqualStrings("运行 `nginx -t`", (try documents.snapshot(view.lease.?)).body_md);
    try std.testing.expectEqualStrings("运行 `nginx -t`", view.input.?.state.getText());
    try std.testing.expectEqual(active, cx.focus_manager.getFocused().?);

    const generation = (try documents.state(view.lease.?)).body_generation;
    const end = "运行 `nginx -t`".len;
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(0, @intCast(end)));
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(view.source_mode);
    try std.testing.expectEqual(active, view.input.?.input);
    try std.testing.expectEqual(@as(?usize, 0), view.input.?.state.cursor.anchor);
    try std.testing.expectEqual(end, view.input.?.state.cursor.offset);
    try std.testing.expectEqual(generation, (try documents.state(view.lease.?)).body_generation);
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(@intCast(end), @intCast(end)));
    cx.handleTextInput("\n\n附录 🧪");
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(!view.source_mode);
    try std.testing.expectEqual(active, view.input.?.input);
    try std.testing.expectEqualStrings("运行 `nginx -t`\n\n附录 🧪", view.input.?.state.getText());
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expectEqualStrings("运行 `nginx -t`", view.input.?.state.getText());
    try std.testing.expectEqualStrings("运行 `nginx -t`", (try documents.snapshot(view.lease.?)).body_md);

    var denied = io.vtable.*;
    denied.dirRename = TestIo.failRename;
    store.io.vtable = &denied;
    try std.testing.expectError(error.AccessDenied, instance.vtable.prepare_close.?(instance.context));
    try std.testing.expectError(error.AccessDenied, view.selectNote(second));
    try std.testing.expectEqual(active, view.input.?.input);
    try std.testing.expectEqual(first, view.key.?);
    try std.testing.expect((try documents.snapshot(view.lease.?)).dirty);

    store.io = io;
    try instance.vtable.prepare_close.?(instance.context);
    try view.selectNote(second);
    var saved = try store.loadNote(a, first, .active);
    defer saved.deinit();
    try std.testing.expectEqualStrings("运行 `nginx -t`", saved.value.body_md);

    for (0..4) |_| {
        cx.layout();
        _ = cx.render();
    }
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const image_input = view.input.?.input;
    cx.setFocus(image_input);
    try view.queueImport(.{ .clipboard = png });
    for (0..100) |_| {
        if (view.import_job.?.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(view.import_job.?.done.load(.acquire));
    if (view.import_timer) |timer| cx.clearTimer(timer);
    View.importPoll(view);
    const image_text = try a.dupe(u8, view.input.?.state.getText());
    defer a.free(image_text);
    try std.testing.expectEqual(image_input, view.input.?.input);
    try std.testing.expectEqual(image_input, cx.focus_manager.getFocused().?);
    try std.testing.expect(std.mem.endsWith(u8, image_text, "\n\n"));
    try std.testing.expectEqual(image_text.len, view.input.?.state.cursor.offset);
    // A document opened directly in the editor has no reading-mode images.
    // Its Cmd+Return preview must still decode and open the imported image.
    const PreviewBackend = struct {
        fn create(_: *anyopaque, width: u32, height: u32) !u32 {
            try std.testing.expectEqual(@as(u32, 1), width);
            try std.testing.expectEqual(@as(u32, 1), height);
            return 1;
        }
        fn update(_: *anyopaque, _: u32, pixels: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 4), pixels.len);
        }
        fn release(_: *anyopaque, _: u32) void {}
    };
    view.texture_backend = .{ .context = view, .create = PreviewBackend.create, .update = PreviewBackend.update, .release = PreviewBackend.release };
    try std.testing.expectEqual(@as(usize, 0), view.images.items.len);
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(0, 0));
    cx.handleKeyDown(.@"return", .{ .super = true });
    for (0..100) |_| {
        layoutTestFrames(cx);
        if (view.image_open.peek()) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(view.image_open.peek());
    try std.testing.expect(view.viewed_image == view.editor_image.?.image);
    view.clearEditorImage();
    for (0..100) |_| {
        layoutTestFrames(cx);
        if (view.line_images.items.len == 1 and view.line_images.items[0].texture != null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    const virtual_rows = view.input.?.state.vl_state.?;
    const inlineImageNode = struct {
        fn find(rows: []*ui.Node) ?*ui.Node {
            for (rows) |row| {
                for (row.children.items) |child| {
                    if (child.getImage() != null) return child;
                }
            }
            return null;
        }
    }.find;
    const image_node = inlineImageNode(virtual_rows.pool_nodes) orelse return error.TestExpectedEqual;
    const image_id = image_node.id;
    try std.testing.expectEqual(@as(u32, 1), image_node.getImage().?.texture_id);
    try std.testing.expectApproxEqAbs(@as(f32, 1), image_node.globalRect().h, 0.01);
    cx.setFocus(image_input);
    const retained_image = view.images.items[0];
    const decodes_before_edit = view.render_counts.decodes;
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(0, 0));
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqual(@as(usize, 1), view.input.?.state.line_images.items.len);
    try std.testing.expectEqual(view.input.?.state.doc.revision, view.input.?.state.image_revision.?);
    layoutTestFrames(cx);
    try std.testing.expectEqual(retained_image, view.images.items[0]);
    try std.testing.expectEqual(image_id, inlineImageNode(virtual_rows.pool_nodes).?.id);
    cx.handleKeyDown(.delete, .{});
    try std.testing.expectEqual(@as(usize, 1), view.input.?.state.line_images.items.len);
    layoutTestFrames(cx);
    try std.testing.expectEqual(retained_image, view.images.items[0]);
    try std.testing.expectEqual(image_id, inlineImageNode(virtual_rows.pool_nodes).?.id);
    try std.testing.expectEqual(decodes_before_edit, view.render_counts.decodes);
    try std.testing.expectEqualStrings(image_text, view.input.?.state.getText());
    // Keep the existing import/history assertions independent of this edit pair.
    cx.handleKeyDown(.z, .{ .super = true });
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(@intCast(image_text.len), @intCast(image_text.len)));
    layoutTestFrames(cx);
    cx.handleKeyDown(.@"return", .{});
    cx.advanceFrameClock();
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqual(@as(f32, 0), virtual_rows.scroll_state.scroll_y);
    layoutTestFrames(cx);
    cx.handleKeyDown(.z, .{ .super = true });
    cx.handleTextInput("图片后的正文");
    try std.testing.expect(std.mem.endsWith(u8, view.input.?.state.getText(), "\n\n图片后的正文"));
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expectEqualStrings(image_text, view.input.?.state.getText());
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expectEqualStrings("", (try documents.snapshot(view.lease.?)).body_md);
    cx.handleKeyDown(.z, .{ .super = true, .shift = true });
    try std.testing.expectEqualStrings(image_text, (try documents.snapshot(view.lease.?)).body_md);
    cx.handleKeyDown(.z, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 0), view.line_images.items.len);
    view.texture_backend = null;

    try view.queueImport(.{ .clipboard = png });
    try std.testing.expectError(error.ImportInProgress, view.selectNote(first));
    try std.testing.expectError(error.ImportInProgress, instance.vtable.prepare_close.?(instance.context));
    try std.testing.expectEqual(view.editing_row.?.node, view.import_notice.?.root.parent.?);
    try view.perform(.toggle_read_only);
    try std.testing.expect(view.lock_choice.peek());
    try view.perform(.wait_to_lock);
    try std.testing.expect(view.lock_after_import);
    try std.testing.expect(!(try documents.snapshot(view.lease.?)).read_only);
    for (0..100) |_| {
        if (view.import_job.?.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(view.import_job.?.done.load(.acquire));
    instance.vtable.presentation_changed.?(instance.context, .occluded);
    const before_import = view.render_counts;
    advanceBackgroundWork(instance, std.Io.Clock.awake.now(io).toNanoseconds());
    try std.testing.expectEqualDeep(before_import, view.render_counts);
    try std.testing.expectEqual(.flex, view.import_notice.?.root.style.display);
    try view.settleSave();
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expectEqual(.none, view.import_notice.?.root.style.display);
    const imported = try documents.snapshot(view.lease.?);
    var references = assets.ReferenceIterator.init(imported.body_md);
    try std.testing.expect(references.next() != null);
    try std.testing.expect(imported.read_only);
    try view.perform(.toggle_read_only);
    try view.settleSave();
    try std.testing.expect(!(try documents.snapshot(view.lease.?)).read_only);
    try view.perform(.{ .undo = false });
    try std.testing.expectEqualStrings("", (try documents.snapshot(view.lease.?)).body_md);
    try view.perform(.{ .undo = true });
    view.enqueue(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(view.source_mode);
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(0, 2));
    try view.queueImport(.{ .clipboard = "unsupported image fixture" });
    const original_ticket = view.import_ticket.?;
    const original_anchor = (try documents.snapshot(view.lease.?)).pending_import.?;
    try std.testing.expectError(error.ImportInProgress, view.queueImport(.{ .clipboard = png }));
    try std.testing.expectEqualStrings("unsupported image fixture", view.import_input.?.input.clipboard);
    for (0..100) |_| {
        if (view.import_job.?.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(view.import_job.?.done.load(.acquire));
    if (view.import_timer) |timer| cx.clearTimer(timer);
    View.importPoll(view);
    try std.testing.expect(view.import_feedback == .failed);
    const original_error = view.import_feedback.failed;
    View.importFailed(view, error.ImportInProgress);
    try std.testing.expectEqual(original_error, view.import_feedback.failed);
    try std.testing.expectEqual(.flex, view.import_notice.?.retry.style.display);
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(4, 4));
    view.retryImport();
    try std.testing.expectEqualDeep(original_ticket, view.import_job.?.ticket);
    try std.testing.expectEqualDeep(original_anchor, (try documents.snapshot(view.lease.?)).pending_import.?);
    for (0..100) |_| {
        if (view.import_job.?.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(view.import_job.?.done.load(.acquire));
    const original_source = try a.dupe(u8, view.input.?.state.getText());
    defer a.free(original_source);
    store.io.vtable = &denied;
    try view.perform(.toggle_read_only);
    try view.perform(.cancel_import_and_lock);
    try std.testing.expect(view.import_job.?.cancel.isCancelled());
    try std.testing.expectError(error.ImportInProgress, view.queueImport(.{ .clipboard = png }));
    try std.testing.expect(view.import_input == null);
    try std.testing.expect(view.edit_disabled.peek());
    try std.testing.expectError(error.AccessDenied, view.settleSave());
    try std.testing.expect(!view.edit_disabled.peek());
    const after_failed_lock = try documents.snapshot(view.lease.?);
    try std.testing.expect(!after_failed_lock.read_only and after_failed_lock.pending_import == null);
    try std.testing.expectEqualStrings(original_source, after_failed_lock.body_md);
    store.io = io;
    view.retrySave();
    try view.settleSave();
    try std.testing.expect((try documents.snapshot(view.lease.?)).read_only);
    try view.perform(.toggle_read_only);
    try view.settleSave();
    layoutTestFrames(cx);
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(0, 2));
    const third = try store.createNote(library, null, "备用证书");
    try view.perform(.search);
    cx.layout();
    _ = cx.render();
    cx.handleTextInput("证书");
    for (0..120) |_| {
        if (view.search.list.children.items.len != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        cx.fireDueTimers();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(usize, 2), view.search.list.children.items.len);
    try std.testing.expectEqualStrings("notes.search.result", view.search.list.children.items[0].meta.ownership.meta.test_id.?);
    const first_hit = view.search.result_rows.items[0].source.key;
    const next_hit = view.search.result_rows.items[1].source.key;
    if (std.meta.eql(first_hit, first)) {
        try std.testing.expectEqual(third, next_hit);
    } else {
        try std.testing.expectEqual(third, first_hit);
        try std.testing.expectEqual(first, next_hit);
    }

    cx.handleImePreedit("候选", 6);
    try std.testing.expect(view.search.imeIsComposing());
    cx.handleKeyDown(.down, .{});
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(view.search_open and view.search.selected == null);
    cx.handleKeyDown(.escape, .{});
    try std.testing.expect(view.search_open and !view.search.imeIsComposing());
    cx.handleKeyDown(.@"return", .{ .ctrl = true });
    try std.testing.expect(view.search_open and view.search.selected == null);
    cx.handleKeyDown(.@"return", .{});
    layoutTestFrames(cx);
    try std.testing.expectEqual(first_hit, view.key.?);

    try view.perform(.search);
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("证书", view.search.query.peek());
    try std.testing.expectEqual(first_hit, view.search.selected.?.key);
    cx.handleKeyDown(.down, .{});
    try std.testing.expectEqual(next_hit, view.search.selected.?.key);
    try std.testing.expect(view.search_open);
    try std.testing.expectEqual(view.search.input, cx.focus_manager.getFocused().?);
    cx.handleKeyDown(.up, .{});
    try std.testing.expectEqual(first_hit, view.search.selected.?.key);
    cx.handleKeyDown(.down, .{});
    cx.handleKeyDown(.@"return", .{});
    layoutTestFrames(cx);
    try std.testing.expectEqual(next_hit, view.key.?);
    try view.perform(.search);
    try std.testing.expectEqual(next_hit, view.search.selected.?.key);
    try view.perform(.search_back);
    try std.testing.expectEqual(second, view.key.?);
    layoutTestFrames(cx);
    try std.testing.expect(view.source_mode);
    try std.testing.expectEqual(@as(?usize, 0), view.input.?.state.cursor.anchor);
    try std.testing.expectEqual(@as(usize, 2), view.input.?.state.cursor.offset);
    view.enqueue(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(!view.source_mode);
    const body_viewport = view.body_scroll.container.globalRect();
    const blank_x = body_viewport.x + body_viewport.w / 2;
    const blank_y = body_viewport.y + body_viewport.h - 24;
    cx.handleMouseDown(blank_x, blank_y, .{});
    cx.handleMouseUp(blank_x, blank_y);
    layoutTestFrames(cx);
    try std.testing.expect(view.input != null);
    try std.testing.expectEqual(view.input.?.input, cx.focus_manager.getFocused().?);
    const body_before_append = try a.dupe(u8, (try documents.snapshot(view.lease.?)).body_md);
    defer a.free(body_before_append);
    const suffix_start = body_before_append.len + 2;
    cx.setFocus(view.input.?.input);
    cx.handleTextInput("\n\n验收");
    try std.testing.expectEqualStrings("验收", view.input.?.state.getText()[suffix_start..]);
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(@intCast(suffix_start), @intCast(suffix_start + "验".len)));
    try view.perform(.search);
    try std.testing.expect(view.search_origin.?.selection != null);
    layoutTestFrames(cx);
    cx.handleKeyDown(.@"return", .{});
    layoutTestFrames(cx);
    try std.testing.expectEqual(next_hit, view.key.?);
    try view.perform(.search);
    try view.perform(.search_back);
    layoutTestFrames(cx);
    try std.testing.expectEqual(second, view.key.?);
    try std.testing.expect(view.input != null);
    try std.testing.expectEqualStrings("验收", view.input.?.state.getText()[suffix_start..]);
    try std.testing.expectEqual(@as(?usize, suffix_start), view.input.?.state.cursor.anchor);
    try std.testing.expectEqual(suffix_start + "验".len, view.input.?.state.cursor.offset);
    try std.testing.expect(view.editing_row != null);
    cx.handleTextInput("复");
    const expected_body = try std.mem.concat(a, u8, &.{ body_before_append, "\n\n复收" });
    defer a.free(expected_body);
    try std.testing.expectEqualStrings(expected_body, (try documents.snapshot(view.lease.?)).body_md);
    view.enqueue(.end_block);
    layoutTestFrames(cx);

    const before_hide = try documents.snapshot(view.lease.?);
    try documents.edit(before_hide.stamp, .{ .title = before_hide.title, .body_md = "隐藏期间保存的草稿" });
    instance.vtable.presentation_changed.?(instance.context, .hidden);
    store.io.vtable = &denied;
    defer store.io = io;
    view.scheduleSave();
    const deadline = view.save_deadline_ns.?;
    advanceBackgroundWork(instance, deadline - 1);
    try std.testing.expect(view.save_worker == null);
    advanceBackgroundWork(instance, deadline);
    try std.testing.expect(view.save_worker != null);
    try std.testing.expectError(error.AccessDenied, view.settleSave());
    try std.testing.expectEqual(@as(usize, 1), feedback.failures);
    try std.testing.expectEqual(.none, view.banner.style.display);
    try std.testing.expect((try documents.snapshot(view.lease.?)).dirty);
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expectEqual(.flex, view.banner.style.display);
    try std.testing.expectEqual(.flex, view.retry.style.display);

    store.io = io;
    view.retrySave();
    try view.settleSave();
    try std.testing.expectEqual(@as(usize, 1), feedback.resolved);
    try std.testing.expectEqual(.none, view.banner.style.display);
    var committed = try store.loadNote(a, second, .active);
    defer committed.deinit();
    try std.testing.expectEqualStrings("隐藏期间保存的草稿", committed.value.body_md);

    for (0..3) |_| {
        cx.layout();
        _ = cx.render();
    }
    const heading = view.title.?;
    var long_title: [model.max_title * "证".len]u8 = undefined;
    for (0..model.max_title) |i| @memcpy(long_title[i * "证".len ..][0.."证".len], "证");
    cx.setFocus(heading.node);
    heading.state.selectAll();
    cx.handleKeyDown(.b, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqual(heading.node, cx.focus_manager.getFocused().?);
    try std.testing.expectEqualStrings("隐藏期间保存的草稿", view.input.?.state.getText());
    cx.handleTextInput(&long_title);
    try std.testing.expectEqualStrings(&long_title, heading.state.getText());
    cx.handleTextInput("续");
    try std.testing.expectEqualStrings(&long_title, heading.state.getText());
    try std.testing.expectEqualStrings(&long_title, (try documents.snapshot(view.lease.?)).title);
    cx.setViewport(592, 408);
    for (0..4) |_| {
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(heading.node, view.title.?.node);
    try std.testing.expectApproxEqAbs(@as(f32, 544), heading.node.globalRect().w, 0.01);
    try std.testing.expect(heading.node.globalRect().h > 30);
}

const TestFeedback = struct {
    failures: usize = 0,
    resolved: usize = 0,

    fn report(self: *TestFeedback, message: ?[]const u8) void {
        if (message != null) {
            self.failures += 1;
        } else {
            self.resolved += 1;
        }
    }
};

const TestIo = struct {
    fn failRename(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenameError!void {
        return error.AccessDenied;
    }
};

test "notes search gates saves and restores scope selection and scroll" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("运维");
    const folder = try store.createFolder(library, null, "生产", 1);
    const other = try store.createFolder(library, null, "测试", 2);
    const origin = try store.createNote(library, folder, "问题记录");
    const outside = try store.createNote(library, other, "测试证书");
    for (0..16) |index| {
        var title: [48]u8 = undefined;
        _ = try store.createNote(library, folder, try std.fmt.bufPrint(&title, "证书示例 {d}", .{index}));
    }

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(644, 344);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(1), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    const view = from(instance).?;
    try std.testing.expect(openNote(instance, origin));
    try cx.setTestFrameStep(16);
    layoutTestFrames(cx);

    const editor_node = view.input.?.input;
    cx.setFocus(editor_node);
    cx.handleTextInput("原笔记草稿");
    try std.testing.expect(view.input.?.state.setAccessibilitySelection(0, "原笔记".len));
    var denied = io.vtable.*;
    denied.dirRename = TestIo.failRename;
    defer store.io = io;
    store.io.vtable = &denied;
    view.enqueue(.search);
    layoutTestFrames(cx);
    try std.testing.expect(!view.search_open and view.search_origin == null);
    try std.testing.expectEqual(editor_node, view.input.?.input);
    try std.testing.expectEqual(editor_node, cx.focus_manager.getFocused().?);
    try std.testing.expectEqual(.flex, view.retry.style.display);
    try std.testing.expect((try documents.snapshot(view.lease.?)).dirty);

    store.io = io;
    view.enqueue(.search);
    layoutTestFrames(cx);
    try std.testing.expect(view.search_open);
    try std.testing.expect(!(try documents.snapshot(view.lease.?)).dirty);
    try std.testing.expectEqualStrings("", view.search.query.peek());
    try std.testing.expectEqual(@as(usize, 0), view.search.list.children.items.len);
    cx.handleKeyDown(.@"return", .{});
    layoutTestFrames(cx);
    try std.testing.expect(view.search_open);

    cx.handleTextInput("证书");
    try waitForSearchTest(view);
    try std.testing.expectEqual(@as(usize, 17), view.search.result_rows.items.len);
    var outside_row: ?*ui.Node = null;
    for (view.search.result_rows.items, view.search.list.children.items) |result, row| {
        if (std.meta.eql(result.source.key, outside)) outside_row = row;
    }
    view.search.scope_button.behavior.events.on_click.?.invoke();
    outside_row.?.behavior.events.on_click.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expect(view.search_open);
    try std.testing.expectEqual(origin, view.key.?);
    try waitForSearchTest(view);
    try std.testing.expectEqualStrings("当前目录", view.search.scope_label.peek());
    try std.testing.expectEqual(@as(usize, 16), view.search.result_rows.items.len);

    view.search.focus();
    for (0..15) |_| cx.handleKeyDown(.down, .{});
    const selected = view.search.selected.?;
    const scroll = view.search.scroll.state.scroll_y;
    try std.testing.expect(scroll > 0);
    cx.handleKeyDown(.@"return", .{});
    layoutTestFrames(cx);
    try std.testing.expect(!view.search_open);
    try std.testing.expectEqual(selected.key, view.key.?);

    cx.setFocus(view.input.?.input);
    cx.handleTextInput("命中页草稿");
    store.io.vtable = &denied;
    view.search_back_button.behavior.events.on_click.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expect(!view.search_open);
    try std.testing.expectEqual(selected.key, view.key.?);
    try std.testing.expectEqual(.flex, view.retry.style.display);
    try std.testing.expect((try documents.snapshot(view.lease.?)).dirty);

    store.io = io;
    cx.handleKeyDown(.escape, .{});
    layoutTestFrames(cx);
    try std.testing.expect(!view.search_open and view.input != null);
    try std.testing.expectEqual(view.root, cx.focus_manager.getFocused().?);
    cx.handleKeyDown(.escape, .{});
    layoutTestFrames(cx);
    try std.testing.expect(view.search_open);
    try std.testing.expectEqualStrings("证书", view.search.query.peek());
    try std.testing.expectEqualStrings("当前目录", view.search.scope_label.peek());
    try std.testing.expectEqualDeep(selected, view.search.selected.?);
    try std.testing.expectApproxEqAbs(scroll, view.search.scroll.state.scroll_y, 0.01);

    cx.handleKeyDown(.a, .{ .super = true });
    cx.handleTextInput("无此内容");
    try waitForSearchTest(view);
    try std.testing.expectEqualStrings("无此内容", view.search.query.peek());
    try std.testing.expectEqualStrings("当前目录", view.search.scope_label.peek());
    try std.testing.expectEqual(@as(usize, 0), view.search.result_rows.items.len);
    try std.testing.expectEqual(@as(usize, 1), view.search.list.children.items.len);
    try std.testing.expectEqualStrings("没有找到相关笔记", view.search.list.children.items[0].getText().?.content);
    cx.handleKeyDown(.escape, .{});
    layoutTestFrames(cx);
    try std.testing.expect(!view.search_open);
    try std.testing.expectEqual(origin, view.key.?);
    try std.testing.expectEqualStrings("原笔记草稿", view.input.?.state.getText());
    try std.testing.expectEqual(@as(?usize, 0), view.input.?.state.cursor.anchor);
    try std.testing.expectEqual("原笔记".len, view.input.?.state.cursor.offset);

    cx.handleKeyDown(.f, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqual(.search, view.card);
    try std.testing.expect(!view.search_open);
    try std.testing.expectEqual(view.find_view.input_result.input_container, cx.focus_manager.getFocused().?);
    cx.handleTextInput("原笔记");
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 1), view.find_model.count());
}

fn waitForSearchTest(view: *View) !void {
    for (0..120) |_| {
        if (!view.search.pending and view.search.job == null) {
            layoutTestFrames(view.cx);
            return;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        view.cx.advanceFrameClock();
        view.cx.fireDueTimers();
        view.cx.layout();
        _ = view.cx.render();
    }
    return error.SearchTestTimeout;
}

test "notes native document bounds visible work while retaining its canvas, state and source mapping" {
    const previous_theme = S.theme.currentName();
    defer S.theme.select(previous_theme);
    S.theme.select(.dark);
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("回归");
    const key = try store.createNote(library, null, "长文档");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "alpha\n");
    for (0..240) |i| try text.print(a, "段落 {d} **内容**\n\n", .{i});
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "长文档", .body_md = text.items } });

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 450);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(2), .generation = 1 };
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = owner,
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input orelse return error.TestExpectedEqual;
    const tree = view.syntax_cache.get(input.state.doc.revision) orelse return error.TestExpectedEqual;
    var parsed_blocks: usize = 0;
    var child = tree.nodes[0].first_child;
    while (child) |id| : (child = tree.nodes[id].next_sibling) parsed_blocks += 1;
    try std.testing.expectEqual(@as(usize, 240), parsed_blocks);
    const cite_range: queries.Range = .{ .start_byte = 0, .end_byte = "段落".len };
    const revision = (try documents.snapshot(view.lease.?)).stamp.base_revision;
    view.source_range = .{ .revision = revision, .range = cite_range };
    try std.testing.expect(view.revealSource());
    view.source_range = .{ .revision = revision - 1, .range = cite_range };
    try std.testing.expect(!view.revealSource());
    try std.testing.expect(view.source_range == null);
    view.clearError();
    const list = input.state.vl_state.?;
    try std.testing.expect(list.pool_nodes.len < 60);
    try std.testing.expect(input.state.visibleSourceOffsets().end < text.items.len / 2);
    const heading = view.title.?.node;
    const timestamp_labels = view.timestamp_labels.?;
    const created_rect = timestamp_labels[0].globalRect();
    const updated_rect = timestamp_labels[1].globalRect();
    try std.testing.expect(created_rect.w > 0 and updated_rect.w > 0);
    try std.testing.expectApproxEqAbs(heading.globalRect().x, created_rect.x, 0.01);
    try std.testing.expect(created_rect.y >= heading.globalRect().y + heading.globalRect().h);
    try std.testing.expect(created_rect.x + created_rect.w <= updated_rect.x);
    const viewport = view.body_scroll.container.globalRect();
    const editor_rect = input.input.globalRect();
    const header_rect = heading.parent.?.globalRect();
    for ([_]f32{
        editor_rect.x - viewport.x,
        viewport.x + viewport.w - editor_rect.x - editor_rect.w,
        editor_rect.y - header_rect.y - header_rect.h,
        viewport.y + viewport.h - editor_rect.y - editor_rect.h,
    }) |inset| try std.testing.expectApproxEqAbs(S.floating_title_left, inset, 0.01);
    try std.testing.expect(list.container_node.style.overflow_fade() == null);
    try std.testing.expectApproxEqAbs(@as(f32, 812), editor_rect.w, 0.01);
    const bottom = list.scroll_state.maxScrollY();
    try std.testing.expect(bottom > 0);
    for ([_]f32{ 120, -120 }) |dy| {
        const edge: f32 = if (dy > 0) 0 else bottom;
        ui.widgets.scroll_area.setScrollY(list.scroll_state, list.content_node, edge);
        const x = editor_rect.x + 20;
        const y = editor_rect.y + 20;
        cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = 0, .phase = .began });
        cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = dy, .phase = .changed });
        try std.testing.expectEqual(edge, list.scroll_state.effectiveScrollY());
        cx.handleScroll(.{ .x = x, .y = y, .dx = 0, .dy = 0, .phase = .ended });
    }
    try std.testing.expect(input.state.setAccessibilitySelection(0, 3));
    const editor_text = try a.dupe(u8, input.state.getText());
    defer a.free(editor_text);
    const parses_before_theme = view.render_counts.parses;
    S.theme.select(.light);
    cx.setTheme(S.theme.widgetTheme(.light));
    layoutTestFrames(cx);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqualStrings(editor_text, view.input.?.state.getText());
    try std.testing.expectEqual(@as(?usize, 0), view.input.?.state.cursor.anchor);
    try std.testing.expectEqual(@as(usize, 3), view.input.?.state.cursor.offset);
    try std.testing.expectEqual(cx.tokens, input.state.tokens);
    try std.testing.expectEqual(cx.tokens, view.title.?.state.tokens);
    try std.testing.expectEqual(S.theme.current().fg_1, view.title.?.state.text_display_node.?.getText().?.color);

    try std.testing.expectEqual(parses_before_theme, view.render_counts.parses);
    cx.setFocus(input.input);
    const active_input = view.input.?;
    var long_line: [740 * "段".len]u8 = undefined;
    for (0..740) |i| @memcpy(long_line[i * "段".len ..][0.."段".len], "段");
    const replacement = try std.mem.concat(a, u8, &.{ &long_line, "\n\n新增一段" });
    defer a.free(replacement);
    // Replace across the first two logical lines as one document selection.
    try std.testing.expect(active_input.state.setAccessibilitySelection(0, @intCast("alpha\n段落 0 **内容**".len)));
    cx.handleTextInput(replacement);
    try std.testing.expectEqual(active_input.input, view.input.?.input);
    try std.testing.expect(std.mem.startsWith(u8, active_input.state.getText(), replacement));
    try std.testing.expect(std.mem.startsWith(u8, (try documents.snapshot(view.lease.?)).body_md, replacement));
    layoutTestFrames(cx);
    const updated_tree = view.syntax_cache.get(input.state.doc.revision) orelse return error.TestExpectedEqual;
    parsed_blocks = 0;
    child = updated_tree.nodes[0].first_child;
    while (child) |id| : (child = updated_tree.nodes[id].next_sibling) parsed_blocks += 1;
    try std.testing.expectEqual(@as(usize, 241), parsed_blocks);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(heading, view.title.?.node);
    ui.widgets.scroll_area.setScrollY(list.scroll_state, list.content_node, list.scroll_state.maxScrollY());
    layoutTestFrames(cx);
    try std.testing.expect(input.state.visibleSourceOffsets().start > active_input.state.getText().len / 2);
    try std.testing.expect(list.pool_nodes.len < 60);

    const clean_resume = view.render_counts;
    const before_hide = try a.dupe(u8, (try documents.snapshot(view.lease.?)).body_md);
    defer a.free(before_hide);
    instance.vtable.presentation_changed.?(instance.context, .hidden);
    try std.testing.expectError(error.ReadOnly, view.acceptReplacement(.{ .start = 0, .end = 0, .text = "隐藏页面的过期输入事件", .revision = 0, .before = .{ .anchor = 0, .head = 0 }, .after = .{ .anchor = 0, .head = 0 } }));
    try std.testing.expectEqualStrings(before_hide, (try documents.snapshot(view.lease.?)).body_md);
    view.root.setDisplay(.none);
    for (0..625) |_| {
        cx.advanceFrameClock();
        cx.fireDueTimers();
        cx.layout();
    }
    try std.testing.expectEqualDeep(clean_resume, view.render_counts);
    view.root.setDisplay(.flex);
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try std.testing.expectEqual(clean_resume.parses, view.render_counts.parses);
    try std.testing.expectEqual(clean_resume.mounts, view.render_counts.mounts);

    try view.flushDraft();
    const committed = try documents.state(view.lease.?);
    try view.selectSource(.{ .key = key, .revision = committed.stamp.base_revision, .range = .{ .start_byte = 3, .end_byte = 6 } });
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(?usize, 3), input.state.cursor.anchor);
    try std.testing.expectEqual(@as(usize, 6), input.state.cursor.offset);
    try std.testing.expectApproxEqAbs(@as(f32, 0), list.scroll_state.scroll_y, 0.01);
    const before_update = view.render_counts;
    instance.vtable.presentation_changed.?(instance.context, .occluded);
    for ([_][]const u8{ "第一次后台变更", "最终后台变更" }) |changed_body| {
        const lease = view.lease.?;
        const snapshot = try documents.snapshot(lease);
        try documents.edit(snapshot.stamp, .{ .title = snapshot.title, .body_md = changed_body });
        try instance.vtable.update(instance.context, .{ .owner = owner, .revision = 1, .title = "笔记", .status = "" });
    }
    view.startSave();
    try view.settleSave();
    try std.testing.expectEqualDeep(before_update, view.render_counts);
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqualStrings("最终后台变更", view.input.?.state.getText());
    try std.testing.expect(view.syntax_cache.get(view.input.?.state.doc.revision) != null);
}

const NotePaintFrames = struct {
    fn visible(root: *ui.Node, text: []const u8) bool {
        if (!root.isDisplayedInTree()) return false;
        if (root.getText()) |data| if (std.mem.eql(u8, text, data.content)) return true;
        for (root.children.items) |child| if (visible(child, text)) return true;
        return false;
    }
    fn settleSyntax(view: *View, cx_: *ui.Cx) !void {
        const input = view.input.?.state;
        for (0..4) |_| {
            if (view.syntax_cache.get(input.doc.revision) != null) return;
            _ = try view.refreshSyntax(input);
            if (view.syntax_cache.job) |job| while (!job.done.load(.acquire)) std.Thread.yield() catch {};
            layoutTestFrames(cx_);
        }
        try std.testing.expect(view.syntax_cache.get(input.doc.revision) != null);
    }
    fn dump(root: *ui.Node) void {
        if (!root.isDisplayedInTree()) return;
        if (root.getText()) |text| if (text.content.len > 0) std.debug.print(" [{s}]", .{text.content});
        for (root.children.items) |child| dump(child);
    }
    fn expect(cx_: *ui.Cx, root: *ui.Node, label: []const u8) !void {
        var painted: usize = 0;
        for (0..68) |_| {
            cx_.advanceFrameClock();
            cx_.layout();
            _ = cx_.render();
            if (visible(root, label)) painted += 1;
        }
        if (painted != 68) {
            std.debug.print("native markup '{s}': visible in {d}/68 frames; actual", .{ label, painted });
            dump(root);
            std.debug.print("\n", .{});
        }
        try std.testing.expectEqual(@as(usize, 68), painted);
    }
};

test "notes pending unwrapped code preserves LF CRLF and complete multibyte line endings" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "\n", "\r\n" }) |newline| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var store = try Store.init(a, io, temporary.dir);
        defer store.deinit();
        var documents = sessions.Sessions.init(a, &store);
        defer documents.deinit();
        const code = "printf '完整尾字'";
        const text = try std.mem.join(a, newline, &.{ "# 前言", "", "正文", "", "```shell", code, "```", "后记" });
        defer a.free(text);
        const key = try store.createNote(try store.createLibrary("代码"), null, "边界");
        _ = try store.changeNote(key, 1, .{ .save = .{ .title = "边界", .body_md = text } });
        const cx = try ui.Cx.init(a, io);
        defer cx.deinit();
        cx.setViewport(1154, 828);
        try cx.setTestFrameStep(16);
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        const instance = try mount(.{ .cx = cx, .scope = scope, .slot = cx.root.?, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
        defer instance.vtable.unmount(instance.context);
        const view = from(instance).?;
        instance.vtable.presentation_changed.?(instance.context, .active);
        layoutTestFrames(cx);
        const input = view.input.?;
        cx.setFocus(input.input);
        view.wrap_code = false;
        const caret = std.mem.indexOf(u8, text, "正文").? + "正文".len;
        try input.state.replaceRangeWithSelection(caret, caret, "你", .{ .anchor = caret + "你".len, .head = caret + "你".len });
        for (0..2) |step| {
            const current = input.state.getText();
            const start = std.mem.indexOf(u8, current, code).?;
            const index = input.state.doc.offsetToLineCol(start).line;
            const end = input.state.doc.getLineEnd(index);
            const line: NativeTextarea.Projection.Line = .{ .revision = input.state.doc.revision, .index = index, .start = start, .raw = current[start..end], .options = view.markdownOptions(), .caret = input.state.cursor.offset, .anchor = input.state.cursor.anchor };
            const row = (try view.projectPendingCodeRow(a, line, 600)).?;
            defer {
                for (row.cells) |cell| if (cell.display) |display| rich_projection.deinit(display, a);
                a.free(row.cells);
            }
            const expected = if (step == 0) code else code ++ "尾";
            try std.testing.expectEqualStrings(expected, row.cells[0].display.?.text);
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.cells[0].display.?.text));
            try std.testing.expectEqual(start + expected.len, row.cells[0].end);
            const mapped = view.presentedLine(input.state.doc.revision, index).?;
            const block = mapped.tree.lines[mapped.index].block.?;
            const reader = View.PendingCodeLines{ .view = view, .revision = input.state.doc.revision, .block = block };
            try std.testing.expectEqualStrings(expected, reader.lineAt(index).?);
            if (step == 0) try input.state.replaceRangeWithSelection(start + code.len, start + code.len, "尾", .{ .anchor = start + code.len + "尾".len, .head = start + code.len + "尾".len });
        }
    }
}

test "notes ordinary long document input keeps all heading and code geometry while parsing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "# 首章\n\n正文输入\n\n- 列表正文\n\n");
    for (0..400) |_| try source.appendSlice(a, "## 既有章节\n\n段落 **粗体** 内容。\n\n```txt\n0123456789\n```\n\n");
    const key = try store.createNote(try store.createLibrary("长文档"), null, "输入");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "输入", .body_md = source.items } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 828);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{ .cx = cx, .scope = scope, .slot = cx.root.?, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try NotePaintFrames.settleSyntax(view, cx);
    const input = view.input.?;
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection("# 首章\n\n正文输入".len, "# 首章\n\n正文输入".len));
    layoutTestFrames(cx);
    const height = input.state.vl_state.?.totalContentHeight();
    for (0..9) |step| {
        switch (step) {
            0 => cx.handleTextInput("你"),
            1 => cx.handleKeyDown(.delete, .{}),
            2 => {
                cx.handleImePreedit("ni", 2);
                layoutTestFrames(cx);
                cx.handleImeCommit("你");
            },
            3 => cx.handleTextInput("-*[]()+，。"),
            4 => cx.handleKeyDown(.@"return", .{}),
            5 => cx.handleKeyDown(.delete, .{}),
            6 => {
                const text = input.state.getText();
                const end = std.mem.indexOf(u8, text, "- 列表正文").? + "- 列表正文".len;
                try std.testing.expect(input.state.setAccessibilitySelection(@intCast(end), @intCast(end)));
                cx.handleTextInput("甲");
            },
            7 => cx.handleTextInput("-*，。"),
            else => {
                cx.handleTextInput("a");
                cx.handleTextInput("乙");
                cx.handleTextInput("b");
            },
        }
        try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
        const current = input.state.getText();
        // Inspect every physical row, including rows outside the native pool.
        // The wrap ledger visits those rows before an asynchronous AST lands.
        for (0..input.state.doc.lineCount()) |index| {
            const mapped = view.presentedLine(input.state.doc.revision, index).?;
            if (mapped.edited) continue;
            const row = mapped.tree.lines[mapped.index];
            const start = input.state.doc.getLineStart(index);
            const end = input.state.doc.getLineEnd(index);
            const decoration = View.decorateNoteLine(view, .{ .revision = input.state.doc.revision, .index = index, .start = start, .raw = current[start..end], .options = view.markdownOptions(), .caret = input.state.cursor.offset, .anchor = input.state.cursor.anchor });
            if (row.role == .fence_close) try std.testing.expect(decoration.hidden);
            if (row.block) |slot| if (mapped.tree.nodes[slot].kind == .heading) try std.testing.expect(decoration.before > 0);
        }
        layoutTestFrames(cx);
        if (step != 4) try std.testing.expectApproxEqAbs(height, input.state.vl_state.?.totalContentHeight(), 0.1);
        try NotePaintFrames.settleSyntax(view, cx);
        if (step != 4) try std.testing.expectApproxEqAbs(height, input.state.vl_state.?.totalContentHeight(), 0.1);
    }
}

test "notes native heading typing keeps the marker visible on every paint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("编辑");
    const key = try store.createNote(library, null, "标题");
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(880, 620);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    cx.setFocus(input.input);
    layoutTestFrames(cx);
    cx.handleTextInput("#");
    try NotePaintFrames.expect(cx, input.input, "#");
    cx.handleTextInput("#");
    try NotePaintFrames.expect(cx, input.input, "##");
    cx.handleTextInput(" ");
    try NotePaintFrames.expect(cx, input.input, "## ");
    // Marked text is painted by the native IME in source coordinates; it
    // must not format or save those bytes as if the candidate were committed.
    cx.handleImePreedit("ni", 2);
    try NotePaintFrames.expect(cx, input.input, "## ni");
    try std.testing.expectEqualStrings("## ", input.state.getText());
    cx.handleImePreedit("", 0);
    try NotePaintFrames.expect(cx, input.input, "## ");
    try std.testing.expectEqualStrings("## ", (try documents.snapshot(view.lease.?)).body_md);
    cx.handleImePreedit("ni", 2);
    cx.handleImeCommit("你");
    try NotePaintFrames.expect(cx, input.input, "你");
    cx.handleTextInput("好");
    try NotePaintFrames.expect(cx, input.input, "你好");
    try std.testing.expectEqualStrings("## 你好", (try documents.snapshot(view.lease.?)).body_md);
    // Move back to the opening syntax, then leave: no revision is needed
    // for the caret-specific reveal; a completed heading still reads cleanly.
    try std.testing.expect(input.state.setAccessibilitySelection(2, 2));
    try NotePaintFrames.expect(cx, input.input, "## 你好");
    try std.testing.expect(input.state.setAccessibilitySelection("## 你好".len, "## 你好".len));
    try NotePaintFrames.expect(cx, input.input, "你好");
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try NotePaintFrames.expect(cx, view.input.?.input, "## 你好");
}

test "notes native incremental markup stays stable at each input and undo boundary" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("编辑");
    const key = try store.createNote(library, null, "标题");
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(880, 620);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    cx.setFocus(input.input);
    layoutTestFrames(cx);
    const Step = struct { typed: []const u8, shown: []const u8 };
    const cases = [_][]const Step{
        &.{ .{ .typed = "*", .shown = "*" }, .{ .typed = "*", .shown = "**" }, .{ .typed = "词", .shown = "**词" }, .{ .typed = "*", .shown = "**词*" }, .{ .typed = "*", .shown = "词" } },
        &.{ .{ .typed = "_", .shown = "_" }, .{ .typed = "词", .shown = "_词" }, .{ .typed = "_", .shown = "词" } },
        &.{ .{ .typed = "`", .shown = "`" }, .{ .typed = "x", .shown = "`x" }, .{ .typed = "`", .shown = "x" } },
        &.{ .{ .typed = "-", .shown = "-" }, .{ .typed = " ", .shown = "• " }, .{ .typed = "项", .shown = "• 项" } },
        &.{ .{ .typed = "+", .shown = "+" }, .{ .typed = " ", .shown = "• " } },
        &.{ .{ .typed = "1", .shown = "1" }, .{ .typed = ".", .shown = "1." }, .{ .typed = " 项", .shown = "1. 项" } },
        &.{ .{ .typed = ">", .shown = ">" }, .{ .typed = " ", .shown = "> " }, .{ .typed = "引文", .shown = "引文" } },
        &.{ .{ .typed = "`", .shown = "`" }, .{ .typed = "`", .shown = "``" }, .{ .typed = "`", .shown = "```" }, .{ .typed = "zig", .shown = "```zig" } },
        &.{ .{ .typed = "[", .shown = "[" }, .{ .typed = "例]", .shown = "[例]" }, .{ .typed = "(url", .shown = "[例](url" }, .{ .typed = ")", .shown = "例" } },
        &.{ .{ .typed = "#", .shown = "#" }, .{ .typed = "tag", .shown = "#tag" } },
        &.{ .{ .typed = "中🪶", .shown = "中🪶" }, .{ .typed = "#", .shown = "中🪶#" }, .{ .typed = "一", .shown = "中🪶#一" } },
        &.{ .{ .typed = "|", .shown = "|" }, .{ .typed = " 单元 ", .shown = "| 单元 " }, .{ .typed = "|", .shown = "| 单元 |" }, .{ .typed = "\n| --- |", .shown = "单元" } },
    };
    var failures: usize = 0;
    for (cases) |steps| {
        try input.state.replaceRangeWithSelection(0, input.state.getText().len, "", .{ .anchor = 0, .head = 0 });
        layoutTestFrames(cx);
        var literal: std.ArrayList(u8) = .empty;
        defer literal.deinit(a);
        for (steps) |step| {
            cx.handleTextInput(step.typed);
            try literal.appendSlice(a, step.typed);
            try std.testing.expectEqualStrings(literal.items, input.state.getText());
            NotePaintFrames.expect(cx, input.input, step.shown) catch {
                failures += 1;
            };
        }
        cx.handleKeyDown(.z, .{ .super = true });
        try std.testing.expectEqualStrings(literal.items[0 .. literal.items.len - steps[steps.len - 1].typed.len], input.state.getText());
        try NotePaintFrames.expect(cx, input.input, steps[steps.len - 2].shown);
        cx.handleKeyDown(.z, .{ .super = true, .shift = true });
        try std.testing.expectEqualStrings(literal.items, input.state.getText());
        try NotePaintFrames.expect(cx, input.input, steps[steps.len - 1].shown);
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
    // Exercise ordinary native deletion, not just model-level replacements.
    try input.state.replaceRangeWithSelection(0, input.state.getText().len, "**词**", .{ .anchor = "**词**".len, .head = "**词**".len });
    cx.handleKeyDown(.delete, .{});
    try NotePaintFrames.expect(cx, input.input, "**词*");
    try std.testing.expectEqualStrings("**词*", (try documents.snapshot(view.lease.?)).body_md);
    // The asynchronous document path must keep incomplete syntax at the
    // caret visible both without a tree and after it catches up. The rest
    // of this note is intentionally outside the editor viewport.
    var padding: std.ArrayList(u8) = .empty;
    defer padding.deinit(a);
    for (0..1050) |_| try padding.appendSlice(a, "\n\n0123456789abcdef0123456789abcdef");
    try input.state.replaceRangeWithSelection(0, input.state.getText().len, padding.items, .{ .anchor = 0, .head = 0 });
    cx.handleTextInput("#");
    try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
    try NotePaintFrames.expect(cx, input.input, "#");
    try NotePaintFrames.settleSyntax(view, cx);
    try NotePaintFrames.expect(cx, input.input, "#");
    cx.handleTextInput(" 甲");
    try NotePaintFrames.expect(cx, input.input, "甲");
    try NotePaintFrames.settleSyntax(view, cx);
    try NotePaintFrames.expect(cx, input.input, "甲");
    // Edit a non-first line with verified surrounding scope. Its immediate
    // Rich label and its later full-AST label must match over multiple edits.
    const pre = "# 前言\n\n正文\n\n# 后记\n\n```txt\n\n# 代码\n\n```";
    const long_body = try std.mem.concat(a, u8, &.{ pre, padding.items });
    defer a.free(long_body);
    try input.state.replaceRangeWithSelection(0, input.state.getText().len, long_body, .{ .anchor = 0, .head = 0 });
    try NotePaintFrames.settleSyntax(view, cx);
    const title = std.mem.find(u8, pre, "正文").?;
    try input.state.replaceRangeWithSelection(title, title + "正文".len, "# 乙", .{ .anchor = title + "# 乙".len, .head = title + "# 乙".len });
    try NotePaintFrames.expect(cx, input.input, "前言");
    try NotePaintFrames.expect(cx, input.input, "后记");
    try NotePaintFrames.expect(cx, input.input, "乙");
    cx.handleTextInput("丙");
    try NotePaintFrames.expect(cx, input.input, "乙丙");
    try NotePaintFrames.settleSyntax(view, cx);
    try NotePaintFrames.expect(cx, input.input, "乙丙");
    // The exact same bytes inside an outer fenced block are plain code even
    // between blank lines. A single-line accelerator must never guess here.
    const code_start = std.mem.find(u8, input.state.getText(), "# 代码").?;
    const at = code_start + "# 代码".len;
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(at), @intCast(at)));
    cx.handleTextInput("甲");
    try NotePaintFrames.expect(cx, input.input, "# 代码甲");
    try NotePaintFrames.settleSyntax(view, cx);
    try NotePaintFrames.expect(cx, input.input, "# 代码甲");
    const blank = input.state.doc.getLineStart(1);
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(blank), @intCast(blank)));
    cx.handleTextInput("#");
    try NotePaintFrames.expect(cx, input.input, "#");
    cx.handleTextInput(" 新标题");
    try NotePaintFrames.expect(cx, input.input, "新标题");
    try NotePaintFrames.settleSyntax(view, cx);
    try NotePaintFrames.expect(cx, input.input, "新标题");
}

const StructuralKeyTest = struct {
    const Input = enum { enter, shift_enter, space, source_space, pending_enter, pending_space, ime_space, typed_txt_enter };

    fn scenario(source: []const u8, position: usize, key_event: Input, expected: []const u8) !void {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var store = try Store.init(a, io, temporary.dir);
        defer store.deinit();
        var documents = sessions.Sessions.init(a, &store);
        defer documents.deinit();
        const library = try store.createLibrary("结构测试");
        const key = try store.createNote(library, null, "测试");
        _ = try store.changeNote(key, 1, .{ .save = .{ .title = "测试", .body_md = source } });
        const cx = try ui.Cx.init(a, io);
        defer cx.deinit();
        cx.setViewport(900, 600);
        try cx.setTestFrameStep(16);
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        const instance = try mount(.{
            .cx = cx,
            .scope = scope,
            .slot = cx.root.?,
            .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
            .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
        }, &store, &documents);
        defer instance.vtable.unmount(instance.context);
        const view = from(instance).?;
        instance.vtable.presentation_changed.?(instance.context, .active);
        try std.testing.expect(openNote(instance, key));
        layoutTestFrames(cx);
        const input = view.input.?;
        if (key_event == .source_space) try view.perform(.toggle_source);
        if (key_event == .pending_enter or key_event == .pending_space) {
            view.syntax_cache.deinit();
            try std.testing.expectEqual(rich_projection.SyntaxCache.Update.pending, try view.syntax_cache.synchronize(a, input.state.doc.revision, input.state.getText()));
            try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
        }
        cx.setFocus(input.input);
        const caret: u32 = @intCast(position);
        try std.testing.expect(input.state.setAccessibilitySelection(caret, caret));
        const before = if (key_event == .typed_txt_enter) try std.mem.concat(a, u8, &.{ source[0..position], "```txt", source[position..] }) else try a.dupe(u8, source);
        defer a.free(before);
        switch (key_event) {
            .enter, .pending_enter => cx.handleKeyDown(.@"return", .{}),
            .shift_enter => cx.handleKeyDown(.@"return", .{ .shift = true }),
            .space, .source_space, .pending_space => cx.handleTextInput(" "),
            .ime_space => {
                cx.handleImePreedit("待选", "待选".len);
                cx.handleKeyDown(.@"return", .{});
                try std.testing.expectEqualStrings(source, input.state.getText());
                cx.handleImeCommit(" ");
            },
            .typed_txt_enter => {
                for ("```txt") |byte| {
                    cx.handleTextInput(&.{byte});
                    layoutTestFrames(cx);
                }
                cx.handleKeyDown(.@"return", .{});
            },
        }
        try std.testing.expectEqualStrings(expected, input.state.getText());
        try std.testing.expectEqualStrings(expected, (try documents.snapshot(view.lease.?)).body_md);
        if (key_event == .typed_txt_enter) {
            layoutTestFrames(cx);
            var empty_header_visible = false;
            for (view.code_headers.items) |header| if (header.root.style.display != .none and std.mem.eql(u8, header.language.getText().?.content, "txt")) {
                empty_header_visible = true;
                break;
            };
            try std.testing.expect(empty_header_visible);
        }
        cx.handleKeyDown(.z, .{ .super = true });
        try std.testing.expectEqualStrings(before, input.state.getText());
        try std.testing.expectEqualStrings(before, (try documents.snapshot(view.lease.?)).body_md);
        try std.testing.expectEqual(position + @as(usize, if (key_event == .typed_txt_enter) 6 else 0), input.state.cursor.offset);
        cx.handleKeyDown(.z, .{ .super = true, .shift = true });
        try std.testing.expectEqualStrings(expected, input.state.getText());
        try std.testing.expectEqualStrings(expected, (try documents.snapshot(view.lease.?)).body_md);
    }
};

test "notes structural keyboard continues and exits native nested quotes" {
    try StructuralKeyTest.scenario("> > 引用\r\n", "> > 引用".len, .enter, "> > 引用\r\n> > \r\n");
    try StructuralKeyTest.scenario("> > 引用\r\n> > \r\n", "> > 引用\r\n> > ".len, .enter, "> > 引用\r\n> \r\n");
    try StructuralKeyTest.scenario("> 外层\r\n无标记续文", "> 外层\r\n无标记续文".len, .enter, "> 外层\r\n无标记续文\r\n> ");
    try StructuralKeyTest.scenario("> 引用", "> 引用".len, .shift_enter, "> 引用\n");
    try StructuralKeyTest.scenario("> ## 标题", "> ## 标题".len, .enter, "> ## 标题\n");
    const quote_code = "> ~~~text\n> > 看似引用";
    try StructuralKeyTest.scenario(quote_code, quote_code.len, .enter, quote_code ++ "\n");
}

test "notes bare heading Return numbers all three levels and opens a fenced code body in one undo" {
    try StructuralKeyTest.scenario("#", 1, .enter, "# 1. ");
    const sections = "# 1. 部署\n## 1.1 准备\n###";
    try StructuralKeyTest.scenario(sections, sections.len, .enter, sections ++ " 1.1.1 ");
    const peers = "# 1. 部署\n## 1.1 准备\n### 1.1.1 环境\n###";
    try StructuralKeyTest.scenario(peers, peers.len, .enter, peers ++ " 1.1.2 ");
    try StructuralKeyTest.scenario("```shell", 8, .enter, "```shell\n\n```\n");
    try StructuralKeyTest.scenario("```", 3, .enter, "```\n\n```\n");
    try StructuralKeyTest.scenario("```shell", 8, .shift_enter, "```shell\n");
    try StructuralKeyTest.scenario("```text\n###", 11, .enter, "```text\n###\n");
    // An opening already present in a closed block retains native Return.
    try StructuralKeyTest.scenario("```txt\nold\n```\n", 6, .enter, "```txt\n\nold\n```\n");
    // A freshly authored opening must not steal an existing fence later in
    // the document, even after intermediate frames have parsed each byte.
    const later = "# 部署\n\n\n### 2.4.2 单机测试后RAS\n\n```shell\necho old\n```\n后记";
    try StructuralKeyTest.scenario(later, "# 部署\n\n".len, .typed_txt_enter, "# 部署\n\n```txt\n\n```\n\n### 2.4.2 单机测试后RAS\n\n```shell\necho old\n```\n后记");
    const crlf = "# 部署\r\n\r\n\r\n### 后续\r\n\r\n```\r\n原代码\r\n```";
    try StructuralKeyTest.scenario(crlf, "# 部署\r\n\r\n".len, .typed_txt_enter, "# 部署\r\n\r\n```txt\r\n\r\n```\r\n\r\n### 后续\r\n\r\n```\r\n原代码\r\n```");
}

test "notes phase three directory toggle and wrap selection survive real presentation and hover transitions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const key = try store.createNote(try store.createLibrary("代码"), null, "示例");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "示例", .body_md = "Intro\n\n```zig\nconst answer = 42;\n```\n" } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    const theme_before = S.theme.currentName();
    defer S.theme.select(theme_before);
    S.theme.select(.light);
    cx.setTheme(S.theme.widgetTheme(.light));
    cx.setViewport(880, 620);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{ .cx = cx, .scope = scope, .slot = cx.root.?, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    const view = from(instance).?;
    try view.selectNote(key);
    layoutTestFrames(cx);
    try NotePaintFrames.settleSyntax(view, cx);
    layoutTestFrames(cx);
    try std.testing.expect(view.code_headers.items.len != 0);
    const wrap = view.code_headers.items[0].wrap;
    const r = wrap.globalRect();
    const x = r.x + r.w * 0.5;
    const y = r.y + r.h * 0.5;
    const hit = cx.hitTest(x, y) orelse return error.NoWrapHit;
    try std.testing.expect(hit == wrap or hit.isDescendantOf(wrap));
    try std.testing.expect(wrap.behavior.interaction.a11y.?.pressed);
    try std.testing.expectEqual(S.theme.current().selection, wrap.getBackground());
    cx.handleMouseMove(x, y);
    layoutTestFrames(cx);
    try std.testing.expect(!ui.Color.eql(S.theme.current().selection, wrap.getBackground()));
    cx.handleMouseMove(1, 1);
    layoutTestFrames(cx);
    try std.testing.expectEqual(S.theme.current().selection, wrap.getBackground());
    cx.handleMouseMove(x, y);
    cx.handleMouseDown(x, y, .{});
    cx.handleMouseUp(x, y);
    cx.handleMouseMove(1, 1);
    layoutTestFrames(cx);
    try std.testing.expect(!wrap.behavior.interaction.a11y.?.pressed);
    try std.testing.expectEqual(ui.Color.TRANSPARENT, wrap.getBackground());
    cx.handleMouseMove(x, y);
    cx.handleMouseDown(x, y, .{});
    cx.handleMouseUp(x, y);
    cx.handleMouseMove(1, 1);
    layoutTestFrames(cx);
    try std.testing.expect(wrap.behavior.interaction.a11y.?.pressed);
    try std.testing.expectEqual(S.theme.current().selection, wrap.getBackground());

    try std.testing.expect(view.toggle.isDisplayedInTree());
    var slots: [5]*ui.Node = undefined;
    for (&slots) |*slot| {
        slot.* = try ui.box(cx, .{ .position = .absolute, .height = .{ .px = 28 } }, .{});
        try cx.root.?.appendChild(a, slot.*);
    }
    setFloatingHeader(instance, .{ .breadcrumb = slots[0], .separator = slots[1], .editing = slots[2], .document = slots[3], .directory = slots[4] });
    try std.testing.expectEqual(.none, view.toggle.style.display);
    cx.setViewport(660, 480);
    S.theme.select(.dark);
    cx.setTheme(S.theme.widgetTheme(.dark));
    layoutTestFrames(cx);
    try std.testing.expectEqual(.none, view.toggle.style.display);
    try std.testing.expect(!view.toggle.isDisplayedInTree());
    setFloatingHeader(instance, null);
    layoutTestFrames(cx);
    try std.testing.expect(view.toggle.isDisplayedInTree());
    try std.testing.expect(wrap.behavior.interaction.a11y.?.pressed);
    try std.testing.expectEqual(S.theme.current().selection, wrap.getBackground());
}

test "notes long code fold has one compact header and reopens before keyboard IME editing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const key = try store.createNote(try store.createLibrary("代码"), null, "部署");
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "```shell\n");
    for (0..10000) |_| try source.appendSlice(a, "echo hello\n");
    try source.appendSlice(a, "```\n结束");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "部署", .body_md = source.items } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(880, 620);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{ .cx = cx, .scope = scope, .slot = cx.root.?, .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 }, .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" } }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try view.selectNote(key);
    layoutTestFrames(cx);
    try NotePaintFrames.settleSyntax(view, cx);
    const input = view.input.?;
    const before = input.state.vl_state.?.totalContentHeight();
    try view.perform(.{ .code_control = .{ .start = 0, .revision = input.state.doc.revision, .action = .fold } });
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() < 100);
    try std.testing.expect(before > 200000);
    try std.testing.expect(input.state.vl_state.?.pool_size < 128);
    try std.testing.expectEqualStrings(source.items, input.state.getText());
    try std.testing.expect(input.state.wrap_map.wrap_width <= input.input.globalRect().w - S.editor_scrollbar_gutter);
    try view.perform(.{ .code_control = .{ .start = 0, .revision = input.state.doc.revision, .action = .fold } });
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() > 200000);
    try std.testing.expect(NotePaintFrames.visible(input.input, "echo hello"));
    try view.perform(.{ .code_control = .{ .start = 0, .revision = input.state.doc.revision, .action = .fold } });
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() < 100);
    // With no published AST for a new revision, a folded 10k-line span must
    // keep zero height even though its body owns no retained viewport nodes.
    cx.setFocus(input.input);
    try input.state.replaceRangeWithSelection(0, 0, "前言\n\n", .{ .anchor = 0, .head = 0 });
    try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() < 160);
    try NotePaintFrames.settleSyntax(view, cx);
    const end = input.state.getText().len;
    try input.state.replaceRangeWithSelection(end, end, "后记", .{ .anchor = end + "后记".len, .head = end + "后记".len });
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() < 160);
    try NotePaintFrames.settleSyntax(view, cx);
    // Entering an original body range (keyboard / accessibility / IME) first
    // expands it, so the editable caret never sits inside zero-height text.
    cx.setFocus(input.input);
    const body = "前言\n\n".len + 20;
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(body), @intCast(body)));
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 0), view.folded_codes.items.len);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() > 200000);
    cx.handleImePreedit("ni", 2);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.imeIsComposing());
    const expected = try std.mem.concat(a, u8, &.{ "前言\n\n", source.items, "后记" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, input.state.getText());
    cx.handleImePreedit("", 0);
    const first_code = "前言\n\n```shell\n".len;
    try input.state.replaceRangeWithSelection(first_code, first_code + "echo hello".len, "echo world", .{ .anchor = first_code + "echo world".len, .head = first_code + "echo world".len });
    try NotePaintFrames.expect(cx, input.input, "echo world");

    // A zero-length boundary edit can preserve the old mapped extent while
    // destroying the fence's grammar. The new AST must release all zero rows,
    // even though there is no longer a header from which to expand them.
    const Break = enum { opening_prefix, join_previous_line, closing_suffix };
    for ([_]Break{ .opening_prefix, .join_previous_line, .closing_suffix }) |scenario| {
        const prefix = if (scenario == .join_previous_line) "前言\n" else "";
        const reset = try std.mem.concat(a, u8, &.{ prefix, source.items });
        defer a.free(reset);
        try input.state.replaceRangeWithSelection(0, input.state.getText().len, reset, .{ .anchor = 0, .head = 0 });
        layoutTestFrames(cx);
        try NotePaintFrames.settleSyntax(view, cx);
        const tree = view.syntax_cache.get(input.state.doc.revision).?;
        const code = tree.nodes[rich_projection.codeAncestor(tree, prefix.len).?];
        const closing_end = code.syntax.closing.?.end;
        try view.perform(.{ .code_control = .{ .start = code.range.start, .revision = input.state.doc.revision, .action = .fold } });
        layoutTestFrames(cx);
        try std.testing.expect(input.state.vl_state.?.totalContentHeight() < 160);
        const edit_start = switch (scenario) {
            .opening_prefix => prefix.len,
            .join_previous_line => prefix.len - 1,
            .closing_suffix => closing_end,
        };
        const edit_end = if (scenario == .join_previous_line) edit_start + 1 else edit_start;
        const text = if (scenario == .join_previous_line) "" else "x";
        try input.state.replaceRangeWithSelection(edit_start, edit_end, text, .{ .anchor = 0, .head = 0 });
        if (scenario != .closing_suffix) try std.testing.expectEqual(@as(usize, 1), view.folded_codes.items.len);
        try NotePaintFrames.settleSyntax(view, cx);
        layoutTestFrames(cx);
        try std.testing.expectEqual(@as(usize, 0), view.folded_codes.items.len);
        try std.testing.expect(input.state.vl_state.?.totalContentHeight() > 200000);
        try std.testing.expect(NotePaintFrames.visible(input.input, "echo hello"));
    }

    // Return renumbers a later list item through the native batch path. It
    // must clear presentation ranges immediately instead of keeping offsets
    // that never passed through the single-edit mapper.
    const numbered_prefix = "9. one\n10. two\n\n";
    const numbered_source = try std.mem.concat(a, u8, &.{ numbered_prefix, source.items });
    defer a.free(numbered_source);
    try input.state.replaceRangeWithSelection(0, input.state.getText().len, numbered_source, .{ .anchor = 0, .head = 0 });
    layoutTestFrames(cx);
    try NotePaintFrames.settleSyntax(view, cx);
    try view.perform(.{ .code_control = .{ .start = numbered_prefix.len, .revision = input.state.doc.revision, .action = .wrap } });
    try view.perform(.{ .code_control = .{ .start = numbered_prefix.len, .revision = input.state.doc.revision, .action = .fold } });
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 1), view.folded_codes.items.len);
    try std.testing.expectEqual(@as(usize, 1), view.unwrapped_codes.items.len);
    cx.setFocus(input.input);
    try std.testing.expect(input.state.setAccessibilitySelection("9. one".len, "9. one".len));
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(std.mem.startsWith(u8, input.state.getText(), "9. one\n10. \n11. two\n\n"));
    try std.testing.expectEqual(@as(usize, 0), view.folded_codes.items.len);
    try std.testing.expectEqual(@as(usize, 0), view.unwrapped_codes.items.len);
    try NotePaintFrames.settleSyntax(view, cx);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() > 200000);

    // Image import publishes through a separate native batch transaction.
    // Inserting before a folded block must release both stale range tables.
    try input.state.replaceRangeWithSelection(0, input.state.getText().len, source.items, .{ .anchor = 0, .head = 0 });
    layoutTestFrames(cx);
    try NotePaintFrames.settleSyntax(view, cx);
    try view.perform(.{ .code_control = .{ .start = 0, .revision = input.state.doc.revision, .action = .wrap } });
    try view.perform(.{ .code_control = .{ .start = 0, .revision = input.state.doc.revision, .action = .fold } });
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 1), view.folded_codes.items.len);
    try std.testing.expectEqual(@as(usize, 1), view.unwrapped_codes.items.len);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    try view.queueImport(.{ .clipboard = png });
    for (0..100) |_| {
        if (view.import_job.?.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(view.import_job.?.done.load(.acquire));
    if (view.import_timer) |timer| cx.clearTimer(timer);
    View.importPoll(view);
    try std.testing.expectEqual(@as(usize, 0), view.folded_codes.items.len);
    try std.testing.expectEqual(@as(usize, 0), view.unwrapped_codes.items.len);
    try std.testing.expect(std.mem.startsWith(u8, input.state.getText(), "![图片](assets/"));
    try NotePaintFrames.settleSyntax(view, cx);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.vl_state.?.totalContentHeight() > 200000);
}

test "notes structural keyboard renumbers contiguous ordered siblings with one undo" {
    const source = "> 9. [x] 本项\r\n> 10. 后项\r\n> 11. 后项二\r\n> 20. 保留断号\r\n";
    const updated = "> 9. [x] 本项\r\n> 10. [ ] \r\n> 11. 后项\r\n> 12. 后项二\r\n> 20. 保留断号\r\n";
    try StructuralKeyTest.scenario(source, "> 9. [x] 本项".len, .enter, updated);
    const empty = "9) 本项\r\n10) \r\n11) 后项\r\n30) 断号\r\n";
    try StructuralKeyTest.scenario(empty, "9) 本项\r\n10) ".len, .enter, "9) 本项\r\n\r\n10) 后项\r\n30) 断号\r\n");
    const grouped = "4. 本项\n\n5. 下一组\n6. 仍保留\n";
    try StructuralKeyTest.scenario(grouped, "4. 本项".len, .enter, "4. 本项\n5. \n\n5. 下一组\n6. 仍保留\n");
}

test "notes structural keyboard preserves nested ordered children through decimal width changes" {
    const grow = "> 8. 本项\r\n> 9. 有孩子\r\n>    - 子项\r\n>    - 子二\r\n> 10. 后项\r\n> 20. 跳号\r\n";
    const grown = "> 8. 本项\r\n> 9. \r\n> 10. 有孩子\r\n>     - 子项\r\n>     - 子二\r\n> 11. 后项\r\n> 20. 跳号\r\n";
    try StructuralKeyTest.scenario(grow, "> 8. 本项".len, .enter, grown);

    const shrink = "9. \r\n10. 有孩子\r\n    - 子项\r\n    - 子二\r\n11. 后项\r\n";
    const shrunk = "\r\n9. 有孩子\r\n   - 子项\r\n   - 子二\r\n10. 后项\r\n";
    try StructuralKeyTest.scenario(shrink, "9. ".len, .enter, shrunk);

    const tabs = "8. 本项\r\n9. 有孩子\r\n\t- 制表符子项\r\n10. 后项\r\n";
    const tab_grown = "8. 本项\r\n9. \r\n10. 有孩子\r\n\t- 制表符子项\r\n11. 后项\r\n";
    try StructuralKeyTest.scenario(tabs, "8. 本项".len, .enter, tab_grown);

    const zeros = "008. 本项\r\n009. 后项\r\n   结束\r\n010. 后项二\r\n";
    const zero_grown = "008. 本项\r\n009. \r\n010. 后项\r\n   结束\r\n011. 后项二\r\n";
    try StructuralKeyTest.scenario(zeros, "008. 本项".len, .enter, zero_grown);

    const after_children = "9. 本项\r\n   - 子项\r\n10. 后项\r\n";
    try StructuralKeyTest.scenario(after_children, "9. 本项".len, .enter, "9. 本项\r\n   - 子项\r\n10. \r\n11. 后项\r\n");

    const three_digits = "98. 本项\r\n99. 有代码\r\n    ~~~text\r\n    整段代码\r\n    ~~~\r\n100. 后项\r\n";
    const three_grown = "98. 本项\r\n99. \r\n100. 有代码\r\n     ~~~text\r\n     整段代码\r\n     ~~~\r\n101. 后项\r\n";
    try StructuralKeyTest.scenario(three_digits, "98. 本项".len, .enter, three_grown);

    // Explicit scope is not equivalent to a lazy continuation just because
    // the new marker would consume one fewer column. Refuse that rewrite.
    const ambiguous = "9. \r\n10. 有续文\r\n   懒续行\r\n11. 后项\r\n";
    try StructuralKeyTest.scenario(ambiguous, "9. ".len, .enter, ambiguous);

    const Proof = struct {
        fn owner(source: []const u8, needle: []const u8, ordinal: []const u8) !void {
            var tree = try markdown_document.parse(std.testing.allocator, source, .{});
            defer tree.deinit();
            const byte = std.mem.indexOf(u8, source, needle).?;
            var ancestor = tree.blockAt(byte);
            while (ancestor) |id| {
                const node = tree.nodes[id];
                if (node.kind == .list_item and tree.nodes[node.parent.?].kind == .ordered_list) {
                    try std.testing.expect(std.mem.startsWith(u8, node.syntax.opening.?.text(source), ordinal));
                    return;
                }
                ancestor = node.parent;
            }
            return error.DetachedListChild;
        }
    };
    try Proof.owner(grow, "子二", "9.");
    try Proof.owner(grown, "子二", "10.");
    try Proof.owner(shrink, "子二", "10.");
    try Proof.owner(shrunk, "子二", "9.");
    try Proof.owner(tabs, "制表符子项", "9.");
    try Proof.owner(tab_grown, "制表符子项", "10.");
    try Proof.owner(three_digits, "整段代码", "99.");
    try Proof.owner(three_grown, "整段代码", "100.");
}

test "notes structural keyboard completes current heading section on native space" {
    const source = "# 本章\r\n## 1.9 上一节\r\n### 1.9.1 子节\r\n##";
    try StructuralKeyTest.scenario(source, source.len, .space, source ++ " 1.10 ");
    try StructuralKeyTest.scenario(source, source.len, .source_space, source ++ " ");
    try StructuralKeyTest.scenario(source, source.len, .ime_space, source ++ " ");
    for ([_][]const u8{
        "## 1.9 上一节\n# 新章\n##",
        "## 1.9 上一节\n## 无编号同级\n##",
        "## 1.9 上一节\n~~~text\n##",
        "## 1.9 上一节\n$$\n##\n$$\n",
        "## 1.9 上一节\n\n[##",
    }) |literal| {
        const caret = std.mem.lastIndexOf(u8, literal, "##").? + 2;
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ literal[0..caret], " ", literal[caret..] });
        defer std.testing.allocator.free(expected);
        try StructuralKeyTest.scenario(literal, caret, .space, expected);
    }
}

test "notes structural keyboard uses current scopes while large notes parse asynchronously" {
    const a = std.testing.allocator;
    const padding: [36 * 1024]u8 = @splat('p');
    const heading = try std.mem.concat(a, u8, &.{ &padding, "\r\n\r\n# 章\r\n## 2.01 标题\r\n##" });
    defer a.free(heading);
    const completed = try std.mem.concat(a, u8, &.{ heading, " 2.2 " });
    defer a.free(completed);
    try StructuralKeyTest.scenario(heading, heading.len, .pending_space, completed);
    const list = try std.mem.concat(a, u8, &.{ &padding, "\r\n\r\n> 9. 甲\r\n> 10. 乙\r\n> 11. 丙\r\n" });
    defer a.free(list);
    const updated = try std.mem.concat(a, u8, &.{ &padding, "\r\n\r\n> 9. 甲\r\n> 10. \r\n> 11. 乙\r\n> 12. 丙\r\n" });
    defer a.free(updated);
    try StructuralKeyTest.scenario(list, padding.len + "\r\n\r\n> 9. 甲".len, .pending_enter, updated);
}

test "notes table Return and Tab retain current structure before the asynchronous parse" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("异步表格");
    const key = try store.createNote(library, null, "测试");
    const padding: [40 * 1024]u8 = @splat('p');
    const source = try std.mem.concat(a, u8, &.{
        &padding,
        "\r\n\r\n| 甲 | 乙 |\r\n| --- | --- |\r\n| 中文 | 右侧 |\r\n\r\n普通正文\r\n",
    });
    defer a.free(source);
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "测试", .body_md = source } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    cx.setFocus(input.input);
    const first: u32 = @intCast(std.mem.indexOf(u8, source, "中文").?);
    const second: u32 = @intCast(std.mem.indexOf(u8, source, "右侧").?);
    try std.testing.expect(input.state.setAccessibilitySelection(first, first));
    cx.handleTextInput("新");
    try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
    // No layout or timer poll between the newly committed edit and this key.
    cx.handleKeyDown(.@"return", .{});
    const actual = input.state.getText();
    // Retain precisely the old row and CRLF; do not insert LF inside a cell.
    try std.testing.expect(std.mem.indexOf(u8, actual, "| 新中文 | 右侧 |\r\n|  |  |\r\n\r\n") != null);
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expect(std.mem.indexOf(u8, input.state.getText(), "| 新中文 | 右侧 |\r\n\r\n") != null);
    try std.testing.expectEqualStrings(input.state.getText(), (try documents.snapshot(view.lease.?)).body_md);
    try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
    try std.testing.expect(input.state.setAccessibilitySelection(first, first));
    cx.handleKeyDown(.tab, .{});
    try std.testing.expectEqual(@as(?usize, @as(usize, second) + "新".len), input.state.cursor.anchor);
    try std.testing.expectEqual(@as(usize, second) + "新右侧".len, input.state.cursor.offset);
    // The same pending revision must not suppress ordinary text input, even
    // when the editor also contains a valid table.
    const prose: u32 = @intCast(std.mem.indexOf(u8, input.state.getText(), "普通正文").? + "普通".len);
    try std.testing.expect(input.state.setAccessibilitySelection(prose, prose));
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(std.mem.indexOf(u8, input.state.getText(), "普通\n正文\r\n") != null);
    cx.handleKeyDown(.z, .{ .super = true });
    // Changing the delimiter detaches the table even if an older projection
    // is available. Literal Source always keeps normal Enter/Tab behavior.
    const marker = std.mem.indexOf(u8, input.state.getText(), "| --- | --- |").? + 2;
    const next_caret = first + "新".len;
    try input.state.replaceRangeWithSelection(marker, marker + 1, "x", .{ .anchor = next_caret, .head = next_caret });
    try std.testing.expect(view.syntax_cache.get(input.state.doc.revision) == null);
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(std.mem.indexOf(u8, input.state.getText(), "| 新\n中文 | 右侧 |") != null);
    cx.handleKeyDown(.z, .{ .super = true });
    cx.handleKeyDown(.z, .{ .super = true });
    try view.perform(.toggle_source);
    try std.testing.expect(view.source_mode);
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(next_caret), @intCast(next_caret)));
    cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(std.mem.indexOf(u8, input.state.getText(), "| 新\n中文 | 右侧 |") != null);
}

const TableSdk = @typeInfo(@typeInfo(@FieldType(ui.Cx, "system_sdk")).optional.child).pointer.child;
const TableBackend = @typeInfo(@FieldType(TableSdk, "vtable")).pointer.child;
const TablePump = @typeInfo(@FieldType(TableBackend, "pump_events")).pointer.child;
const TableClipboard = struct {
    copied: ?[]u8 = null,
    fn deinit(_: *anyopaque, _: std.mem.Allocator) void {}
    fn pump(_: *anyopaque, _: @typeInfo(TablePump).@"fn".param_types[1].?, _: u32) @typeInfo(TablePump).@"fn".return_type.? {
        return .{ .should_continue = true };
    }
    fn set(raw: *anyopaque, value: []const u8) error{OutOfMemory}!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.copied) |old| std.testing.allocator.free(old);
        self.copied = try std.testing.allocator.dupe(u8, value);
    }
    fn get(_: *anyopaque, out: []u8) error{}![]const u8 {
        return out[0..0];
    }
    const vtable: TableBackend = .{ .name = "notes-copy-test", .deinit = deinit, .pump_events = pump, .clipboard = .{ .set_text = set, .get_text = get } };
};

const FindNoteCell = struct {
    fn visit(node: *ui.Node, needle: []const u8) ?*ui.Node {
        if (!node.isDisplayedInTree()) return null;
        if (node.getText()) |text| if (std.mem.eql(u8, text.content, needle)) return node;
        for (node.children.items) |child| {
            if (visit(child, needle)) |found| return found;
        }
        return null;
    }
    fn search(rows: []*ui.Node, needle: []const u8) ?*ui.Node {
        for (rows) |row_node| {
            if (visit(row_node, needle)) |node| return node;
        }
        return null;
    }
};

test "notes table wraps rich body cells to the last glyph without changing source" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("清单");
    const key = try store.createNote(library, null, "任务");
    const path = "/models/qwen4/fp8/sglang/archive/2026-12/" ++
        "weights-shard-00000001-of-00000031/model-parameters/layers/attention0001.safetensors/END-7F9";
    const body =
        "| 项目 | 路径 | 状态 |\n| --- | --- | ---: |\n" ++
        "| 模型 | `" ++ path ++ "` | 就绪 |\n" ++
        "| 样本区（压测用） | https://example.invalid/long/path/to/a/manifest.json | 已完成 |\n\n正文\n\n" ++
        "| 版本 | 容器 |\n| --- | --- |\n| 回归区（演练用） | `image-2026-12-14-sglang-python` |\n";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "任务", .body_md = body } });

    const NativeSystem = @typeInfo(@typeInfo(@TypeOf(@as(ui.Cx, undefined).text.font_system)).optional.child).pointer.child;
    var fonts = try NativeSystem.init(a, io);
    defer fonts.deinit();
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.text.setFontSystem(&fonts);
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(7), .generation = 1 };
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = owner,
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const state = view.input.?.state;
    const revision = state.doc.revision;
    for ([_]f32{ 660, 2100, 760 }, 0..) |width, step| {
        cx.setViewport(width, 640);
        if (step > 0) try view.perform(.toggle_reading_mode);
        layoutTestFrames(cx);
        const vp = state.wrap_map.wrap_width;
        const presentation = &state.markdown.?;
        const header = (try presentation.cells(state.doc, 0, vp)).?;
        const middle = header.cells[1];
        const row = (try presentation.cells(state.doc, 2, vp)).?;
        try std.testing.expectEqual(@as(usize, 3), row.cells.len);
        const code = row.cells[1];
        const content = presentation.textWidth(state.doc, code);
        try std.testing.expectEqual(middle.left, code.left);
        try std.testing.expectEqual(middle.width, code.width);
        try std.testing.expect(code.width < content);
        try std.testing.expect(row.cells[0].width < code.width / 2);
        const head = state.cursor.offset;
        const list = state.vl_state.?;
        const y = list.scroll_state.effectiveScrollY();
        const ordinary = (FindNoteCell.search(list.pool_nodes, "正文") orelse return error.MissingProse).globalRect();
        const label = (FindNoteCell.search(list.pool_nodes, "样本区（压测用）") orelse return error.MissingLabel).globalRect();
        const viewport = state.input_container_node.?.globalRect();
        const right = viewport.x + viewport.w;
        try std.testing.expect(label.x >= viewport.x and label.x + label.w <= right);
        try std.testing.expect(row.cells[0].width > rich_projection.min_column_width);
        try std.testing.expect(row.lines > 1);
        const lh = S.table_row_height_px;
        try std.testing.expectApproxEqAbs(lh * @as(f32, @floatFromInt(row.lines)), list.offsetOf(3) - list.offsetOf(2), 0.5);
        var bytes: usize = 0;
        var first_y: f32 = 0;
        var end_hit: usize = 0;
        for (row.fragments) |frag| {
            if (frag.left != code.left) continue;
            const segment = presentation.cellSegment(state.doc, frag);
            try std.testing.expectEqualStrings(path[bytes..][0..segment.text.len], segment.text);
            try std.testing.expect(frag.width + 0.01 >= presentation.textWidth(state.doc, frag));
            var shaped = std.heap.ArenaAllocator.init(a);
            defer shaped.deinit();
            const glyphs = try segment.visualLine(cx, shaped.allocator());
            try std.testing.expect(glyphs.width <= frag.width + 0.01);
            bytes += segment.text.len;
            const rect = (FindNoteCell.search(list.pool_nodes, segment.text) orelse return error.MissingCode).globalRect();
            if (frag.subline == 0) first_y = rect.y;
            try std.testing.expectApproxEqAbs(first_y + lh * @as(f32, @floatFromInt(frag.subline)), rect.y, 0.5);
            try std.testing.expect(rect.x >= viewport.x and rect.x + rect.w <= right + 1);
            end_hit = state.hitTestAt(rect.x + rect.w - 1, rect.y + rect.h / 2);
            try std.testing.expect(end_hit + 1 >= frag.end and end_hit <= frag.end);
        }
        try std.testing.expectEqual(path.len, bytes);
        const status = (FindNoteCell.search(list.pool_nodes, "就绪") orelse return error.MissingStatus).globalRect();
        const tail = std.mem.indexOf(u8, body, path).? + path.len;
        try std.testing.expect(status.x + status.w <= right + 1);
        try std.testing.expect(end_hit >= tail - 1 and end_hit <= tail + 1);
        try std.testing.expect(!state.panRow(2, 10000));
        const last = (try presentation.cells(state.doc, 3, vp)).?;
        for (last.parts()) |cell| try std.testing.expect(cell.width + 0.01 >= presentation.textWidth(state.doc, cell));
        const compact = (try presentation.cells(state.doc, 9, vp)).?;
        try std.testing.expect(compact.cells[1].width > compact.cells[0].width);
        for (compact.cells) |cell| try std.testing.expect(cell.width >= presentation.textWidth(state.doc, cell));
        try std.testing.expectApproxEqAbs(vp - rich_projection.cell_padding_x, compact.cells[1].left + compact.cells[1].width, 0.1);
        try std.testing.expect(!state.panRow(9, 10000));
        try std.testing.expect(!state.panRow(5, 10000));
        try std.testing.expectEqual(y, list.scroll_state.effectiveScrollY());
        try std.testing.expectEqual(ordinary, FindNoteCell.search(list.pool_nodes, "正文").?.globalRect());
        try std.testing.expectEqual(head, state.cursor.offset);
        try std.testing.expect(!state.panRow(0, -10000));
        layoutTestFrames(cx);
        try std.testing.expectEqual(revision, state.doc.revision);
        try std.testing.expectEqualStrings(body, state.getText());
    }
    const begin = std.mem.indexOf(u8, body, path).?;
    const end = begin + path.len;
    const native = view.input.?.input;
    var clipboard: TableClipboard = .{};
    defer if (clipboard.copied) |value| a.free(value);
    var sdk = TableSdk.init(a, &clipboard, &TableClipboard.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    cx.system_sdk = &sdk;
    defer cx.system_sdk = null;
    cx.setViewport(660, 640);
    layoutTestFrames(cx);
    const editable = native.behavior.interaction.a11y.?.editable_text.?;
    const frame = editable.frame_for_range.?;
    var box: ui.A11yRect = undefined;
    try std.testing.expect(frame(editable.context, @intCast(end - 4), @intCast(end - 4), &box));
    cx.handleMouseDown(box.x, box.y + box.height / 2, .{});
    cx.handleMouseUp(box.x, box.y + box.height / 2);
    layoutTestFrames(cx);
    try std.testing.expectEqual(end - 4, state.cursor.offset);
    try std.testing.expect(state.focused);
    const back = state.cursor.offset;
    cx.handleKeyDown(.up, .{});
    layoutTestFrames(cx);
    try std.testing.expect(state.cursor.offset > begin and state.cursor.offset < back);
    cx.handleKeyDown(.down, .{});
    layoutTestFrames(cx);
    try std.testing.expectEqual(back, state.cursor.offset);
    try std.testing.expect(state.setAccessibilitySelection(@intCast(begin), @intCast(end)));
    for ([_]f32{ 660, 2100, 660 }) |width| {
        cx.setViewport(width, 640);
        layoutTestFrames(cx);
        try std.testing.expect(state.focused and native == view.input.?.input);
        try std.testing.expect(frame(editable.context, @intCast(begin), @intCast(end), &box));
        try std.testing.expect(box.height > S.table_row_height_px);
        try std.testing.expectEqualStrings(path, state.getSelectedText().?);
        cx.handleKeyDown(.c, .{ .super = true });
        try std.testing.expectEqualStrings(path, clipboard.copied orelse return error.ClipboardEmpty);
        try std.testing.expectEqualStrings(body, state.getText());
        try std.testing.expectEqual(revision, state.doc.revision);
    }
    // One replacement spanning several soft lines must paint the marked
    // text once, at the start, hiding the selected tails until cancellation.
    const Tail = struct {
        fn visible(node: *ui.Node) bool {
            if (!node.isDisplayedInTree()) return false;
            if (node.getText()) |text| if (std.mem.endsWith(u8, text.content, "END-7F9")) return true;
            for (node.children.items) |child| if (visible(child)) return true;
            return false;
        }
    };
    try std.testing.expect(Tail.visible(native));
    cx.handleImePreeditReplace("ni", 2, @intCast(begin), @intCast(end));
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, state.getText());
    try std.testing.expect(FindNoteCell.search(state.vl_state.?.pool_nodes, "ni") != null);
    try std.testing.expect(!Tail.visible(native));
    try std.testing.expect(frame(editable.context, @intCast(begin), @intCast(begin), &box));
    try std.testing.expectApproxEqAbs(box.y, state.cursor_node.?.globalRect().y, 1);
    try std.testing.expect(state.cursor_node.?.globalRect().x > box.x);
    cx.handleImePreedit("", 0);
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, state.getText());
    try std.testing.expect(Tail.visible(native));
    try std.testing.expect(state.setAccessibilitySelection(@intCast(back), @intCast(back)));
    layoutTestFrames(cx);
    cx.handleImePreedit("ni", 2);
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, state.getText());
    try std.testing.expect(frame(editable.context, @intCast(back), @intCast(back), &box));
    const caret = state.cursor_node.?.globalRect();
    try std.testing.expectApproxEqAbs(box.y, caret.y, 1);
    try std.testing.expect(caret.x > box.x and caret.x < native.globalRect().x + native.globalRect().w);
    try std.testing.expectApproxEqAbs(caret.y + caret.h - 1, state.preedit_underline_node.?.globalRect().y, 2);
    cx.handleImeCommit("你");
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings("你-7F9", state.getText()[back..][0.."你-7F9".len]);
    cx.handleKeyDown(.z, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, state.getText());
    try std.testing.expect(state.setAccessibilitySelection(@intCast(back), @intCast(back)));
    try std.testing.expect(view.routeDocumentKey(.tab, .{}));
    try std.testing.expectEqualStrings("就绪", state.getSelectedText().?);
    try std.testing.expectEqualStrings(body, state.getText());
}

test "notes renders Markdown tables, task checkboxes and fenced code" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("清单");
    const key = try store.createNote(library, null, "任务");
    const body =
        "# 待办\n\n" ++
        "[] 写方案\n" ++
        "- [x] 读源码\n\n" ++
        "| 名称 | 状态 |\n| --- | --- |\n| 方案 | **进行** |\n| 源码 | 完成 |\n\n" ++
        "~~~sh\n  echo first\n\n  echo second\n~~~\n";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "任务", .body_md = body } });

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(7), .generation = 1 };
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = owner,
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    // Rich editing paints actual cells, not the reader or a spaced-out raw
    // pipe line. Both native hit testing and keyboard editing use their ranges.
    const active_table = view.input.?.state;
    const findCell = FindNoteCell.search;
    const rows = active_table.vl_state.?.pool_nodes;
    const cell_source = std.mem.indexOf(u8, body, "| 源码 |").? + 2;
    const label = findCell(rows, "源码") orelse return error.TestExpectedEqual;
    const canvas = view.input.?.input;
    const source_cell_box = label.globalRect();
    cx.handleMouseDown(source_cell_box.x + 2, source_cell_box.y + source_cell_box.h / 2, .{});
    cx.handleMouseUp(source_cell_box.x + 2, source_cell_box.y + source_cell_box.h / 2);
    layoutTestFrames(cx);
    try std.testing.expectEqual(canvas, view.input.?.input);
    try std.testing.expectEqual(cell_source, active_table.cursor.offset);
    const current_rows = active_table.vl_state.?.pool_nodes;
    const live_label = findCell(current_rows, "源码") orelse return error.TestExpectedEqual;
    const status = findCell(current_rows, "完成") orelse return error.TestExpectedEqual;
    try std.testing.expect(status.globalRect().x > live_label.globalRect().x);
    const status_rect = status.globalRect();
    const status_source = std.mem.indexOf(u8, body, "| 完成 |").? + "| ".len;
    const status_hit = active_table.hitTestAt(status_rect.x + 2, status_rect.y + status_rect.h / 2);
    if (status_hit < status_source or status_hit > status_source + "完成".len) std.debug.print(
        "native Note cell hit={d}, desired={d}, cell={any}, editor={any}, local viewport=({d},{d}), scroll={d}\n",
        .{ status_hit, status_source, status_rect, view.input.?.input.globalRect(), active_table.container_x, active_table.container_y, active_table.vl_state.?.scroll_state.scroll_y },
    );
    try std.testing.expect(status_hit >= status_source and status_hit <= status_source + "完成".len);
    try std.testing.expect(view.routeDocumentKey(.tab, .{}));
    try std.testing.expectEqual(status_source + "完成".len, active_table.cursor.offset);
    cx.handleTextInput("校验通过");
    layoutTestFrames(cx);
    try std.testing.expect(std.mem.indexOf(u8, active_table.getText(), "| 源码 | 校验通过 |") != null);
    cx.handleKeyDown(.z, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, active_table.getText());

    const wide =
        "| 一 | 二 | 三 | 四 | 五 | 六 | 七 | 八 |\n" ++
        "| --- | --- | --- | --- | --- | --- | --- | --- |\n" ++
        "| 1 | 2 | 3 | 4 | 5 | 6 | 7 | 最右 |\n";
    try active_table.replaceRangeWithSelection(0, body.len, wide, .{ .anchor = 0, .head = 0 });
    cx.setViewport(500, 600);
    layoutTestFrames(cx);
    const wide_state = active_table.vl_state.?;
    const first_viewport = active_table.input_container_node.?.globalRect();
    try std.testing.expect(active_table.panRow(2, 1000));
    layoutTestFrames(cx);
    const last_cell = findCell(wide_state.pool_nodes, "最右") orelse return error.TestExpectedEqual;
    const last_rect = last_cell.globalRect();
    try std.testing.expect(last_rect.x >= first_viewport.x and last_rect.x < first_viewport.x + first_viewport.w);
    const last_byte = std.mem.indexOf(u8, wide, "最右").?;
    const last_hit = active_table.hitTestAt(last_rect.x + 2, last_rect.y + last_rect.h / 2);
    try std.testing.expect(last_hit >= last_byte and last_hit <= last_byte + "最右".len);
    try std.testing.expectEqualStrings(wide, active_table.getText());
    cx.handleKeyDown(.z, .{ .super = true });
    cx.setViewport(900, 600);
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, active_table.getText());

    const marker = std.mem.indexOf(u8, body, "[] 写方案").?;
    for ([_][]const u8{ "[x] 写方案", "[ ] 写方案" }, [_][]const u8{ "☐ 写方案", "☑ 写方案" }) |expected, glyph| {
        const checkbox = (findCell(active_table.vl_state.?.pool_nodes, glyph) orelse return error.TestExpectedEqual).globalRect();
        const target_x = checkbox.x + 2;
        const target_y = checkbox.y + checkbox.h / 2;
        const hit = active_table.hitTestAt(target_x, target_y);
        const projected = rich_projection.hitAt(view.syntax_cache.get(active_table.doc.revision).?, active_table.getText(), hit);
        cx.handleMouseDown(target_x, target_y, .{});
        cx.handleMouseUp(target_x, target_y);
        const pending = view.pending;
        layoutTestFrames(cx);
        const current = (try documents.snapshot(view.lease.?)).body_md;
        if (!std.mem.startsWith(u8, current[marker..], expected)) {
            const ax = view.input.?.input.behavior.interaction.a11y.?.editable_text.?;
            var rect: ui.types.A11yRect = undefined;
            const has_rect = ax.frame_for_range.?(ax.context, @intCast(marker), @intCast(marker + 2), &rect);
            std.debug.print("native Note task hit={d}, marker={d}, rect={any}, ax={any}, projected={any}, pending={any}, caret={d}, actual={s}\n", .{ hit, marker, checkbox, if (has_rect) @as(?ui.types.A11yRect, rect) else null, projected, pending, active_table.cursor.offset, current[marker..][0..@min(current.len - marker, 21)] });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(canvas, view.input.?.input);
    }

    const source_with_tasks = view.input.?.state.getText();
    const code_source = std.mem.indexOf(u8, source_with_tasks, "  echo second").?;
    _ = view.revealEditorRange(.{ .start = code_source, .end = code_source }, false);
    layoutTestFrames(cx);
    const code_rect = (findCell(active_table.vl_state.?.pool_nodes, "  echo second") orelse return error.TestExpectedEqual).globalRect();
    cx.handleMouseDown(code_rect.x + 25, code_rect.y + code_rect.h / 2, .{});
    cx.handleMouseUp(code_rect.x + 25, code_rect.y + code_rect.h / 2);
    layoutTestFrames(cx);
    const caret = view.input.?.state.cursor.offset;
    try std.testing.expect(caret > code_source and caret < code_source + "  echo second".len);
    try std.testing.expectEqual(.flex, view.code_buttons[0].style.display);
    try std.testing.expectEqual(.flex, view.code_buttons[1].style.display);
    const code_input = view.input.?.input;
    try view.perform(.toggle_code_wrap);
    layoutTestFrames(cx);
    try std.testing.expect(!view.wrap_code);
    try std.testing.expectEqual(code_input, view.input.?.input);
    try std.testing.expectEqual(caret, view.input.?.state.cursor.offset);
}

test "notes keep the original image after typing above it and apply toolbar formatting to the selection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("回归");
    const note = try store.createNote(library, null, "图片笔记");
    const other = try store.createNote(library, null, "另一篇笔记");
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    var cancel: assets.CancelToken = .{};
    const imported = try assets.importBytes(a, &store, library, png, &cancel, .{});
    const reference = try std.fmt.allocPrint(a, "![图片]({s})", .{imported.relativePath()});
    defer a.free(reference);
    const before = try std.mem.concat(a, u8, &.{ "开头\n\n", reference });
    defer a.free(before);
    const after = try std.mem.concat(a, u8, &.{ "开头\n你好\n", reference });
    defer a.free(after);
    _ = try store.changeNote(note, 1, .{ .save = .{ .title = "图片笔记", .body_md = before } });

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 828);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(1), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    const Raster = struct {
        fn create(_: *anyopaque, w: u32, h: u32) !u32 {
            try std.testing.expectEqual(@as(u32, 1), w);
            try std.testing.expectEqual(@as(u32, 1), h);
            return 42;
        }
        fn update(_: *anyopaque, _: u32, pixels: []const u8) !void {
            try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels);
        }
        fn release(_: *anyopaque, _: u32) void {}

        fn wait(view_: *View) !void {
            for (0..100) |_| {
                layoutTestFrames(view_.cx);
                if (view_.input) |input_| {
                    for (input_.state.vl_state.?.pool_nodes) |row| {
                        for (row.children.items) |child| {
                            if (child.getImage()) |image| {
                                try std.testing.expectEqual(@as(u32, 42), image.texture_id);
                                return;
                            }
                        }
                    }
                } else {
                    for (view_.images.items) |image| {
                        if (image.node.getImage()) |texture| {
                            try std.testing.expectEqual(@as(u32, 42), texture.texture_id);
                            return;
                        }
                    }
                }
                try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            }
            return error.ExpectedRenderedImage;
        }
    };
    view.texture_backend = .{ .context = view, .create = Raster.create, .update = Raster.update, .release = Raster.release };
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, note));
    try Raster.wait(view);
    try view.beginEditing("开头\n".len);
    layoutTestFrames(cx);
    try Raster.wait(view);
    const input = view.input orelse return error.ExpectedEditor;
    const decodes = view.render_counts.decodes;
    cx.handleImePreedit("nihao", 5);
    cx.handleImeCommit("你好");
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(after, input.state.getText());
    try std.testing.expectEqualStrings(after, (try documents.snapshot(view.lease.?)).body_md);
    try Raster.wait(view);
    try std.testing.expectEqual(decodes, view.render_counts.decodes);

    cx.handleKeyDown(.z, .{ .super = true });
    try Raster.wait(view);
    try std.testing.expectEqualStrings(before, input.state.getText());
    cx.handleKeyDown(.z, .{ .super = true, .shift = true });
    try Raster.wait(view);
    try std.testing.expectEqualStrings(after, input.state.getText());

    // Exercise pointer down/up, since invoking the button directly bypasses blur.
    try std.testing.expect(input.state.setAccessibilitySelection("开头\n你好".len, "开头\n".len));
    layoutTestFrames(cx);
    const button = view.format_buttons[2].globalRect();
    cx.handleMouseDown(button.x + button.w / 2, button.y + button.h / 2, .{});
    cx.handleMouseUp(button.x + button.w / 2, button.y + button.h / 2);
    layoutTestFrames(cx);
    const formatted = try std.mem.concat(a, u8, &.{ "开头\n~~你好~~\n", reference });
    defer a.free(formatted);
    try std.testing.expectEqualStrings(formatted, input.state.getText());
    try std.testing.expectEqualStrings(formatted, (try documents.snapshot(view.lease.?)).body_md);
    try std.testing.expectEqual(input.input, cx.focus_manager.getFocused().?);
    const selection = input.state.cursor.selection().?;
    try std.testing.expectEqualStrings("你好", input.state.getText()[selection.start..selection.end]);
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expectEqualStrings(after, input.state.getText());

    // Leaving the note flushes the draft and releases the editor lease.
    try std.testing.expect(openNote(instance, other));
    layoutTestFrames(cx);
    try std.testing.expectEqual(other, view.key.?);
    var saved = try store.loadNote(a, note, .active);
    defer saved.deinit();
    try std.testing.expectEqualStrings(after, saved.value.body_md);
    try std.testing.expect(openNote(instance, note));
    try Raster.wait(view);
    try view.beginEditing("开头\n".len);
    layoutTestFrames(cx);
    try Raster.wait(view);
    try std.testing.expectEqualStrings(after, view.input.?.state.getText());
}

fn layoutTestFrames(cx: *ui.Cx) void {
    for (0..6) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
}

test "notes outline follows native ATX and Setext across editing, source and read-only navigation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const key = try store.createNote(try store.createLibrary("目录测试"), null, "标题");
    const body = "前言 👋\r\n\r\n# 标题一 ###\r\n\r\n小节😀\r\n===\r\n\r\n" ++
        "> 多行\r\n> 标题乙\r\n> ----\r\n\r\n```md\r\n假标题\r\n---\r\n# 错误\r\n```\r\n\r\n---\r\n\r\n##\r\n";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "标题", .body_md = body } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1154, 828);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(2), .generation = 1 };
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = owner,
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    instance.vtable.presentation_changed.?(instance.context, .active);
    const view = from(instance).?;
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    try view.perform(.toggle_outline);
    layoutTestFrames(cx);
    const titles = [_][]const u8{ "标题一", "小节😀", "多行 标题乙" };
    const positions = [_][]const u8{ "# 标题一", "小节😀", "多行" };
    const padding = [_]f32{ 8, 8, 18 };
    try std.testing.expectEqual(titles.len, view.outline_rows.children.items.len);
    for (titles, positions, padding, 0..) |title, needle, indent, i| {
        const row = view.outline_rows.children.items[i];
        const label = row.children.getLast().getText() orelse return error.MissingOutlineLabel;
        try std.testing.expectEqualStrings(title, label.content);
        try std.testing.expectEqual(indent, row.style.padding.left);
        row.behavior.events.on_click.?.invoke();
        layoutTestFrames(cx);
        const input = view.input.?.state;
        const offset = std.mem.indexOf(u8, body, needle).?;
        try std.testing.expectEqual(offset, input.cursor.offset);
        try std.testing.expectEqual(offset, input.cursor.anchor orelse input.cursor.offset);
        try std.testing.expectEqualStrings(body, input.getText());
    }

    // A queued action for an earlier version cannot select an unrelated byte.
    view.outline_rows.children.items[1].behavior.events.on_click.?.invoke();
    const stale = view.pending.?;
    view.pending = null;
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    const editor_input = view.input.?;
    cx.setFocus(editor_input.input);
    try std.testing.expect(editor_input.state.setAccessibilitySelection(0, 0));
    const prefix = "新正文\n\n";
    cx.handleTextInput(prefix);
    layoutTestFrames(cx);
    try std.testing.expect(view.syntax_cache.get(editor_input.state.doc.revision) == null);
    try view.perform(.toggle_outline);
    layoutTestFrames(cx);
    try std.testing.expectEqual(titles.len, view.outline_rows.children.items.len);
    try view.perform(stale);
    try std.testing.expectEqual(prefix.len, editor_input.state.cursor.offset);
    view.outline_rows.children.items[1].behavior.events.on_click.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expectEqual(prefix.len + std.mem.indexOf(u8, body, "小节😀").?, editor_input.state.cursor.offset);

    // A locked note still navigates without changing or unlocking its bytes.
    try view.perform(.toggle_read_only);
    try view.settleSave();
    layoutTestFrames(cx);
    if (view.card != .outline) try view.perform(.toggle_outline);
    layoutTestFrames(cx);
    view.outline_rows.children.items[2].behavior.events.on_click.?.invoke();
    layoutTestFrames(cx);
    const locked = try documents.snapshot(view.lease.?);
    try std.testing.expect(locked.read_only and !locked.dirty);
    try std.testing.expectEqualStrings(prefix ++ body, locked.body_md);
    try std.testing.expectEqual(prefix.len + std.mem.indexOf(u8, body, "多行").?, view.input.?.state.cursor.offset);

    // Opening the outline on an unparsed large source note must use the
    // background parse, not synchronously scan the buffer or reuse old rows.
    try view.perform(.toggle_read_only);
    try view.settleSave();
    layoutTestFrames(cx);
    if (view.card == .outline) try view.perform(.toggle_outline);
    if (!view.source_mode) try view.perform(.toggle_source);
    layoutTestFrames(cx);
    const source_input = view.input.?;
    var longer: std.ArrayList(u8) = .empty;
    defer longer.deinit(a);
    for (0..940) |_| try longer.appendSlice(a, "ordinary text for the background cache.\n");
    try longer.appendSlice(a, "\n异步目录\n======\n");
    cx.setFocus(source_input.input);
    try std.testing.expect(source_input.state.setAccessibilitySelection(0, @intCast(source_input.state.getText().len)));
    cx.handleTextInput(longer.items);
    layoutTestFrames(cx);
    try std.testing.expect(view.syntax_cache.get(source_input.state.doc.revision) == null);
    try view.perform(.toggle_outline);
    try std.testing.expectEqualStrings("正在生成目录…", view.outline_rows.children.items[0].getText().?.content);
    for (0..500) |_| {
        layoutTestFrames(cx);
        if (view.outline_rows.children.items.len == 1 and
            view.outline_rows.children.items[0].children.items.len != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    const async_row = view.outline_rows.children.items[0];
    try std.testing.expectEqual(@as(usize, 1), view.outline_rows.children.items.len);
    try std.testing.expect(async_row.children.items.len != 0);
    try std.testing.expectEqualStrings("异步目录", async_row.children.getLast().getText().?.content);
    async_row.behavior.events.on_click.?.invoke();
    layoutTestFrames(cx);
    try std.testing.expectEqual(std.mem.indexOf(u8, longer.items, "异步目录").?, source_input.state.cursor.offset);
}

test "notes drag handle reorders blocks and appends past the last block" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("清单");
    const key = try store.createNote(library, null, "笔记");
    const body = "甲段落\r\n\r\n乙段落\r\n\r\n丙段落";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "笔记", .body_md = body } });

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(900, 600);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(9), .generation = 1 };
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = owner,
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const canvas = view.input orelse return error.TestExpectedEqual;
    const handle = view.canvas_handle orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("notes.canvas.block-handle", handle.meta.ownership.meta.test_id.?);
    const lease = view.lease.?;
    const target = std.mem.indexOf(u8, body, "丙段落").?;
    const text = canvas.input.behavior.interaction.a11y.?.editable_text.?;
    var from_box: ui.A11yRect = undefined;
    var to_box: ui.A11yRect = undefined;
    try std.testing.expect(text.frame_for_range.?(text.context, @intCast(target), @intCast(target), &from_box));
    try std.testing.expect(text.frame_for_range.?(text.context, 0, 0, &to_box));
    cx.handleMouseMove(from_box.x + 1, from_box.y + 4);
    layoutTestFrames(cx);
    try std.testing.expectEqual(.flex, handle.style.display);
    try std.testing.expectEqual(@as(?usize, target), view.canvas_source);
    const grip = handle.globalRect();
    const grip_x = grip.x + grip.w / 2;
    const grip_y = grip.y + grip.h / 2;
    cx.handleMouseDown(grip_x, grip_y, .{});
    cx.handleMouseMove(grip_x, grip_y - 8);
    cx.handleMouseMove(grip_x, to_box.y + 4);
    cx.handleMouseUp(grip_x, to_box.y + 4);
    layoutTestFrames(cx);
    const reordered = "丙段落\r\n\r\n甲段落\r\n\r\n乙段落";
    try std.testing.expectEqualStrings(reordered, canvas.state.getText());
    try std.testing.expectEqualStrings(reordered, (try documents.snapshot(lease)).body_md);
    try std.testing.expectEqual(canvas.input, view.input.?.input);

    try view.perform(.{ .move_canvas_block = .{ .lease = lease, .revision = canvas.state.doc.revision, .source = 0, .target = reordered.len } });
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, canvas.state.getText());
    cx.handleKeyDown(.z, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(reordered, canvas.state.getText());
    try std.testing.expectEqual(canvas.input, view.input.?.input);
}

test "notes fenced native widget colors visible code in both wrap modes without changing body or selection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const previous_theme = S.theme.currentName();
    defer S.theme.select(previous_theme);
    S.theme.select(.light);
    var store = try Store.init(a, io, temp.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("代码笔记");
    const note = try store.createNote(library, null, "示例");
    const shown = "const title = \"汉😀\"; // 注释";
    const unstyled = "const raw = \"原文\";";
    const body = "```zig\r\n" ++ shown ++ "\r\n```\r\n\r\n```unrecognized-syntax\r\n" ++ unstyled ++ "\r\n```\r\n";
    _ = try store.changeNote(note, 1, .{ .save = .{ .title = "示例", .body_md = body } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(900, 620);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(2), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, note));
    layoutTestFrames(cx);
    const canvas = view.input.?;
    const head = std.mem.indexOf(u8, body, "汉😀").?;
    const anchor = head + "汉😀".len;
    try std.testing.expect(canvas.state.setAccessibilitySelection(@intCast(anchor), @intCast(head)));
    layoutTestFrames(cx);
    const Search = struct {
        fn inspect(node: *ui.Node, needle: []const u8) ?ui.types.TextProps {
            if (node.getText()) |paint| if (std.mem.startsWith(u8, paint.content, needle)) return paint;
            for (node.children.items) |child| if (inspect(child, needle)) |paint| return paint;
            return null;
        }
        fn find(rows: []*ui.Node, needle: []const u8) ?ui.types.TextProps {
            for (rows) |row_node| if (inspect(row_node, needle)) |paint| return paint;
            return null;
        }
        fn color(paint: ui.types.TextProps, word: []const u8) !ui.Color {
            for (paint.spans) |span| if (std.mem.eql(u8, paint.content[span.start..span.end], word)) {
                try std.testing.expect(span.use_monospace_font);
                return span.color orelse error.TestExpectedEqual;
            };
            return error.TestExpectedEqual;
        }
    };
    for ([_]bool{ true, false }) |wrapped| {
        try std.testing.expectEqual(wrapped, view.wrap_code);
        const code_paint = Search.find(canvas.state.vl_state.?.pool_nodes, shown) orelse return error.TestExpectedEqual;
        const kw = try Search.color(code_paint, "const");
        const quoted = try Search.color(code_paint, "\"汉😀\"");
        const comment = try Search.color(code_paint, "// 注释");
        try std.testing.expect(!kw.eql(quoted) and !kw.eql(comment));
        const raw = Search.find(canvas.state.vl_state.?.pool_nodes, unstyled) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(usize, 1), raw.spans.len);
        try std.testing.expectEqual(canvas.input, view.input.?.input);
        try std.testing.expectEqual(@as(?usize, anchor), canvas.state.cursor.anchor);
        try std.testing.expectEqual(head, canvas.state.cursor.offset);
        if (wrapped) {
            try view.perform(.toggle_code_wrap);
            layoutTestFrames(cx);
        }
    }
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    const raw_code = Search.find(canvas.state.vl_state.?.pool_nodes, shown) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), raw_code.spans.len);
    try std.testing.expectEqualStrings(body, canvas.state.getText());
    try std.testing.expectEqualStrings(body, (try documents.snapshot(view.lease.?)).body_md);
    try std.testing.expectEqual(@as(?usize, anchor), canvas.state.cursor.anchor);
    try std.testing.expectEqual(head, canvas.state.cursor.offset);
    const revision = canvas.state.doc.revision;
    cx.handleTextInput("中文");
    cx.handleKeyDown(.z, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expectEqualStrings(body, canvas.state.getText());
    try std.testing.expectEqual(@as(u64, revision + 2), canvas.state.doc.revision);
}

test "notes native formula block shares exact paint source selection IME and accessibility geometry" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("公式验证");
    const key = try store.createNote(library, null, "公式");
    const body = "正文\r\n\r\n$$\r\n\\frac{j^2}{\\sqrt{x}}\r\n$$\r\n\r\n" ++
        "只保留行内 $q^2$。\r\n\r\n" ++
        "$$\r\n\\text{😀}\r\n$$\r\n";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "公式", .body_md = body } });
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(940, 650);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    const before_rev = input.state.doc.revision;
    const raw_formula_start = std.mem.indexOf(u8, body, "$$").?;
    const edit_at = std.mem.indexOf(u8, body, "\\frac").?;
    const raw_formula_end = std.mem.indexOfPos(u8, body, edit_at, "$$").? + 3; // native whole-line end includes CR
    const inspect = struct {
        fn visit(node: *ui.Node, id: ?[]const u8, raw: ?[]const u8) ?*ui.Node {
            if (!node.isDisplayedInTree()) return null;
            if (id) |needle| {
                if (std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", needle)) return node;
            }
            if (raw) |needle| {
                if (node.getText()) |paint| if (std.mem.indexOf(u8, paint.content, needle) != null) return node;
            }
            for (node.children.items) |child| if (visit(child, id, raw)) |hit| return hit;
            return null;
        }
    }.visit;
    const vector = inspect(input.input, "textarea.native-block", null) orelse return error.TestExpectedNativeVector;
    const rect = vector.globalRect();
    try std.testing.expect(rect.w > 20 and rect.h > 20);
    try std.testing.expect(vector.layoutOutputPtr().?.vector.fill.path.?.commands.len > 60);
    try std.testing.expect(inspect(input.input, null, "\\frac{") == null);
    try std.testing.expect(inspect(input.input, null, "\\text{😀}") != null);
    try std.testing.expect(inspect(input.input, null, "$q^2$") != null);

    const host = input.input.behavior.interaction.a11y.?.editable_text.?;
    var bounds: ui.A11yRect = undefined;
    try std.testing.expect(host.frame_for_range.?(host.context, @intCast(edit_at), @intCast(edit_at + 7), &bounds));
    try std.testing.expectApproxEqAbs(rect.x, bounds.x, 0.02);
    try std.testing.expectApproxEqAbs(rect.y, bounds.y, 0.02);
    try std.testing.expectApproxEqAbs(rect.w, bounds.width, 0.02);
    try std.testing.expectApproxEqAbs(rect.h, bounds.height, 0.02);
    var point_start: u32 = 0;
    var point_end: u32 = 0;
    try std.testing.expect(host.range_at_point.?(host.context, rect.x + rect.w / 2, rect.y + rect.h / 2, &point_start, &point_end));
    try std.testing.expectEqual(raw_formula_start, point_start);
    try std.testing.expectEqual(raw_formula_end, point_end);

    cx.setFocus(input.input);
    try std.testing.expectEqual(edit_at, input.state.hitTestAt(rect.x + rect.w / 2, rect.y + rect.h / 2));
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(edit_at), @intCast(edit_at)));
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.native-block", null) == null);
    try std.testing.expect(inspect(input.input, null, "\\frac{") != null);
    cx.handleImePreedit("候选", "候选".len);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.imeIsComposing());
    try std.testing.expect(inspect(input.input, "textarea.native-block", null) == null);
    try std.testing.expectEqual(before_rev, input.state.doc.revision);
    try std.testing.expectEqualStrings(body, input.state.getText());
    input.state.cancelImeComposition();

    try std.testing.expect(input.state.setAccessibilitySelection(0, 0));
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.native-block", null) != null);
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.native-block", null) == null);
    try std.testing.expect(inspect(input.input, null, "\\frac{") != null);
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.native-block", null) != null);
    try std.testing.expectEqual(input.input, view.input.?.input);
    try std.testing.expectEqual(before_rev, input.state.doc.revision);
    try std.testing.expectEqualStrings(body, (try documents.snapshot(view.lease.?)).body_md);
}

test "notes inline math shares window font paths soft wraps and accessible cursor geometry" {
    try verifyInlineMath("\n");
}

test "notes CRLF inline math preserves exact UTF8 source and hides only the zero width terminator" {
    try verifyInlineMath("\r\n");
}

fn verifyInlineMath(comptime newline: []const u8) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("行内公式");
    const key = try store.createNote(library, null, "验证");
    const expression = "$\\frac{j^2}{\\sqrt{x}}$";
    const first = "Before ";
    const suffix = " after formula alpha beta gamma delta epsilon next words.";
    const plain = first ++ "alpha beta gamma delta epsilon theta omega " ++ expression ++ suffix;
    const body = plain ++ newline ++ newline ++ "right שלום $q^2$ tail" ++ newline ++ newline ++ "文字 **粗体** $w^2$。" ++ newline;
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "验证", .body_md = body } });
    const NativeSystem = @typeInfo(@typeInfo(@TypeOf(@as(ui.Cx, undefined).text.font_system)).optional.child).pointer.child;
    const FontPointer = @typeInfo(@typeInfo(@TypeOf(NativeSystem.findFont)).@"fn".return_type.?).error_union.payload;
    var fonts = try NativeSystem.init(a, io);
    defer fonts.deinit();
    // Use a deliberately non-default typeface to make a hidden system-font
    // substitution observable from the exact geometry.
    const current = try fonts.findFont(.{ .family = "Menlo", .size = 14, .weight = .regular });
    defer current.deinit();
    const Resolve = struct {
        fn font(raw: *anyopaque, opts: ui.Cx.ShapeTextOpts) ?FontPointer {
            _ = opts;
            return @ptrCast(@alignCast(raw));
        }
    };
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.text.setFontSystem(&fonts);
    cx.text.font_resolve_ctx = current;
    cx.text.font_resolve_fn = Resolve.font;
    cx.setViewport(860, 640);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(7), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    const before_rev = input.state.doc.revision;
    const edit_start = std.mem.indexOf(u8, body, expression).?;
    const raw_font = view.markdownOptions().base_font_size;
    const expected = try cx.text.visualLine(.{ .text = first, .font_family = "system", .font_size = raw_font, .font_weight = 400 });
    try std.testing.expectEqual(@as(usize, 1), view.inline_math.count);
    const wide = view.inline_math.items[0].plan;
    try std.testing.expectApproxEqAbs(expected.width, wide.placements[0].rect.width, 0.03);

    const inspect = struct {
        fn visit(node: *ui.Node, id: []const u8) ?*ui.Node {
            if (!node.isDisplayedInTree()) return null;
            if (std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", id)) return node;
            for (node.children.items) |child| if (visit(child, id)) |hit| return hit;
            return null;
        }
    }.visit;
    cx.setViewport(500, 640);
    layoutTestFrames(cx);
    try std.testing.expectEqual(@as(usize, 1), view.inline_math.count);
    const narrow = view.inline_math.items[0].plan;
    try std.testing.expect(narrow.rows.len > 1);
    const vector = inspect(input.input, "textarea.inline-formula") orelse return error.ExpectedInlineFormula;
    const note_rect = vector.globalRect();
    try std.testing.expect(note_rect.w > 12 and note_rect.h > 12);
    try std.testing.expect(vector.layoutOutputPtr().?.vector.fill.path.?.commands.len > 30);
    try std.testing.expect(inspect(input.input, "textarea.inline-text") != null);

    const ax = input.input.behavior.interaction.a11y.?.editable_text.?;
    var rect: ui.A11yRect = undefined;
    try std.testing.expect(ax.frame_for_range.?(ax.context, @intCast(edit_start + 1), @intCast(edit_start + expression.len - 1), &rect));
    try std.testing.expectApproxEqAbs(note_rect.x, rect.x, 0.02);
    try std.testing.expectApproxEqAbs(note_rect.y, rect.y, 0.02);
    try std.testing.expectApproxEqAbs(note_rect.w, rect.width, 0.02);
    try std.testing.expectApproxEqAbs(note_rect.h, rect.height, 0.02);
    var lo: u32 = 0;
    var hi: u32 = 0;
    const x = note_rect.x + note_rect.w / 2;
    const y = note_rect.y + note_rect.h / 2;
    try std.testing.expect(ax.range_at_point.?(ax.context, x, y, &lo, &hi));
    try std.testing.expectEqual(edit_start, lo);
    try std.testing.expectEqual(edit_start + expression.len, hi);
    try std.testing.expectEqual(edit_start + 1, input.state.hitTestAt(x, y));
    cx.setFocus(input.input);
    cx.handleMouseDown(x, y, .{});
    cx.handleMouseUp(x, y);
    try std.testing.expectEqual(edit_start + 1, input.state.cursor.offset);
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.inline-formula") == null);
    cx.handleImePreedit("候选", "候选".len);
    layoutTestFrames(cx);
    try std.testing.expect(input.state.imeIsComposing());
    try std.testing.expect(inspect(input.input, "textarea.inline-formula") == null);
    try std.testing.expectEqual(before_rev, input.state.doc.revision);
    try std.testing.expectEqualStrings(body, input.state.getText());
    input.state.cancelImeComposition();
    try std.testing.expect(input.state.setAccessibilitySelection(0, 0));
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.inline-formula") != null);
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.inline-formula") == null);
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try std.testing.expect(inspect(input.input, "textarea.inline-formula") != null);
    try std.testing.expectEqual(input.input, view.input.?.input);
    if (newline.len == 2) {
        const final_row = &view.inline_math.items[0].plan.rows[view.inline_math.items[0].plan.rows.len - 1];
        // The real source ledger encompasses CR but has no caret there.
        try std.testing.expectEqual(plain.len + 1, final_row.source.end);
        try std.testing.expect(view.inline_math.items[0].plan.caret(.{ .byte = .{ .value = plain.len + 1 } }) == null);
        cx.setFocus(input.input);
        const first_wrap_end = view.inline_math.items[0].plan.rows[0].source.end;
        try std.testing.expect(first_wrap_end < plain.len);
        try std.testing.expect(input.state.setAccessibilitySelection(0, 0));
        layoutTestFrames(cx);
        cx.handleKeyDown(.end, .{});
        try std.testing.expectEqual(first_wrap_end, input.state.cursor.offset);
        try std.testing.expect(input.state.setAccessibilitySelection(@intCast(plain.len - 2), @intCast(plain.len - 2)));
        layoutTestFrames(cx);
        cx.handleKeyDown(.end, .{});
        try std.testing.expectEqual(@as(usize, plain.len), input.state.cursor.offset);
        layoutTestFrames(cx);
        cx.handleKeyDown(.right, .{});
        try std.testing.expectEqual(@as(usize, plain.len + 2), input.state.cursor.offset);
        try std.testing.expectEqualStrings(body, input.state.getText());
    }
    try std.testing.expectEqualStrings(body, (try documents.snapshot(view.lease.?)).body_md);
}

test "notes reopened formulas and caret settle through idle frame wakes without user input" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("重开");
    const key = try store.createNote(library, null, "已保存");
    const source = "前文\r\n\r\n$$\r\n\\frac{j^2}{\\sqrt{x}}\r\n$$\r\n\r\n" ++
        "Before alpha $q^2$ after.\r\n\r\n结束";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "已保存", .body_md = source } });
    const NativeSystem = @typeInfo(@typeInfo(@TypeOf(@as(ui.Cx, undefined).text.font_system)).optional.child).pointer.child;
    const FontPointer = @typeInfo(@typeInfo(@TypeOf(NativeSystem.findFont)).@"fn".return_type.?).error_union.payload;
    var fonts = try NativeSystem.init(a, io);
    defer fonts.deinit();
    const current = try fonts.findFont(.{ .family = "Menlo", .size = 14, .weight = .regular });
    defer current.deinit();
    const Fixture = struct {
        fn font(raw: *anyopaque, _: ui.Cx.ShapeTextOpts) ?FontPointer {
            return @ptrCast(@alignCast(raw));
        }
        fn hasPaint(node: *ui.Node, id: []const u8) bool {
            if (!node.isDisplayedInTree()) return false;
            if (std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", id) and node.globalRect().h > 12) return true;
            for (node.children.items) |child| if (hasPaint(child, id)) return true;
            return false;
        }
        fn hasCaret(state: *const NativeTextarea) bool {
            const rect = (state.cursor_node orelse return false).globalRect();
            return rect.w > 0 and rect.h > 12;
        }
        fn frame(cx: *ui.Cx) void {
            cx.advanceFrameClock();
            cx.layout();
            _ = cx.render();
        }
    };
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.text.setFontSystem(&fonts);
    cx.text.font_resolve_ctx = current;
    cx.text.font_resolve_fn = Fixture.font;
    cx.setViewport(1100, 780);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(11), .generation = 2 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    layoutTestFrames(cx);
    try std.testing.expect(openNote(instance, key));
    Fixture.frame(cx); // only this input/open-triggered frame is guaranteed
    // This late mount follows the before-render traversal. A different
    // widget or accidental input can give a scene frame, but this Canvas
    // must itself have a next-frame continuation even in a fully quiet host.
    try std.testing.expectEqual(@as(?u64, 1), cx.next_redraw_delay_ns);
    const canvas = view.input orelse return error.MissingEditor;
    try std.testing.expectEqualStrings(source, canvas.state.getText());
    const revision = canvas.state.doc.revision;
    const caret = canvas.state.cursor.offset;
    const anchor = canvas.state.cursor.anchor;
    for (0..8) |_| {
        if (!cx.wantsFrame()) break;
        Fixture.frame(cx);
        if (Fixture.hasPaint(canvas.input, "textarea.native-block") and
            Fixture.hasPaint(canvas.input, "textarea.inline-formula") and Fixture.hasCaret(canvas.state)) break;
    }
    try std.testing.expect(Fixture.hasPaint(canvas.input, "textarea.native-block"));
    try std.testing.expect(Fixture.hasPaint(canvas.input, "textarea.inline-formula"));
    try std.testing.expect(canvas.state.focused);
    try std.testing.expect(Fixture.hasCaret(canvas.state));
    try std.testing.expectEqual(revision, canvas.state.doc.revision);
    try std.testing.expectEqual(caret, canvas.state.cursor.offset);
    try std.testing.expectEqual(anchor, canvas.state.cursor.anchor);
    try std.testing.expectEqualStrings(source, canvas.state.getText());
}

test "notes native Mermaid uses the same painted block accessibility and edit geometry and keeps unsafe diagrams raw" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("流程图验证");
    const key = try store.createNote(library, null, "流程图");
    const exact_diagram = "```mermaid\r\nflowchart LR\r\n  A(开始) -->|正常| B{核验}\r\n  B -. 重试 .-> A\r\n  B --- C((完成))\r\n```";
    const exact_unsafe = "```mermaid\r\ngraph LR\r\nclick A \"https://example.invalid\"\r\n```";
    const exact_nested = "> ```mermaid\r\n> graph LR\r\n> A[引用里] --> B\r\n> ```";
    const exact_unclosed = "```mermaid\r\nflowchart LR\r\nA[围栏未关闭]-->B";
    const body = "正文\r\n\r\n" ++ exact_diagram ++ "\r\n\r\n" ++ exact_unsafe ++ "\r\n\r\n" ++ exact_nested ++ "\r\n\r\n" ++ exact_unclosed;
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "流程图", .body_md = body } });
    const NativeSystem = @typeInfo(@typeInfo(@TypeOf(@as(ui.Cx, undefined).text.font_system)).optional.child).pointer.child;
    const FontPointer = @typeInfo(@typeInfo(@TypeOf(NativeSystem.findFont)).@"fn".return_type.?).error_union.payload;
    var fonts = try NativeSystem.init(a, io);
    defer fonts.deinit();
    const face = try fonts.findFont(.{ .family = "Menlo", .size = 15, .weight = .regular });
    defer face.deinit();
    const Probe = struct {
        fn font(raw: *anyopaque, _: ui.Cx.ShapeTextOpts) ?FontPointer {
            return @ptrCast(@alignCast(raw));
        }
        fn visit(node: *ui.Node, id: ?[]const u8, raw: ?[]const u8) ?*ui.Node {
            if (!node.isDisplayedInTree()) return null;
            if (id) |needle| if (std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", needle)) return node;
            if (raw) |needle| if (node.getText()) |paint| if (std.mem.indexOf(u8, paint.content, needle) != null) return node;
            for (node.children.items) |child| if (visit(child, id, raw)) |found| return found;
            return null;
        }
    };
    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.text.setFontSystem(&fonts);
    cx.text.font_resolve_ctx = face;
    cx.text.font_resolve_fn = Probe.font;
    cx.setViewport(1110, 820);
    try cx.setTestFrameStep(16);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(14), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);
    const input = view.input.?;
    const t = std.testing;
    const revision = input.state.doc.revision;
    const opening = std.mem.indexOf(u8, body, exact_diagram).?;
    const edit = std.mem.indexOf(u8, body, "flowchart LR").?;
    const vector = Probe.visit(input.input, "textarea.native-block", null) orelse return error.TestExpectedNativeFlowchart;
    const painted = vector.globalRect();
    try t.expect(painted.w > 250 and painted.h > 90);
    const rendered = vector.layoutOutputPtr().?.vector.fill.path.?.commands.len;
    try t.expect(rendered > 150 and rendered <= 4096);
    try t.expectEqual(@as(usize, 1), view.mermaid_preview.prepared_count);
    try t.expect(Probe.visit(input.input, null, "B{核验}") == null);
    try t.expect(Probe.visit(input.input, null, "click A") != null);
    try t.expect(Probe.visit(input.input, null, "> A[引用里]") != null);
    try t.expect(Probe.visit(input.input, null, "A[围栏未关闭]") != null);
    const projection = View.projectNativeBlocks(view, revision);
    try t.expectEqual(@as(usize, 1), projection.len);
    try t.expectEqual(opening, projection[0].start);
    try t.expectEqual(edit, projection[0].edit_at);
    try t.expectEqual(opening + exact_diagram.len + 1, projection[0].end); // CRLF is unchanged.

    const ax = input.input.behavior.interaction.a11y.?.editable_text.?;
    var bounds: ui.A11yRect = undefined;
    try t.expect(ax.frame_for_range.?(ax.context, @intCast(edit), @intCast(edit + "flowchart LR".len), &bounds));
    try t.expectApproxEqAbs(painted.x, bounds.x, 0.02);
    try t.expectApproxEqAbs(painted.y, bounds.y, 0.02);
    try t.expectApproxEqAbs(painted.w, bounds.width, 0.02);
    try t.expectApproxEqAbs(painted.h, bounds.height, 0.02);
    const x = painted.x + painted.w / 2;
    const y = painted.y + painted.h / 2;
    var first: u32 = 0;
    var last: u32 = 0;
    try t.expect(ax.range_at_point.?(ax.context, x, y, &first, &last));
    try t.expectEqual(opening, first);
    try t.expectEqual(opening + exact_diagram.len + 1, last);
    try t.expectEqual(edit, input.state.hitTestAt(x, y));

    cx.setFocus(input.input);
    try t.expect(input.state.setAccessibilitySelection(@intCast(edit), @intCast(edit)));
    layoutTestFrames(cx);
    try t.expect(Probe.visit(input.input, "textarea.native-block", null) == null);
    try t.expect(Probe.visit(input.input, null, "B{核验}") != null);
    cx.handleImePreedit("候选", "候选".len);
    layoutTestFrames(cx);
    try t.expect(input.state.imeIsComposing());
    try t.expect(Probe.visit(input.input, "textarea.native-block", null) == null);
    try t.expectEqual(revision, input.state.doc.revision);
    try t.expectEqualStrings(body, input.state.getText());
    input.state.cancelImeComposition();
    try t.expect(input.state.setAccessibilitySelection(0, 0));
    layoutTestFrames(cx);
    try t.expect(Probe.visit(input.input, "textarea.native-block", null) != null);
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try t.expect(Probe.visit(input.input, "textarea.native-block", null) == null);
    try t.expect(Probe.visit(input.input, null, "B{核验}") != null);
    try view.perform(.toggle_source);
    layoutTestFrames(cx);
    try t.expect(Probe.visit(input.input, "textarea.native-block", null) != null);
    try t.expectEqual(input.input, view.input.?.input);
    try t.expectEqual(revision, input.state.doc.revision);
    try t.expectEqualStrings(body, (try documents.snapshot(view.lease.?)).body_md);
}

test "notes reading mode, selection toolbar, wrap-on-selection, and slash command palette" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var store = try Store.init(a, io, temporary.dir);
    defer store.deinit();
    var documents = sessions.Sessions.init(a, &store);
    defer documents.deinit();
    const library = try store.createLibrary("体验测试");
    const key = try store.createNote(library, null, "笔记");
    const body = "# 标题\n\n点击 **重点** 词汇\n\n";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "笔记", .body_md = body } });

    const cx = try ui.Cx.init(a, io);
    defer cx.deinit();
    cx.setViewport(1200, 800);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const instance = try mount(.{
        .cx = cx,
        .scope = scope,
        .slot = cx.root.?,
        .owner = .{ .session_id = @fromBackingInt(19), .generation = 1 },
        .connection = .{ .protocol_id = "notes", .name = "笔记", .payload_version = 1, .payload = "{}" },
    }, &store, &documents);
    defer instance.vtable.unmount(instance.context);
    const view = from(instance).?;
    instance.vtable.presentation_changed.?(instance.context, .active);
    try std.testing.expect(openNote(instance, key));
    layoutTestFrames(cx);

    const input = view.input.?;
    cx.setFocus(input.input);
    layoutTestFrames(cx);

    // 1. Selection bar visibility & wrap-on-selection
    const word_start = std.mem.indexOf(u8, body, "词汇").?;
    const word_end = word_start + "词汇".len;
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(word_start), @intCast(word_end)));
    layoutTestFrames(cx);
    try std.testing.expect(view.selection_bar != null and view.selection_bar.?.style.display != .none);
    cx.handleTextInput("*");
    try std.testing.expectEqualStrings("# 标题\n\n点击 **重点** *词汇*\n\n", input.state.getText());
    const inner_sel = input.state.cursor.selection().?;
    try std.testing.expectEqual(word_start + 1, inner_sel.start);
    try std.testing.expectEqual(word_end + 1, inner_sel.end);

    // 2. Slash command palette on '/' + filter + Return
    const tail = input.state.getText().len;
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(tail), @intCast(tail)));
    layoutTestFrames(cx);
    try std.testing.expect(view.selection_bar.?.style.display == .none);
    cx.handleTextInput("/code");
    layoutTestFrames(cx);
    try std.testing.expect(view.slash_palette != null and view.slash_palette.?.open);
    try std.testing.expectEqual(@as(usize, 1), view.slash_palette.?.match_count);
    cx.handleKeyDown(.@"return", .{});
    layoutTestFrames(cx);
    try std.testing.expect(!view.slash_palette.?.open);
    try std.testing.expect(std.mem.endsWith(u8, input.state.getText(), "```\n\n```"));

    // 3. Reading mode via Cmd+E hides caret and keeps syntax markers collapsed
    const bold_open = std.mem.indexOf(u8, input.state.getText(), "**重点**").? + 1;
    try std.testing.expect(input.state.setAccessibilitySelection(@intCast(bold_open), @intCast(bold_open)));
    layoutTestFrames(cx);
    try NotePaintFrames.expect(cx, input.input, "点击 **重点** 词汇");
    cx.handleKeyDown(.e, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expect(view.reading_mode);
    try std.testing.expect(input.state.read_only);
    try std.testing.expect(input.state.hide_caret);
    try NotePaintFrames.expect(cx, input.input, "点击 重点 词汇");
    cx.handleKeyDown(.e, .{ .super = true });
    layoutTestFrames(cx);
    try std.testing.expect(!view.reading_mode);
    try std.testing.expect(!input.state.read_only);
    try std.testing.expect(!input.state.hide_caret);
}

const MinimalUtf8Diff = struct {
    changed: bool,
    start: usize = 0,
    old_end: usize = 0,
    insert: []const u8 = "",
};

/// Compute the smallest UTF-8-boundary-safe replacement range transforming `old` into `new`.
fn computeMinimalUtf8Diff(old: []const u8, new: []const u8) MinimalUtf8Diff {
    const min_len = @min(old.len, new.len);
    var prefix: usize = 0;
    while (prefix < min_len and old[prefix] == new[prefix]) : (prefix += 1) {}
    if (prefix == old.len and prefix == new.len) {
        return .{ .changed = false };
    }
    // Back up off UTF-8 continuation bytes so `start` falls on a codepoint boundary.
    while (prefix > 0 and ((prefix < old.len and (old[prefix] & 0xC0) == 0x80) or
        (prefix < new.len and (new[prefix] & 0xC0) == 0x80)))
    {
        prefix -= 1;
    }

    var old_end = old.len;
    var new_end = new.len;
    while (old_end > prefix and new_end > prefix and old[old_end - 1] == new[new_end - 1]) {
        old_end -= 1;
        new_end -= 1;
    }
    // Advance off UTF-8 continuation bytes so `old_end`/`new_end` fall on codepoint boundaries.
    while (old_end < old.len and new_end < new.len and
        ((old[old_end] & 0xC0) == 0x80 or (new[new_end] & 0xC0) == 0x80))
    {
        old_end += 1;
        new_end += 1;
    }
    return .{
        .changed = true,
        .start = prefix,
        .old_end = old_end,
        .insert = new[prefix..new_end],
    };
}

test "computeMinimalUtf8Diff handles identical, ASCII, CJK, and emoji edits on UTF-8 boundaries" {
    const eq = computeMinimalUtf8Diff("hello 世界", "hello 世界");
    try std.testing.expect(!eq.changed);

    // Pure middle ASCII insertion
    const ins = computeMinimalUtf8Diff("abcdef", "abcXYdef");
    try std.testing.expect(ins.changed);
    try std.testing.expectEqual(@as(usize, 3), ins.start);
    try std.testing.expectEqual(@as(usize, 3), ins.old_end);
    try std.testing.expectEqualStrings("XY", ins.insert);

    // Pure middle deletion
    const del = computeMinimalUtf8Diff("abcXYdef", "abcdef");
    try std.testing.expect(del.changed);
    try std.testing.expectEqual(@as(usize, 3), del.start);
    try std.testing.expectEqual(@as(usize, 5), del.old_end);
    try std.testing.expectEqualStrings("", del.insert);

    // CJK replacement sharing leading UTF-8 bytes (e.g. '你' E4BDA0 vs '他' E4BB96)
    const cjk_old = "前你后";
    const cjk_new = "前他后";
    const cjk = computeMinimalUtf8Diff(cjk_old, cjk_new);
    try std.testing.expect(cjk.changed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cjk_old[0..cjk.start]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cjk.insert));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cjk_old[cjk.old_end..]));
    try std.testing.expectEqualStrings("你", cjk_old[cjk.start..cjk.old_end]);
    try std.testing.expectEqualStrings("他", cjk.insert);

    // Emoji replacement sharing leading/trailing UTF-8 bytes (😀 F09F9880 vs 😁 F09F9881)
    const em_old = "a😀b";
    const em_new = "a😁b";
    const em = computeMinimalUtf8Diff(em_old, em_new);
    try std.testing.expect(em.changed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(em_old[0..em.start]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(em.insert));
    try std.testing.expect(std.unicode.utf8ValidateSlice(em_old[em.old_end..]));
    try std.testing.expectEqualStrings("😀", em_old[em.start..em.old_end]);
    try std.testing.expectEqualStrings("😁", em.insert);

    // Emoji insertion/deletion at boundary sharing suffix byte
    const em2_old = "x🎉🎉y";
    const em2_new = "x🎉y";
    const em2 = computeMinimalUtf8Diff(em2_old, em2_new);
    try std.testing.expect(em2.changed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(em2_old[0..em2.start]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(em2.insert));
    try std.testing.expect(std.unicode.utf8ValidateSlice(em2_old[em2.old_end..]));
    try std.testing.expectEqualStrings("🎉", em2_old[em2.start..em2.old_end]);
    try std.testing.expectEqualStrings("", em2.insert);
}
