//! Main-thread Zig adapter for the offline Notes WebKit editor surface.
//! Owns the embedded `zw-note://` frontend bundle, dispatches JSON commands,
//! parses structured inbound events, and serves verified `zw-note-asset://`
//! images directly from `Store` via `assets.readVerifiedAsset`.
const std = @import("std");
const ui = @import("ui");
const web_surface = @import("../../host/web_surface.zig");
const model = @import("model.zig");
const local_files = @import("local_files.zig");
const md_file_io = @import("../markdown_file/file_io.zig");
const Store = @import("store.zig").Store;
const assets = @import("assets.zig");

pub const embedded_index_html = @embedFile("web_assets/index.html");
pub const embedded_editor_css = @embedFile("web_assets/editor.css");
pub const embedded_editor_js = @embedFile("web_assets/editor.js");

const NativeSurface = opaque {};

const NativeRect = extern struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    fn from(rect: ui.ComputedRect) NativeRect {
        if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
            !std.math.isFinite(rect.w) or !std.math.isFinite(rect.h))
        {
            return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        }
        return .{
            .x = rect.x,
            .y = rect.y,
            .w = @max(0, rect.w),
            .h = @max(0, rect.h),
        };
    }
};

const NativeBundle = extern struct {
    index_html: [*]const u8,
    index_html_len: usize,
    editor_css: [*]const u8,
    editor_css_len: usize,
    editor_js: [*]const u8,
    editor_js_len: usize,
};

pub const Motion = extern struct {
    opacity: f32 = 1.0,
    translate_x: f32 = 0.0,
    scale: f32 = 1.0,
    anchor_center_x: f32 = 0.0,
    anchor_center_y: f32 = 0.0,
    corner_radius: f32 = 0.0,
    active: c_int = 0,
};

pub const Occlusion = web_surface.Occlusion;
pub const HostKey = web_surface.HostKey;
pub const InputCallback = *const fn (context: ?*anyopaque) callconv(.c) void;

const MessageCallback = *const fn (
    context: ?*anyopaque,
    json_bytes: [*]const u8,
    json_len: usize,
) callconv(.c) void;

const AssetReader = *const fn (
    context: ?*anyopaque,
    library_id: [*]const u8,
    library_id_len: usize,
    relative_path: [*]const u8,
    relative_path_len: usize,
    out_bytes: *[*]u8,
    out_len: *usize,
    out_mime: *[*:0]const u8,
) callconv(.c) c_int;

const AssetFree = *const fn (
    context: ?*anyopaque,
    bytes: [*]u8,
    len: usize,
) callconv(.c) void;

extern fn zw_notes_web_create(
    bundle: *const NativeBundle,
    on_message: ?MessageCallback,
    message_context: ?*anyopaque,
    asset_reader: ?AssetReader,
    asset_free: ?AssetFree,
    asset_context: ?*anyopaque,
) ?*NativeSurface;

extern fn zw_notes_web_destroy(surface: *NativeSurface) void;
extern fn zw_notes_web_set_inspectable(surface: *NativeSurface, enabled: c_int) c_int;
extern fn zw_notes_web_set_background(surface: *NativeSurface, r: f32, g: f32, b: f32, a: f32) void;
extern fn zw_notes_web_set_scrim(surface: *NativeSurface, r: f32, g: f32, b: f32, a: f32) void;
extern fn zw_notes_web_set_document_body(
    surface: *NativeSurface,
    bytes: [*]const u8,
    len: usize,
    revision_token: u64,
) c_int;
extern fn zw_notes_web_post_json(
    surface: *NativeSurface,
    json_bytes: [*]const u8,
    json_len: usize,
) c_int;
extern fn zw_notes_web_sync(
    surface: *NativeSurface,
    zenit_window: *anyopaque,
    slot: NativeRect,
    clip: NativeRect,
    occlusions: [*]const Occlusion,
    occlusion_count: usize,
    motion: Motion,
    visible: c_int,
    input_enabled: c_int,
    bring_to_front: c_int,
    host_key: ?HostKey,
    host_key_context: ?*anyopaque,
    focus_entered: ?InputCallback,
    focus_exited: ?InputCallback,
    left_press: ?InputCallback,
    input_context: ?*anyopaque,
) c_int;
extern fn zw_notes_web_flush_sync(surface: *NativeSurface, timeout_ms: u32) c_int;
extern fn zw_notes_web_attach_to_panel(surface: *NativeSurface, parent_nsview: *anyopaque, slot: NativeRect) c_int;
extern fn zw_notes_web_hide(surface: *NativeSurface) void;
extern fn zw_notes_web_detach(surface: *NativeSurface) void;
extern fn zw_notes_web_focus(surface: *NativeSurface) c_int;
extern fn zw_notes_web_release_focus(surface: *NativeSurface) void;
extern fn zw_notes_web_has_focus(surface: *NativeSurface) c_int;
extern fn zw_notes_web_open_external_url(url_bytes: [*]const u8, url_len: usize) c_int;
extern fn zw_notes_web_save_text_file(
    surface: *NativeSurface,
    content_bytes: [*]const u8,
    content_len: usize,
    suggested_name_bytes: [*]const u8,
    suggested_name_len: usize,
) c_int;

pub fn openExternalUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    return zw_notes_web_open_external_url(url.ptr, url.len) != 0;
}

pub const OutlineHeading = struct {
    level: u8,
    text: []const u8,
    number: []const u8 = "",
    block_index: usize = 0,
    byte_offset: usize = 0,
};

pub const OwnedOutlineHeading = struct {
    level: u8,
    text: []u8,
    number: []u8,
    block_index: usize,
    byte_offset: usize,

    pub fn deinit(self: OwnedOutlineHeading, a: std.mem.Allocator) void {
        a.free(self.text);
        a.free(self.number);
    }
};

pub const InboundEvent = union(enum) {
    ready,
    doc_mutated: struct {
        doc_session_id: u64,
        markdown: []const u8,
        edit_seq: u64,
        insert_byte: ?usize = null,
    },
    ime_state: bool,
    outline_changed: struct {
        doc_session_id: u64,
        headings: []const OutlineHeading,
    },
    find_status: struct {
        count: usize,
        active: usize,
    },
    paste_image: u64,
    request_insert_image: u64,
    open_external_url: []const u8,
    preview_image: struct {
        relative_path: []const u8,
        alt: []const u8,
    },
    active_code_changed: struct {
        active: bool,
        wrap: bool,
        folded: bool,
    },
    request_dismiss,
    open_in_tab,
    toggle_floating_sidebar,
    close_floating_sidebar,
    dirty_state: bool,
    open_find,
    save_now,
    open_notes_settings,
    notes_backup_export,
    notes_backup_import,
    update_notes_pref: struct {
        key: []const u8,
        value: []const u8,
    },
    force_save_external,
    reload_external,
    reveal_external_in_finder,
    import_external_to_library: struct {
        library_id: ?[]const u8 = null,
        note_id: ?[]const u8 = null,
    },
    copy_note_content: struct {
        library_id: []const u8,
        note_id: []const u8,
    },
    copy_note_reference: struct {
        library_id: []const u8,
        note_id: []const u8,
    },
    reveal_local_file: []const u8,
    remove_local_file: []const u8,
    clear_local_files,
    toggle_note_read_only: struct {
        library_id: []const u8,
        note_id: []const u8,
    },
    set_library_ai_permission: struct {
        library_id: []const u8,
        ai_readable: bool,
        ai_writable: bool,
    },
    send_code_to_terminal: []const u8,
    download_code_block: struct {
        code: []const u8,
        suggested_name: []const u8,
    },
    undo_clear_scratchpad,
    request_workspace,
    select_note: struct {
        library_id: []const u8,
        note_id: []const u8,
    },
    title_changed: struct {
        doc_session_id: u64,
        title: []const u8,
    },
    create_library: []const u8,
    rename_library: struct {
        library_id: []const u8,
        name: []const u8,
    },
    delete_library: []const u8,
    create_folder: struct {
        library_id: []const u8,
        parent_id: ?[]const u8 = null,
        name: []const u8,
    },
    rename_folder: struct {
        library_id: []const u8,
        folder_id: []const u8,
        name: []const u8,
    },
    move_folder: struct {
        library_id: []const u8,
        folder_id: []const u8,
        parent_id: ?[]const u8 = null,
    },
    delete_folder: struct {
        library_id: []const u8,
        folder_id: []const u8,
    },
    create_note: struct {
        library_id: []const u8,
        folder_id: ?[]const u8 = null,
        title: []const u8,
    },
    rename_note: struct {
        library_id: []const u8,
        note_id: []const u8,
        title: []const u8,
    },
    move_note: struct {
        library_id: []const u8,
        note_id: []const u8,
        folder_id: ?[]const u8 = null,
    },
    delete_note: struct {
        library_id: []const u8,
        note_id: []const u8,
    },
    toggle_read_only,
    archive_note_version: struct {
        label: []const u8 = "",
    },
    list_note_versions,
    load_note_version: struct {
        version_id: []const u8,
    },
    switch_note_version: struct {
        version_id: []const u8,
    },
    delete_note_version: struct {
        version_id: []const u8,
    },
    export_note: struct {
        format: []const u8,
        library_id: ?[]const u8 = null,
        note_id: ?[]const u8 = null,
    },
    search_notes: []const u8,
    open_search_hit: struct {
        library_id: []const u8,
        note_id: []const u8,
        start_byte: usize = 0,
        end_byte: usize = 0,
        query: []const u8 = "",
    },
    layout_state: struct {
        sidebar_open: bool,
        sidebar_overlay: bool,
        sidebar_width: f32,
    },
};

pub const LoadOptions = struct {
    doc_session_id: u64,
    note_key: []const u8,
    library_id: []const u8,
    revision_token: u64,
    markdown: []const u8,
    read_only: bool,
    mode: []const u8 = "rich",
    heading_numbering: bool = true,
    compact: bool = false,
    title: []const u8 = "",
    created_at: ?i64 = null,
    updated_at: i64 = 0,
    can_lock: bool = false,
    floating: bool = false,
    doc_kind: []const u8 = "note",
    file_path: ?[]const u8 = null,
};

pub const ThemeOptions = struct {
    dark: bool,
    compact: bool,
    surface_style: []const u8 = "modern",
    increase_contrast: bool = false,
    pad_x_px: ?f32 = null,
    bg: ?ui.Color = null,
    sidebar_bg: ?ui.Color = null,
    surface_card: ?ui.Color = null,
    well: ?ui.Color = null,
    hover: ?ui.Color = null,
    selection: ?ui.Color = null,
    l1_bg: ?ui.Color = null,
    l2_bg: ?ui.Color = null,
    l3_bg: ?ui.Color = null,
    glass_rim: ?ui.Color = null,
    shadow: ?ui.Color = null,
    blur_l1_px: f32 = 24,
    blur_l2_px: f32 = 18,
    blur_l3_px: f32 = 16,
    glass_saturate: f32 = 1.35,
    card_radius_px: f32 = 12,
    card_gap_px: f32 = 8,
    ok: ?ui.Color = null,
    accent_icon: ?ui.Color = null,
    pill_track: ?ui.Color = null,
    pill_active: ?ui.Color = null,
    reading_veil: ?ui.Color = null,
    dual_cards: bool = false,
    host_rail: bool = false,
    floating: bool = false,
    sidebar_only: bool = false,
    floating_sidebar_open: bool = false,
    fg: ui.Color,
    fg_muted: ui.Color,
    fg_subtle: ui.Color,
    accent: ui.Color,
    border: ui.Color,
    surface: ui.Color,
    overlay: ui.Color,
    font_sans_buf: [64]u8 = @splat(0),
    font_sans_len: usize = 0,
    font_mono_buf: [64]u8 = @splat(0),
    font_mono_len: usize = 0,
    font_size_px: ?f32 = null,
    line_height: ?f32 = null,
    code_font_size_px: ?f32 = null,
    page_width_mode: ?[]const u8 = null,
    page_width_px: ?u16 = null,
    max_width_css: ?[]const u8 = null,
    heading_numbering: ?bool = null,
    toc_mode: ?[]const u8 = null,
    code_wrap: ?bool = null,

    pub fn setFontSans(self: *ThemeOptions, family: []const u8) void {
        const len = @min(family.len, self.font_sans_buf.len);
        self.font_sans_buf = @splat(0);
        @memcpy(self.font_sans_buf[0..len], family[0..len]);
        self.font_sans_len = len;
    }

    pub fn setFontMono(self: *ThemeOptions, family: []const u8) void {
        const len = @min(family.len, self.font_mono_buf.len);
        self.font_mono_buf = @splat(0);
        @memcpy(self.font_mono_buf[0..len], family[0..len]);
        self.font_mono_len = len;
    }
};

pub const ModeOptions = struct {
    mode: ?[]const u8 = null,
    read_only: ?bool = null,
    heading_numbering: ?bool = null,
    compact: ?bool = null,
};

pub const SyncLayout = struct {
    zenit_window_ptr: *anyopaque,
    slot: ui.ComputedRect,
    clip: ui.ComputedRect,
    occlusions: []const Occlusion = &.{},
    motion: Motion = .{},
    scrim: ui.Color = ui.Color.TRANSPARENT,
    visible: bool,
    input_enabled: bool,
    z_rank: u8 = 0,
    host_key: ?HostKey = null,
    host_key_context: ?*anyopaque = null,
    focus_entered: ?InputCallback = null,
    focus_exited: ?InputCallback = null,
    left_press: ?InputCallback = null,
    input_context: ?*anyopaque = null,
};

pub const EventHandler = *const fn (context: *anyopaque, event: InboundEvent) void;
pub const CustomAssetReader = *const fn (
    context: *anyopaque,
    library_id: []const u8,
    relative_path: []const u8,
    out_bytes: *[]u8,
    out_mime: *[*:0]const u8,
) bool;

pub const Surface = struct {
    allocator: std.mem.Allocator,
    store: ?*Store = null,
    active_library_id: ?model.LibraryId = null,
    local_file_dir: ?[]u8 = null,
    active_library_lock: @import("../../host/unfair_mutex.zig").UnfairMutex = .{},
    custom_asset_reader: ?CustomAssetReader = null,
    custom_asset_context: ?*anyopaque = null,
    native: ?*NativeSurface = null,
    main_thread: std.Thread.Id,
    handler: EventHandler,
    handler_context: *anyopaque,

    pub fn create(
        allocator: std.mem.Allocator,
        store: *Store,
        handler: EventHandler,
        handler_context: *anyopaque,
    ) !*Surface {
        return createInternal(allocator, store, null, null, handler, handler_context);
    }

    pub fn createWithCustomAssets(
        allocator: std.mem.Allocator,
        asset_reader: ?CustomAssetReader,
        asset_context: ?*anyopaque,
        handler: EventHandler,
        handler_context: *anyopaque,
    ) !*Surface {
        return createInternal(allocator, null, asset_reader, asset_context, handler, handler_context);
    }

    fn createInternal(
        allocator: std.mem.Allocator,
        store: ?*Store,
        asset_reader: ?CustomAssetReader,
        asset_context: ?*anyopaque,
        handler: EventHandler,
        handler_context: *anyopaque,
    ) !*Surface {
        const self = try allocator.create(Surface);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .store = store,
            .custom_asset_reader = asset_reader,
            .custom_asset_context = asset_context,
            .main_thread = std.Thread.getCurrentId(),
            .handler = handler,
            .handler_context = handler_context,
        };
        const bundle = NativeBundle{
            .index_html = embedded_index_html.ptr,
            .index_html_len = embedded_index_html.len,
            .editor_css = embedded_editor_css.ptr,
            .editor_css_len = embedded_editor_css.len,
            .editor_js = embedded_editor_js.ptr,
            .editor_js_len = embedded_editor_js.len,
        };
        self.native = zw_notes_web_create(
            &bundle,
            onNativeMessage,
            self,
            onAssetRead,
            onAssetFree,
            self,
        ) orelse return error.NotesWebSurfaceCreationFailed;
        return self;
    }

    pub fn destroy(self: *Surface) void {
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread);
        if (self.native) |native| {
            zw_notes_web_destroy(native);
            self.native = null;
        }
        if (self.local_file_dir) |dir| {
            self.allocator.free(dir);
            self.local_file_dir = null;
        }
        self.allocator.destroy(self);
    }

    pub fn setInspectable(self: *Surface, enabled: bool) void {
        if (self.native) |native| {
            _ = zw_notes_web_set_inspectable(native, @intFromBool(enabled));
        }
    }

    pub fn setBackground(self: *Surface, color: ui.Color) void {
        if (self.native) |native| {
            const inv: f32 = 1.0 / 255.0;
            zw_notes_web_set_background(
                native,
                @as(f32, @floatFromInt(color.r)) * inv,
                @as(f32, @floatFromInt(color.g)) * inv,
                @as(f32, @floatFromInt(color.b)) * inv,
                @as(f32, @floatFromInt(color.a)) * inv,
            );
        }
    }

    pub fn sendRawJson(self: *Surface, json: []const u8) !void {
        try self.postRawJson(json);
    }

    pub fn loadDocument(self: *Surface, opts: LoadOptions) !void {
        const native = self.native orelse return error.NotesWebSurfaceClosed;
        const parsed_lib: ?model.LibraryId = model.LibraryId.parse(opts.library_id) catch null;
        const next_local_dir: ?[]u8 = if (std.mem.eql(u8, opts.doc_kind, "local_file") and opts.file_path != null)
            try self.allocator.dupe(u8, std.fs.path.dirname(opts.file_path.?) orelse "/")
        else
            null;
        self.active_library_lock.lock();
        self.active_library_id = parsed_lib;
        const old_local_dir = self.local_file_dir;
        self.local_file_dir = next_local_dir;
        self.active_library_lock.unlock();
        if (old_local_dir) |dir| self.allocator.free(dir);
        const body_ptr: [*]const u8 = if (opts.markdown.len != 0) opts.markdown.ptr else "";
        if (zw_notes_web_set_document_body(native, body_ptr, opts.markdown.len, opts.revision_token) == 0) {
            return error.NotesWebBodyRejected;
        }
        const json = try encodeLoadDocumentJson(self.allocator, opts);
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn setTheme(self: *Surface, opts: ThemeOptions) !void {
        const json = try encodeThemeJson(self.allocator, opts);
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn setMode(self: *Surface, opts: ModeOptions) !void {
        const json = try encodeModeJson(self.allocator, opts);
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn execCommand(self: *Surface, command: []const u8, arg: ?[]const u8) !void {
        const Payload = struct {
            type: []const u8 = "exec_command",
            command: []const u8,
            arg: ?[]const u8 = null,
        };
        const json = try std.json.Stringify.valueAlloc(self.allocator, Payload{
            .command = command,
            .arg = arg,
        }, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn insertImageAsset(self: *Surface, doc_session_id: u64, alt: []const u8, relative_path: []const u8) !void {
        const Payload = struct {
            type: []const u8 = "insert_image_asset",
            doc_session_id: u64,
            alt: []const u8,
            relative_path: []const u8,
        };
        const json = try std.json.Stringify.valueAlloc(self.allocator, Payload{
            .doc_session_id = doc_session_id,
            .alt = alt,
            .relative_path = relative_path,
        }, .{});
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn find(self: *Surface, query: []const u8, case_sensitive: bool, action: []const u8) !void {
        const Payload = struct {
            type: []const u8 = "find",
            query: []const u8,
            case_sensitive: bool,
            action: []const u8,
        };
        const json = try std.json.Stringify.valueAlloc(self.allocator, Payload{
            .query = query,
            .case_sensitive = case_sensitive,
            .action = action,
        }, .{});
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn jumpToHeading(self: *Surface, block_index: usize, byte_offset: usize) !void {
        const Payload = struct {
            type: []const u8 = "jump_to_heading",
            block_index: usize,
            byte_offset: usize,
        };
        const json = try std.json.Stringify.valueAlloc(self.allocator, Payload{
            .block_index = block_index,
            .byte_offset = byte_offset,
        }, .{});
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn revealRange(self: *Surface, note_key: []const u8, start_byte: usize, end_byte: usize, query: []const u8) !void {
        const Payload = struct {
            type: []const u8 = "reveal_range",
            note_key: []const u8,
            start_byte: usize,
            end_byte: usize,
            query: []const u8,
        };
        const json = try std.json.Stringify.valueAlloc(self.allocator, Payload{
            .note_key = note_key,
            .start_byte = start_byte,
            .end_byte = end_byte,
            .query = query,
        }, .{});
        defer self.allocator.free(json);
        try self.postRawJson(json);
    }

    pub fn sync(self: *Surface, layout: SyncLayout) bool {
        const native = self.native orelse return false;
        const occ_ptr: [*]const Occlusion = if (layout.occlusions.len != 0) layout.occlusions.ptr else &.{};
        zw_notes_web_set_scrim(
            native,
            @as(f32, @floatFromInt(layout.scrim.r)) / 255.0,
            @as(f32, @floatFromInt(layout.scrim.g)) / 255.0,
            @as(f32, @floatFromInt(layout.scrim.b)) / 255.0,
            @as(f32, @floatFromInt(layout.scrim.a)) / 255.0,
        );
        return zw_notes_web_sync(
            native,
            layout.zenit_window_ptr,
            NativeRect.from(layout.slot),
            NativeRect.from(layout.clip),
            occ_ptr,
            layout.occlusions.len,
            layout.motion,
            @intFromBool(layout.visible),
            @intFromBool(layout.input_enabled),
            @as(c_int, layout.z_rank),
            layout.host_key,
            layout.host_key_context,
            layout.focus_entered,
            layout.focus_exited,
            layout.left_press,
            layout.input_context,
        ) != 0;
    }

    pub fn flushSync(self: *Surface, timeout_ms: u32) bool {
        const native = self.native orelse return false;
        return zw_notes_web_flush_sync(native, timeout_ms) != 0;
    }

    pub fn attachToPanel(self: *Surface, parent_nsview: *anyopaque, rect: ui.ComputedRect) bool {
        const native = self.native orelse return false;
        return zw_notes_web_attach_to_panel(native, parent_nsview, NativeRect.from(rect)) != 0;
    }

    pub fn hide(self: *Surface) void {
        if (self.native) |native| zw_notes_web_hide(native);
    }

    pub fn detach(self: *Surface) void {
        if (self.native) |native| zw_notes_web_detach(native);
    }

    pub fn focus(self: *Surface) bool {
        const native = self.native orelse return false;
        return zw_notes_web_focus(native) != 0;
    }

    pub fn releaseFocus(self: *Surface) void {
        if (self.native) |native| zw_notes_web_release_focus(native);
    }

    pub fn hasFocus(self: *const Surface) bool {
        const native = self.native orelse return false;
        return zw_notes_web_has_focus(native) != 0;
    }

    pub fn saveTextFile(self: *Surface, content: []const u8, suggested_name: []const u8) bool {
        const native = self.native orelse return false;
        const content_ptr: [*]const u8 = if (content.len != 0) content.ptr else "";
        const name_ptr: [*]const u8 = if (suggested_name.len != 0) suggested_name.ptr else "code.txt";
        const name_len: usize = if (suggested_name.len != 0) suggested_name.len else "code.txt".len;
        return zw_notes_web_save_text_file(native, content_ptr, content.len, name_ptr, name_len) != 0;
    }

    fn postRawJson(self: *Surface, json: []const u8) !void {
        const native = self.native orelse return error.NotesWebSurfaceClosed;
        if (json.len == 0) return;
        if (zw_notes_web_post_json(native, json.ptr, json.len) == 0) {
            return error.NotesWebPostFailed;
        }
    }

    fn onNativeMessage(
        context: ?*anyopaque,
        json_bytes: [*]const u8,
        json_len: usize,
    ) callconv(.c) void {
        const self: *Surface = @ptrCast(@alignCast(context orelse return));
        if (json_len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const event = parseInboundEvent(arena.allocator(), json_bytes[0..json_len]) catch return;
        self.handler(self.handler_context, event);
    }

    fn onAssetRead(
        context: ?*anyopaque,
        library_id_ptr: [*]const u8,
        library_id_len: usize,
        relative_path_ptr: [*]const u8,
        relative_path_len: usize,
        out_bytes: *[*]u8,
        out_len: *usize,
        out_mime: *[*:0]const u8,
    ) callconv(.c) c_int {
        const self: *Surface = @ptrCast(@alignCast(context orelse return 0));
        if (library_id_len == 0 or relative_path_len == 0) return 0;
        const raw_lib = library_id_ptr[0..library_id_len];
        const rel_path = relative_path_ptr[0..relative_path_len];
        if (self.custom_asset_reader) |reader| {
            var bytes: []u8 = &.{};
            var mime: [*:0]const u8 = "application/octet-stream";
            if (!reader(self.custom_asset_context orelse return 0, raw_lib, rel_path, &bytes, &mime)) return 0;
            if (bytes.len == 0) return 0;
            out_bytes.* = bytes.ptr;
            out_len.* = bytes.len;
            out_mime.* = mime;
            return 1;
        }
        const store = self.store orelse return 0;
        const library_id = model.LibraryId.parse(raw_lib) catch return 0;
        // Restrict asset reads to the library of the currently loaded note.
        var local_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var local_dir_copy: ?[]const u8 = null;
        self.active_library_lock.lock();
        const active_lib = self.active_library_id;
        if (local_files.isLocalLibrary(library_id)) {
            if (self.local_file_dir) |dir| {
                if (dir.len <= local_dir_buf.len) {
                    @memcpy(local_dir_buf[0..dir.len], dir);
                    local_dir_copy = local_dir_buf[0..dir.len];
                }
            }
        }
        self.active_library_lock.unlock();
        if (active_lib == null or !std.meta.eql(active_lib.?, library_id)) return 0;
        if (local_files.isLocalLibrary(library_id)) {
            const dir = local_dir_copy orelse return 0;
            const image = md_file_io.readRelativeImage(store.io, std.heap.c_allocator, dir, rel_path) catch return 0;
            if (image.bytes.len == 0) {
                std.heap.c_allocator.free(image.bytes);
                return 0;
            }
            out_bytes.* = image.bytes.ptr;
            out_len.* = image.bytes.len;
            out_mime.* = image.mime;
            return 1;
        }
        const verified = assets.readVerifiedAsset(
            std.heap.c_allocator,
            store,
            library_id,
            rel_path,
            .{},
        ) catch return 0;
        if (verified.bytes.len == 0) {
            std.heap.c_allocator.free(verified.bytes);
            return 0;
        }
        out_bytes.* = verified.bytes.ptr;
        out_len.* = verified.bytes.len;
        out_mime.* = switch (verified.mime) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            else => "application/octet-stream",
        };
        return 1;
    }

    fn onAssetFree(
        _: ?*anyopaque,
        bytes: [*]u8,
        len: usize,
    ) callconv(.c) void {
        if (len != 0) std.heap.c_allocator.free(bytes[0..len]);
    }
};

pub fn encodeLoadDocumentJson(a: std.mem.Allocator, opts: LoadOptions) ![]u8 {
    const Payload = struct {
        type: []const u8 = "load_document",
        doc_session_id: u64,
        note_key: []const u8,
        library_id: []const u8,
        revision_token: u64,
        inline_markdown: ?[]const u8 = null,
        read_only: bool,
        mode: []const u8,
        heading_numbering: bool,
        compact: bool,
        title: []const u8,
        created_at: ?i64 = null,
        updated_at: i64,
        can_lock: bool,
        floating: bool,
        doc_kind: []const u8,
        file_path: ?[]const u8 = null,
    };
    const inline_md: ?[]const u8 = if (opts.markdown.len <= 131072) opts.markdown else null;
    return std.json.Stringify.valueAlloc(a, Payload{
        .doc_session_id = opts.doc_session_id,
        .note_key = opts.note_key,
        .library_id = opts.library_id,
        .revision_token = opts.revision_token,
        .inline_markdown = inline_md,
        .read_only = opts.read_only,
        .mode = opts.mode,
        .heading_numbering = opts.heading_numbering,
        .compact = opts.compact,
        .title = opts.title,
        .created_at = opts.created_at,
        .updated_at = opts.updated_at,
        .can_lock = opts.can_lock,
        .floating = opts.floating,
        .doc_kind = opts.doc_kind,
        .file_path = opts.file_path,
    }, .{ .emit_null_optional_fields = false });
}

fn cssRgba(buf: *[40]u8, c: ui.Color) []const u8 {
    if (c.a == 0) return "transparent";
    const alpha = @as(f32, @floatFromInt(c.a)) / 255.0;
    return std.fmt.bufPrint(buf, "rgba({d},{d},{d},{d:.3})", .{ c.r, c.g, c.b, alpha }) catch "transparent";
}

fn cssShadow(buf: *[64]u8, offset_y: u32, blur_px: u32, c: ui.Color) []const u8 {
    const alpha = @as(f32, @floatFromInt(c.a)) / 255.0;
    return std.fmt.bufPrint(buf, "0 {d}px {d}px rgba({d},{d},{d},{d:.3})", .{ offset_y, blur_px, c.r, c.g, c.b, alpha }) catch "none";
}

pub fn encodeThemeJson(a: std.mem.Allocator, opts: ThemeOptions) ![]u8 {
    var bg_buf: [40]u8 = undefined;
    var sidebar_buf: [40]u8 = undefined;
    var surface_buf: [40]u8 = undefined;
    var hover_buf: [40]u8 = undefined;
    var well_buf: [40]u8 = undefined;
    var selection_buf: [40]u8 = undefined;
    var l1_buf: [40]u8 = undefined;
    var l2_buf: [40]u8 = undefined;
    var l3_buf: [40]u8 = undefined;
    var fg_buf: [40]u8 = undefined;
    var fg_muted_buf: [40]u8 = undefined;
    var fg_subtle_buf: [40]u8 = undefined;
    var accent_buf: [40]u8 = undefined;
    var accent_soft_buf: [40]u8 = undefined;
    var border_buf: [40]u8 = undefined;
    var border_strong_buf: [40]u8 = undefined;
    var glass_rim_buf: [40]u8 = undefined;
    var blur_l1_buf: [24]u8 = undefined;
    var blur_l2_buf: [24]u8 = undefined;
    var blur_l3_buf: [24]u8 = undefined;
    var sat_buf: [24]u8 = undefined;
    var shadow_l1_buf: [64]u8 = undefined;
    var shadow_l2_buf: [64]u8 = undefined;
    var shadow_l3_buf: [64]u8 = undefined;
    var radius_buf: [24]u8 = undefined;
    var gap_buf: [24]u8 = undefined;
    var ok_buf: [40]u8 = undefined;
    var accent_icon_buf: [40]u8 = undefined;
    var pill_track_buf: [40]u8 = undefined;
    var pill_active_buf: [40]u8 = undefined;
    var reading_veil_buf: [40]u8 = undefined;
    var pad_buf: [24]u8 = undefined;
    var font_sans_css_buf: [220]u8 = undefined;
    var font_mono_css_buf: [220]u8 = undefined;
    var font_size_buf: [24]u8 = undefined;
    var line_height_buf: [24]u8 = undefined;
    var code_font_size_buf: [24]u8 = undefined;
    var max_width_buf: [24]u8 = undefined;

    const accent_soft = opts.accent.withAlpha(if (opts.dark) 56 else 36);
    const sidebar_col = opts.sidebar_bg orelse opts.surface;
    const card_col = opts.surface_card orelse opts.surface;
    const well_col = opts.well orelse opts.surface;
    const hover_col = opts.hover orelse opts.fg.withAlpha(if (opts.dark) 18 else 14);
    const selection_col = opts.selection orelse accent_soft;
    const l1_col = opts.l1_bg orelse opts.overlay;
    const l2_col = opts.l2_bg orelse opts.overlay;
    const l3_col = opts.l3_bg orelse opts.overlay;
    const border_strong_a: u8 = @intCast(@min(@as(u16, 255), (@as(u16, opts.border.a) * 16 + 5) / 10));
    const border_strong_col = opts.border.withAlpha(border_strong_a);
    const rim_col = opts.glass_rim orelse border_strong_col;
    const shadow_col = opts.shadow orelse ui.Color.rgba(0, 0, 0, if (opts.dark) 110 else 42);
    const pad_str: ?[]const u8 = if (opts.pad_x_px) |px| (std.fmt.bufPrint(&pad_buf, "{d:.0}px", .{@max(12.0, px)}) catch null) else null;
    const max_w_str: ?[]const u8 = if (opts.max_width_css) |literal|
        literal
    else if (opts.page_width_mode) |mode| blk: {
        if (std.mem.eql(u8, mode, "narrow")) break :blk "680px";
        if (std.mem.eql(u8, mode, "standard")) break :blk "780px";
        if (std.mem.eql(u8, mode, "wide")) break :blk "1240px";
        if (std.mem.eql(u8, mode, "full")) break :blk "100%";
        if (std.mem.eql(u8, mode, "custom")) {
            const px = std.math.clamp(opts.page_width_px orelse 1120, 600, 1600);
            break :blk std.fmt.bufPrint(&max_width_buf, "{d}px", .{px}) catch "1120px";
        }
        break :blk "1240px";
    } else if (pad_str != null)
        "100%"
    else
        null;
    const font_sans_str: ?[]const u8 = if (opts.font_sans_len > 0) blk: {
        const raw = opts.font_sans_buf[0..opts.font_sans_len];
        if (!isSafeCssFontName(raw)) break :blk null;
        if (std.mem.eql(u8, raw, "system")) break :blk "Inter, -apple-system, BlinkMacSystemFont, \"PingFang SC\", \"SF Pro Text\", \"Helvetica Neue\", sans-serif";
        if (std.mem.eql(u8, raw, "serif")) break :blk "\"New York\", \"Songti SC\", \"STSong\", \"Noto Serif SC\", Georgia, \"Times New Roman\", serif";
        if (std.mem.eql(u8, raw, "mono")) break :blk "\"JetBrains Mono\", \"SF Mono\", \"Fira Code\", ui-monospace, Menlo, Monaco, \"PingFang SC\", monospace";
        break :blk std.fmt.bufPrint(&font_sans_css_buf, "\"{s}\", \"PingFang SC\", -apple-system, BlinkMacSystemFont, \"SF Pro Text\", \"Helvetica Neue\", sans-serif", .{raw}) catch null;
    } else null;
    const font_mono_str: ?[]const u8 = if (opts.font_mono_len > 0) blk: {
        const raw = opts.font_mono_buf[0..opts.font_mono_len];
        if (!isSafeCssFontName(raw)) break :blk null;
        break :blk std.fmt.bufPrint(&font_mono_css_buf, "\"{s}\", \"SF Mono\", \"JetBrains Mono\", \"Fira Code\", ui-monospace, Menlo, Monaco, Consolas, monospace", .{raw}) catch null;
    } else null;
    const font_size_str: ?[]const u8 = if (opts.font_size_px) |px| (std.fmt.bufPrint(&font_size_buf, "{d:.0}px", .{std.math.clamp(px, 12.0, 24.0)}) catch null) else null;
    const line_height_str: ?[]const u8 = if (opts.line_height) |lh| (if (std.math.isFinite(lh)) std.fmt.bufPrint(&line_height_buf, "{d:.2}", .{std.math.clamp(lh, 1.4, 2.2)}) catch null else null) else null;
    const code_font_size_str: ?[]const u8 = if (opts.code_font_size_px) |px| (std.fmt.bufPrint(&code_font_size_buf, "{d:.0}px", .{std.math.clamp(px, 11.0, 20.0)}) catch null) else null;
    const bg_str: []const u8 = if (opts.bg) |bg| cssRgba(&bg_buf, bg) else "transparent";
    const blur_l1_str = std.fmt.bufPrint(&blur_l1_buf, "{d:.0}px", .{@max(0.0, opts.blur_l1_px)}) catch "0px";
    const blur_l2_str = std.fmt.bufPrint(&blur_l2_buf, "{d:.0}px", .{@max(0.0, opts.blur_l2_px)}) catch "0px";
    const blur_l3_str = std.fmt.bufPrint(&blur_l3_buf, "{d:.0}px", .{@max(0.0, opts.blur_l3_px)}) catch "0px";
    const sat_str = std.fmt.bufPrint(&sat_buf, "{d:.2}", .{@max(1.0, opts.glass_saturate)}) catch "1.00";
    const shadow_l1_str = cssShadow(&shadow_l1_buf, 14, 32, shadow_col);
    const shadow_l2_str = cssShadow(&shadow_l2_buf, 8, 24, shadow_col);
    const shadow_l3_str = cssShadow(&shadow_l3_buf, 6, 18, shadow_col);
    const radius_str = std.fmt.bufPrint(&radius_buf, "{d:.0}px", .{@max(0.0, opts.card_radius_px)}) catch "12px";
    const gap_str = std.fmt.bufPrint(&gap_buf, "{d:.0}px", .{@max(0.0, opts.card_gap_px)}) catch "8px";
    const ok_str: ?[]const u8 = if (opts.ok) |c| cssRgba(&ok_buf, c) else null;
    const accent_icon_str: ?[]const u8 = if (opts.accent_icon) |c| cssRgba(&accent_icon_buf, c) else null;
    const pill_track_str: ?[]const u8 = if (opts.pill_track) |c| cssRgba(&pill_track_buf, c) else null;
    const pill_active_str: ?[]const u8 = if (opts.pill_active) |c| cssRgba(&pill_active_buf, c) else null;
    const reading_veil_str: ?[]const u8 = if (opts.reading_veil) |c| cssRgba(&reading_veil_buf, c) else null;
    const l2_css = cssRgba(&l2_buf, l2_col);

    const Vars = struct {
        @"--zw-bg": []const u8,
        @"--zw-sidebar-bg": []const u8,
        @"--zw-surface": []const u8,
        @"--zw-surface-subtle": []const u8,
        @"--zw-surface-code": []const u8,
        @"--zw-surface-elevated": []const u8,
        @"--zw-l1-bg": []const u8,
        @"--zw-l2-bg": []const u8,
        @"--zw-l3-bg": []const u8,
        @"--zw-selection": []const u8,
        @"--zw-fg": []const u8,
        @"--zw-fg-muted": []const u8,
        @"--zw-fg-subtle": []const u8,
        @"--zw-accent": []const u8,
        @"--zw-accent-soft": []const u8,
        @"--zw-border": []const u8,
        @"--zw-border-strong": []const u8,
        @"--zw-glass-rim": []const u8,
        @"--zw-blur-l1": []const u8,
        @"--zw-blur-l2": []const u8,
        @"--zw-blur-l3": []const u8,
        @"--zw-glass-saturate": []const u8,
        @"--zw-shadow-l1": []const u8,
        @"--zw-shadow-l2": []const u8,
        @"--zw-shadow-l3": []const u8,
        @"--zw-shadow": []const u8,
        @"--zw-radius-card": []const u8,
        @"--zw-card-gap": []const u8,
        @"--zw-ok": ?[]const u8 = null,
        @"--zw-accent-icon": ?[]const u8 = null,
        @"--zw-pill-track": ?[]const u8 = null,
        @"--zw-pill-active": ?[]const u8 = null,
        @"--zw-reading-veil": ?[]const u8 = null,
        @"--zw-pad-x": ?[]const u8 = null,
        @"--zw-max-width": ?[]const u8 = null,
        @"--zw-font-sans": ?[]const u8 = null,
        @"--zw-font-mono": ?[]const u8 = null,
        @"--zw-font-size": ?[]const u8 = null,
        @"--zw-line-height": ?[]const u8 = null,
        @"--zw-code-font-size": ?[]const u8 = null,
    };
    const Payload = struct {
        type: []const u8 = "set_theme",
        dark: bool,
        compact: bool,
        surface_style: []const u8,
        increase_contrast: bool,
        dual_cards: bool,
        host_rail: bool,
        floating: bool,
        sidebar_only: bool,
        floating_sidebar_open: bool,
        page_width_mode: ?[]const u8 = null,
        heading_numbering: ?bool = null,
        toc_mode: ?[]const u8 = null,
        code_wrap: ?bool = null,
        vars: Vars,
    };
    return std.json.Stringify.valueAlloc(a, Payload{
        .dark = opts.dark,
        .compact = opts.compact,
        .surface_style = opts.surface_style,
        .increase_contrast = opts.increase_contrast,
        .dual_cards = opts.dual_cards,
        .host_rail = opts.host_rail,
        .floating = opts.floating,
        .sidebar_only = opts.sidebar_only,
        .floating_sidebar_open = opts.floating_sidebar_open,
        .page_width_mode = opts.page_width_mode,
        .heading_numbering = opts.heading_numbering,
        .toc_mode = opts.toc_mode,
        .code_wrap = opts.code_wrap,
        .vars = .{
            .@"--zw-bg" = bg_str,
            .@"--zw-sidebar-bg" = cssRgba(&sidebar_buf, sidebar_col),
            .@"--zw-surface" = cssRgba(&surface_buf, card_col),
            .@"--zw-surface-subtle" = cssRgba(&hover_buf, hover_col),
            .@"--zw-surface-code" = cssRgba(&well_buf, well_col),
            .@"--zw-surface-elevated" = l2_css,
            .@"--zw-l1-bg" = cssRgba(&l1_buf, l1_col),
            .@"--zw-l2-bg" = l2_css,
            .@"--zw-l3-bg" = cssRgba(&l3_buf, l3_col),
            .@"--zw-selection" = cssRgba(&selection_buf, selection_col),
            .@"--zw-fg" = cssRgba(&fg_buf, opts.fg),
            .@"--zw-fg-muted" = cssRgba(&fg_muted_buf, opts.fg_muted),
            .@"--zw-fg-subtle" = cssRgba(&fg_subtle_buf, opts.fg_subtle),
            .@"--zw-accent" = cssRgba(&accent_buf, opts.accent),
            .@"--zw-accent-soft" = cssRgba(&accent_soft_buf, accent_soft),
            .@"--zw-border" = cssRgba(&border_buf, opts.border),
            .@"--zw-border-strong" = cssRgba(&border_strong_buf, border_strong_col),
            .@"--zw-glass-rim" = cssRgba(&glass_rim_buf, rim_col),
            .@"--zw-blur-l1" = blur_l1_str,
            .@"--zw-blur-l2" = blur_l2_str,
            .@"--zw-blur-l3" = blur_l3_str,
            .@"--zw-glass-saturate" = sat_str,
            .@"--zw-shadow-l1" = shadow_l1_str,
            .@"--zw-shadow-l2" = shadow_l2_str,
            .@"--zw-shadow-l3" = shadow_l3_str,
            .@"--zw-shadow" = shadow_l2_str,
            .@"--zw-radius-card" = radius_str,
            .@"--zw-card-gap" = gap_str,
            .@"--zw-ok" = ok_str,
            .@"--zw-accent-icon" = accent_icon_str,
            .@"--zw-pill-track" = pill_track_str,
            .@"--zw-pill-active" = pill_active_str,
            .@"--zw-reading-veil" = reading_veil_str,
            .@"--zw-pad-x" = pad_str,
            .@"--zw-max-width" = max_w_str,
            .@"--zw-font-sans" = font_sans_str,
            .@"--zw-font-mono" = font_mono_str,
            .@"--zw-font-size" = font_size_str,
            .@"--zw-line-height" = line_height_str,
            .@"--zw-code-font-size" = code_font_size_str,
        },
    }, .{ .emit_null_optional_fields = false });
}

fn isSafeCssFontName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
        switch (byte) {
            '"', '\\', ';', '{', '}', '\n', '\r' => return false,
            else => {},
        }
    }
    return true;
}

pub fn encodeModeJson(a: std.mem.Allocator, opts: ModeOptions) ![]u8 {
    const Payload = struct {
        type: []const u8 = "set_mode",
        mode: ?[]const u8 = null,
        read_only: ?bool = null,
        heading_numbering: ?bool = null,
        compact: ?bool = null,
    };
    return std.json.Stringify.valueAlloc(a, Payload{
        .mode = opts.mode,
        .read_only = opts.read_only,
        .heading_numbering = opts.heading_numbering,
        .compact = opts.compact,
    }, .{ .emit_null_optional_fields = false });
}

pub fn parseInboundEvent(arena: std.mem.Allocator, raw_json: []const u8) !InboundEvent {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{});
    if (parsed != .object) return error.InvalidEventPayload;
    const obj = parsed.object;
    const kind_val = obj.get("type") orelse return error.MissingEventType;
    if (kind_val != .string) return error.InvalidEventType;
    const kind = kind_val.string;

    if (std.mem.eql(u8, kind, "ready")) return .ready;
    if (std.mem.eql(u8, kind, "request_dismiss")) return .request_dismiss;
    if (std.mem.eql(u8, kind, "open_in_tab")) return .open_in_tab;
    if (std.mem.eql(u8, kind, "toggle_floating_sidebar")) return .toggle_floating_sidebar;
    if (std.mem.eql(u8, kind, "close_floating_sidebar")) return .close_floating_sidebar;
    if (std.mem.eql(u8, kind, "dirty_state")) {
        const dirty = if (obj.get("dirty")) |v| (v == .bool and v.bool) else false;
        return .{ .dirty_state = dirty };
    }
    if (std.mem.eql(u8, kind, "open_find")) return .open_find;
    if (std.mem.eql(u8, kind, "save_now")) return .save_now;
    if (std.mem.eql(u8, kind, "open_notes_settings")) return .open_notes_settings;
    if (std.mem.eql(u8, kind, "notes_backup_export")) return .notes_backup_export;
    if (std.mem.eql(u8, kind, "notes_backup_import")) return .notes_backup_import;
    if (std.mem.eql(u8, kind, "update_notes_pref")) {
        return .{ .update_notes_pref = .{
            .key = jsonReqString(obj, "key") orelse return error.MissingKey,
            .value = jsonReqString(obj, "value") orelse return error.MissingValue,
        } };
    }
    if (std.mem.eql(u8, kind, "force_save_external")) return .force_save_external;
    if (std.mem.eql(u8, kind, "reload_external")) return .reload_external;
    if (std.mem.eql(u8, kind, "reveal_external_in_finder")) return .reveal_external_in_finder;
    if (std.mem.eql(u8, kind, "import_external_to_library")) {
        return .{ .import_external_to_library = .{
            .library_id = jsonOptString(obj, "library_id"),
            .note_id = jsonOptString(obj, "note_id"),
        } };
    }
    if (std.mem.eql(u8, kind, "copy_note_content")) {
        return .{ .copy_note_content = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
        } };
    }
    if (std.mem.eql(u8, kind, "copy_note_reference")) {
        return .{ .copy_note_reference = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
        } };
    }
    if (std.mem.eql(u8, kind, "reveal_local_file")) {
        return .{ .reveal_local_file = jsonReqString(obj, "note_id") orelse return error.MissingNoteId };
    }
    if (std.mem.eql(u8, kind, "remove_local_file")) {
        return .{ .remove_local_file = jsonReqString(obj, "note_id") orelse return error.MissingNoteId };
    }
    if (std.mem.eql(u8, kind, "clear_local_files")) return .clear_local_files;
    if (std.mem.eql(u8, kind, "toggle_note_read_only")) {
        return .{ .toggle_note_read_only = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
        } };
    }
    if (std.mem.eql(u8, kind, "set_library_ai_permission")) {
        const ai_read = if (obj.get("ai_readable")) |v| (v == .bool and v.bool) else false;
        const ai_write = if (obj.get("ai_writable")) |v| (v == .bool and v.bool) else false;
        return .{ .set_library_ai_permission = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .ai_readable = ai_read or ai_write,
            .ai_writable = ai_write,
        } };
    }
    if (std.mem.eql(u8, kind, "send_code_to_terminal")) {
        return .{ .send_code_to_terminal = jsonReqString(obj, "code") orelse "" };
    }
    if (std.mem.eql(u8, kind, "download_code_block")) {
        return .{ .download_code_block = .{
            .code = jsonReqString(obj, "code") orelse "",
            .suggested_name = jsonOptString(obj, "suggested_name") orelse "code.txt",
        } };
    }
    if (std.mem.eql(u8, kind, "undo_clear_scratchpad")) return .undo_clear_scratchpad;
    if (std.mem.eql(u8, kind, "request_workspace")) return .request_workspace;
    if (std.mem.eql(u8, kind, "toggle_read_only")) return .toggle_read_only;

    if (std.mem.eql(u8, kind, "select_note")) {
        return .{ .select_note = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
        } };
    }
    if (std.mem.eql(u8, kind, "title_changed")) {
        return .{ .title_changed = .{
            .doc_session_id = jsonU64(obj.get("doc_session_id")) orelse 0,
            .title = jsonReqString(obj, "title") orelse return error.MissingTitle,
        } };
    }
    if (std.mem.eql(u8, kind, "create_library")) {
        return .{ .create_library = jsonReqString(obj, "name") orelse return error.MissingName };
    }
    if (std.mem.eql(u8, kind, "rename_library")) {
        return .{ .rename_library = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .name = jsonReqString(obj, "name") orelse return error.MissingName,
        } };
    }
    if (std.mem.eql(u8, kind, "delete_library")) {
        return .{ .delete_library = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId };
    }
    if (std.mem.eql(u8, kind, "create_folder")) {
        return .{ .create_folder = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .parent_id = jsonOptString(obj, "parent_id"),
            .name = jsonReqString(obj, "name") orelse return error.MissingName,
        } };
    }
    if (std.mem.eql(u8, kind, "rename_folder")) {
        return .{ .rename_folder = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .folder_id = jsonReqString(obj, "folder_id") orelse return error.MissingFolderId,
            .name = jsonReqString(obj, "name") orelse return error.MissingName,
        } };
    }
    if (std.mem.eql(u8, kind, "move_folder")) {
        return .{ .move_folder = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .folder_id = jsonReqString(obj, "folder_id") orelse return error.MissingFolderId,
            .parent_id = jsonOptString(obj, "parent_id"),
        } };
    }
    if (std.mem.eql(u8, kind, "delete_folder")) {
        return .{ .delete_folder = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .folder_id = jsonReqString(obj, "folder_id") orelse return error.MissingFolderId,
        } };
    }
    if (std.mem.eql(u8, kind, "create_note")) {
        return .{ .create_note = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .folder_id = jsonOptString(obj, "folder_id"),
            .title = jsonReqString(obj, "title") orelse "无标题笔记",
        } };
    }
    if (std.mem.eql(u8, kind, "rename_note")) {
        return .{ .rename_note = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
            .title = jsonReqString(obj, "title") orelse return error.MissingTitle,
        } };
    }
    if (std.mem.eql(u8, kind, "move_note")) {
        return .{ .move_note = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
            .folder_id = jsonOptString(obj, "folder_id"),
        } };
    }
    if (std.mem.eql(u8, kind, "delete_note")) {
        return .{ .delete_note = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
        } };
    }
    if (std.mem.eql(u8, kind, "archive_note_version")) {
        return .{ .archive_note_version = .{
            .label = jsonOptString(obj, "label") orelse "",
        } };
    }
    if (std.mem.eql(u8, kind, "list_note_versions")) return .list_note_versions;
    if (std.mem.eql(u8, kind, "load_note_version")) {
        return .{ .load_note_version = .{
            .version_id = jsonReqString(obj, "version_id") orelse return error.MissingVersionId,
        } };
    }
    if (std.mem.eql(u8, kind, "switch_note_version")) {
        return .{ .switch_note_version = .{
            .version_id = jsonReqString(obj, "version_id") orelse return error.MissingVersionId,
        } };
    }
    if (std.mem.eql(u8, kind, "delete_note_version")) {
        return .{ .delete_note_version = .{
            .version_id = jsonReqString(obj, "version_id") orelse return error.MissingVersionId,
        } };
    }
    if (std.mem.eql(u8, kind, "export_note")) {
        return .{ .export_note = .{
            .format = jsonReqString(obj, "format") orelse return error.MissingFormat,
            .library_id = jsonOptString(obj, "library_id"),
            .note_id = jsonOptString(obj, "note_id"),
        } };
    }
    if (std.mem.eql(u8, kind, "search_notes")) {
        return .{ .search_notes = jsonReqString(obj, "query") orelse "" };
    }
    if (std.mem.eql(u8, kind, "open_search_hit")) {
        return .{ .open_search_hit = .{
            .library_id = jsonReqString(obj, "library_id") orelse return error.MissingLibraryId,
            .note_id = jsonReqString(obj, "note_id") orelse return error.MissingNoteId,
            .start_byte = @intCast(jsonU64(obj.get("start_byte")) orelse 0),
            .end_byte = @intCast(jsonU64(obj.get("end_byte")) orelse 0),
            .query = jsonOptString(obj, "query") orelse "",
        } };
    }

    if (std.mem.eql(u8, kind, "ime_state")) {
        const composing = if (obj.get("composing")) |v| (v == .bool and v.bool) else false;
        return .{ .ime_state = composing };
    }

    if (std.mem.eql(u8, kind, "doc_mutated")) {
        const md_val = obj.get("markdown") orelse return error.MissingMarkdown;
        if (md_val != .string) return error.InvalidMarkdown;
        return .{ .doc_mutated = .{
            .doc_session_id = jsonU64(obj.get("doc_session_id")) orelse 0,
            .markdown = md_val.string,
            .edit_seq = jsonU64(obj.get("edit_seq")) orelse 0,
            .insert_byte = if (jsonU64(obj.get("insert_byte"))) |v| @as(?usize, @intCast(v)) else null,
        } };
    }

    if (std.mem.eql(u8, kind, "outline_changed")) {
        const session_id = jsonU64(obj.get("doc_session_id")) orelse 0;
        var list: std.ArrayList(OutlineHeading) = .empty;
        if (obj.get("headings")) |arr_val| {
            if (arr_val == .array) {
                for (arr_val.array.items) |item| {
                    if (item != .object) continue;
                    const io = item.object;
                    const text_val = io.get("text") orelse continue;
                    if (text_val != .string) continue;
                    const lvl_u64 = jsonU64(io.get("level")) orelse 1;
                    const num_str = if (io.get("number")) |nv| (if (nv == .string) nv.string else "") else "";
                    try list.append(arena, .{
                        .level = @intCast(std.math.clamp(lvl_u64, 1, 6)),
                        .text = text_val.string,
                        .number = num_str,
                        .block_index = @intCast(jsonU64(io.get("block_index")) orelse 0),
                        .byte_offset = @intCast(jsonU64(io.get("byte_offset")) orelse 0),
                    });
                }
            }
        }
        return .{ .outline_changed = .{
            .doc_session_id = session_id,
            .headings = try list.toOwnedSlice(arena),
        } };
    }

    if (std.mem.eql(u8, kind, "find_status")) {
        return .{ .find_status = .{
            .count = @intCast(jsonU64(obj.get("count")) orelse 0),
            .active = @intCast(jsonU64(obj.get("active")) orelse 0),
        } };
    }

    if (std.mem.eql(u8, kind, "paste_image")) {
        return .{ .paste_image = jsonU64(obj.get("doc_session_id")) orelse 0 };
    }

    if (std.mem.eql(u8, kind, "request_insert_image")) {
        return .{ .request_insert_image = jsonU64(obj.get("doc_session_id")) orelse 0 };
    }

    if (std.mem.eql(u8, kind, "open_external_url")) {
        const u = obj.get("url") orelse return error.MissingUrl;
        if (u != .string) return error.InvalidUrl;
        return .{ .open_external_url = u.string };
    }

    if (std.mem.eql(u8, kind, "preview_image")) {
        const rel = if (obj.get("relative_path")) |rv| (if (rv == .string) rv.string else "") else "";
        const alt = if (obj.get("alt")) |av| (if (av == .string) av.string else "") else "";
        return .{ .preview_image = .{ .relative_path = rel, .alt = alt } };
    }

    if (std.mem.eql(u8, kind, "active_code_changed")) {
        return .{ .active_code_changed = .{
            .active = if (obj.get("active")) |v| (v == .bool and v.bool) else false,
            .wrap = if (obj.get("wrap")) |v| (v == .bool and v.bool) else false,
            .folded = if (obj.get("folded")) |v| (v == .bool and v.bool) else false,
        } };
    }

    if (std.mem.eql(u8, kind, "layout_state")) {
        const open = if (obj.get("sidebar_open")) |v| (v == .bool and v.bool) else true;
        const overlay = if (obj.get("sidebar_overlay")) |v| (v == .bool and v.bool) else false;
        const width: f32 = if (obj.get("sidebar_width")) |v| switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| if (std.math.isFinite(f)) @floatCast(f) else 238,
            else => 238,
        } else 238;
        return .{ .layout_state = .{
            .sidebar_open = open,
            .sidebar_overlay = overlay,
            .sidebar_width = width,
        } };
    }

    return error.UnknownEventType;
}

fn jsonReqString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonOptString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len == 0) null else s,
        else => null,
    };
}

fn jsonU64(val: ?std.json.Value) ?u64 {
    const v = val orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0 and std.math.isFinite(f) and f < 18446744073709551616.0) @intFromFloat(f) else null,
        else => null,
    };
}

test "notes web surface bridge parses structured inbound events and encodes outbound JSON" {
    const a = std.testing.allocator;

    const load_json = try encodeLoadDocumentJson(a, .{
        .doc_session_id = 42,
        .note_key = "lib1:note9",
        .library_id = "lib1",
        .revision_token = 7,
        .markdown = "# 标题\n正文",
        .read_only = false,
        .mode = "rich",
        .heading_numbering = true,
        .compact = false,
    });
    defer a.free(load_json);
    try std.testing.expect(std.mem.indexOf(u8, load_json, "\"type\":\"load_document\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, load_json, "\"doc_session_id\":42") != null);
    try std.testing.expect(std.mem.indexOf(u8, load_json, "\"inline_markdown\":\"# 标题\\n正文\"") != null);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    const ev_mut = try parseInboundEvent(
        arena.allocator(),
        "{\"type\":\"doc_mutated\",\"doc_session_id\":42,\"markdown\":\"# 你好\\n- [x] 完成\",\"edit_seq\":3,\"insert_byte\":8}",
    );
    try std.testing.expectEqual(@as(u64, 42), ev_mut.doc_mutated.doc_session_id);
    try std.testing.expectEqual(@as(u64, 3), ev_mut.doc_mutated.edit_seq);
    try std.testing.expectEqual(@as(?usize, 8), ev_mut.doc_mutated.insert_byte);
    try std.testing.expectEqualStrings("# 你好\n- [x] 完成", ev_mut.doc_mutated.markdown);

    const ev_find = try parseInboundEvent(
        arena.allocator(),
        "{\"type\":\"find_status\",\"count\":5,\"active\":2}",
    );
    try std.testing.expectEqual(@as(usize, 5), ev_find.find_status.count);
    try std.testing.expectEqual(@as(usize, 2), ev_find.find_status.active);

    const ev_outline = try parseInboundEvent(
        arena.allocator(),
        "{\"type\":\"outline_changed\",\"doc_session_id\":42,\"headings\":[{\"level\":1,\"text\":\"架构总览\",\"number\":\"1\",\"block_index\":0,\"byte_offset\":0},{\"level\":2,\"text\":\"核心模块\",\"number\":\"1.1\",\"block_index\":2,\"byte_offset\":24}]}",
    );
    try std.testing.expectEqual(@as(usize, 2), ev_outline.outline_changed.headings.len);
    try std.testing.expectEqual(@as(u8, 2), ev_outline.outline_changed.headings[1].level);
    try std.testing.expectEqualStrings("核心模块", ev_outline.outline_changed.headings[1].text);
    try std.testing.expectEqualStrings("1.1", ev_outline.outline_changed.headings[1].number);

    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"open_find\"}")) == .open_find);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"open_in_tab\"}")) == .open_in_tab);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"toggle_floating_sidebar\"}")) == .toggle_floating_sidebar);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"close_floating_sidebar\"}")) == .close_floating_sidebar);
    try std.testing.expectEqual(true, (try parseInboundEvent(arena.allocator(), "{\"type\":\"dirty_state\",\"dirty\":true}")).dirty_state);
    try std.testing.expectEqual(false, (try parseInboundEvent(arena.allocator(), "{\"type\":\"dirty_state\",\"dirty\":false}")).dirty_state);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"save_now\"}")) == .save_now);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"request_workspace\"}")) == .request_workspace);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"toggle_read_only\"}")) == .toggle_read_only);
    const ev_av = try parseInboundEvent(arena.allocator(), "{\"type\":\"archive_note_version\",\"label\":\"V1 发布\"}");
    try std.testing.expectEqualStrings("V1 发布", ev_av.archive_note_version.label);
    const ev_av_def = try parseInboundEvent(arena.allocator(), "{\"type\":\"archive_note_version\"}");
    try std.testing.expectEqualStrings("", ev_av_def.archive_note_version.label);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"list_note_versions\"}")) == .list_note_versions);
    const ev_lv = try parseInboundEvent(arena.allocator(), "{\"type\":\"load_note_version\",\"version_id\":\"0123456789abcdef0123456789abcdef\"}");
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", ev_lv.load_note_version.version_id);
    const ev_sv = try parseInboundEvent(arena.allocator(), "{\"type\":\"switch_note_version\",\"version_id\":\"fedcba9876543210fedcba9876543210\"}");
    try std.testing.expectEqualStrings("fedcba9876543210fedcba9876543210", ev_sv.switch_note_version.version_id);
    const ev_dv = try parseInboundEvent(arena.allocator(), "{\"type\":\"delete_note_version\",\"version_id\":\"00000000000000000000000000000001\"}");
    try std.testing.expectEqualStrings("00000000000000000000000000000001", ev_dv.delete_note_version.version_id);
    const ev_cf = try parseInboundEvent(arena.allocator(), "{\"type\":\"create_folder\",\"library_id\":\"lib\",\"parent_id\":null,\"name\":\"深层目录\"}");
    try std.testing.expectEqualStrings("lib", ev_cf.create_folder.library_id);
    try std.testing.expectEqual(@as(?[]const u8, null), ev_cf.create_folder.parent_id);
    try std.testing.expectEqualStrings("深层目录", ev_cf.create_folder.name);
    const ev_mn = try parseInboundEvent(arena.allocator(), "{\"type\":\"move_note\",\"library_id\":\"lib\",\"note_id\":\"n1\",\"folder_id\":\"f2\"}");
    try std.testing.expectEqualStrings("f2", ev_mn.move_note.folder_id.?);
    const ev_ex = try parseInboundEvent(arena.allocator(), "{\"type\":\"export_note\",\"format\":\"pdf\",\"library_id\":\"lib\",\"note_id\":\"n1\"}");
    try std.testing.expectEqualStrings("pdf", ev_ex.export_note.format);
    try std.testing.expectEqualStrings("lib", ev_ex.export_note.library_id.?);
    try std.testing.expectEqualStrings("n1", ev_ex.export_note.note_id.?);
    const ev_cc = try parseInboundEvent(arena.allocator(), "{\"type\":\"copy_note_content\",\"library_id\":\"lib\",\"note_id\":\"n1\"}");
    try std.testing.expectEqualStrings("lib", ev_cc.copy_note_content.library_id);
    try std.testing.expectEqualStrings("n1", ev_cc.copy_note_content.note_id);
    const ev_perm = try parseInboundEvent(arena.allocator(), "{\"type\":\"set_library_ai_permission\",\"library_id\":\"lib\",\"ai_readable\":false,\"ai_writable\":true}");
    try std.testing.expectEqual(true, ev_perm.set_library_ai_permission.ai_readable);
    try std.testing.expectEqual(true, ev_perm.set_library_ai_permission.ai_writable);
    const ev_rev = try parseInboundEvent(arena.allocator(), "{\"type\":\"reveal_local_file\",\"note_id\":\"n1\"}");
    try std.testing.expectEqualStrings("n1", ev_rev.reveal_local_file);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"clear_local_files\"}")) == .clear_local_files);
    const ev_ls = try parseInboundEvent(arena.allocator(), "{\"type\":\"layout_state\",\"sidebar_open\":false,\"sidebar_overlay\":true,\"sidebar_width\":244}");
    try std.testing.expectEqual(false, ev_ls.layout_state.sidebar_open);
    try std.testing.expectEqual(true, ev_ls.layout_state.sidebar_overlay);
    try std.testing.expectEqual(@as(f32, 244), ev_ls.layout_state.sidebar_width);

    const ev_dl = try parseInboundEvent(arena.allocator(), "{\"type\":\"download_code_block\",\"code\":\"echo hi\",\"suggested_name\":\"note-bash.txt\"}");
    try std.testing.expectEqualStrings("echo hi", ev_dl.download_code_block.code);
    try std.testing.expectEqualStrings("note-bash.txt", ev_dl.download_code_block.suggested_name);

    const ev_dl_default = try parseInboundEvent(arena.allocator(), "{\"type\":\"download_code_block\",\"code\":\"x=1\"}");
    try std.testing.expectEqualStrings("x=1", ev_dl_default.download_code_block.code);
    try std.testing.expectEqualStrings("code.txt", ev_dl_default.download_code_block.suggested_name);
}

test "notes web surface encodes layered material theme tokens and matte fallback" {
    const a = std.testing.allocator;
    const glass_json = try encodeThemeJson(a, .{
        .dark = true,
        .compact = false,
        .surface_style = "modern",
        .increase_contrast = false,
        .bg = null,
        .sidebar_bg = ui.Color.rgba(40, 44, 52, 48),
        .surface_card = ui.Color.rgba(35, 39, 46, 90),
        .well = ui.Color.rgba(25, 29, 36, 110),
        .hover = ui.Color.rgba(255, 255, 255, 24),
        .selection = ui.Color.rgba(96, 165, 250, 64),
        .l1_bg = ui.Color.rgba(28, 32, 40, 180),
        .l2_bg = ui.Color.rgba(28, 32, 40, 200),
        .l3_bg = ui.Color.rgba(28, 32, 40, 215),
        .glass_rim = ui.Color.rgba(255, 255, 255, 34),
        .shadow = ui.Color.rgba(0, 0, 0, 120),
        .blur_l1_px = 24,
        .blur_l2_px = 18,
        .blur_l3_px = 16,
        .glass_saturate = 1.35,
        .card_radius_px = 12,
        .card_gap_px = 8,
        .ok = ui.Color.rgba(79, 148, 64, 255),
        .accent_icon = ui.Color.rgba(79, 148, 64, 255),
        .pill_track = ui.Color.rgba(58, 76, 53, 18),
        .pill_active = ui.Color.rgba(252, 255, 249, 250),
        .reading_veil = ui.Color.rgba(250, 253, 248, 38),
        .dual_cards = true,
        .host_rail = true,
        .fg = ui.Color.rgba(235, 238, 245, 255),
        .fg_muted = ui.Color.rgba(160, 168, 180, 255),
        .fg_subtle = ui.Color.rgba(110, 118, 130, 255),
        .accent = ui.Color.rgba(96, 165, 250, 255),
        .border = ui.Color.rgba(255, 255, 255, 28),
        .surface = ui.Color.rgba(35, 39, 46, 90),
        .overlay = ui.Color.rgba(28, 32, 40, 200),
    });
    defer a.free(glass_json);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"surface_style\":\"modern\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-bg\":\"transparent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-l1-bg\":\"rgba(28,32,40,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-l2-bg\":\"rgba(28,32,40,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-l3-bg\":\"rgba(28,32,40,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-blur-l1\":\"24px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-blur-l2\":\"18px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-blur-l3\":\"16px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-glass-saturate\":\"1.35\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"dual_cards\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"host_rail\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-card-gap\":\"8px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-ok\":\"rgba(79,148,64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-accent-icon\":\"rgba(79,148,64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-pill-track\":\"rgba(58,76,53,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-pill-active\":\"rgba(252,255,249,") != null);
    try std.testing.expect(std.mem.indexOf(u8, glass_json, "\"--zw-reading-veil\":\"rgba(250,253,248,") != null);

    const matte_json = try encodeThemeJson(a, .{
        .dark = false,
        .compact = false,
        .surface_style = "use_theme",
        .increase_contrast = true,
        .bg = ui.Color.TRANSPARENT,
        .blur_l1_px = 0,
        .blur_l2_px = 0,
        .blur_l3_px = 0,
        .glass_saturate = 1.0,
        .fg = ui.Color.rgba(28, 32, 38, 255),
        .fg_muted = ui.Color.rgba(96, 104, 118, 255),
        .fg_subtle = ui.Color.rgba(140, 148, 160, 255),
        .accent = ui.Color.rgba(37, 99, 235, 255),
        .border = ui.Color.rgba(15, 23, 42, 28),
        .surface = ui.Color.rgba(255, 255, 255, 255),
        .overlay = ui.Color.rgba(255, 255, 255, 255),
    });
    defer a.free(matte_json);
    try std.testing.expect(std.mem.indexOf(u8, matte_json, "\"surface_style\":\"use_theme\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, matte_json, "\"increase_contrast\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, matte_json, "\"--zw-bg\":\"transparent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, matte_json, "\"--zw-blur-l1\":\"0px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, matte_json, "\"--zw-blur-l2\":\"0px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, matte_json, "\"--zw-blur-l3\":\"0px\"") != null);

    var typed: ThemeOptions = .{
        .dark = false,
        .compact = false,
        .font_size_px = 17,
        .line_height = 1.9,
        .code_font_size_px = 14,
        .page_width_mode = "custom",
        .page_width_px = 980,
        .heading_numbering = false,
        .toc_mode = "pinned",
        .code_wrap = true,
        .fg = ui.Color.rgba(28, 32, 38, 255),
        .fg_muted = ui.Color.rgba(96, 104, 118, 255),
        .fg_subtle = ui.Color.rgba(140, 148, 160, 255),
        .accent = ui.Color.rgba(37, 99, 235, 255),
        .border = ui.Color.rgba(15, 23, 42, 28),
        .surface = ui.Color.rgba(255, 255, 255, 255),
        .overlay = ui.Color.rgba(255, 255, 255, 255),
    };
    typed.setFontSans("serif");
    typed.setFontMono("Fira Code");
    const typed_json = try encodeThemeJson(a, typed);
    defer a.free(typed_json);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"--zw-max-width\":\"980px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"--zw-font-size\":\"17px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"--zw-line-height\":\"1.90\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"--zw-code-font-size\":\"14px\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"--zw-font-sans\":\"\\\"New York\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"--zw-font-mono\":\"\\\"Fira Code\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"page_width_mode\":\"custom\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"heading_numbering\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"toc_mode\":\"pinned\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed_json, "\"code_wrap\":true") != null);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"open_notes_settings\"}")) == .open_notes_settings);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"notes_backup_export\"}")) == .notes_backup_export);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"notes_backup_import\"}")) == .notes_backup_import);
    const ev_np = try parseInboundEvent(arena.allocator(), "{\"type\":\"update_notes_pref\",\"key\":\"page_width\",\"value\":\"standard\"}");
    try std.testing.expectEqualStrings("page_width", ev_np.update_notes_pref.key);
    try std.testing.expectEqualStrings("standard", ev_np.update_notes_pref.value);
}
