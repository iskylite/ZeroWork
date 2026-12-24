//! Main-thread Zig adapter for the offline Notes WebKit editor surface.
//! Owns the embedded `zw-note://` frontend bundle, dispatches JSON commands,
//! parses structured inbound events, and serves verified `zw-note-asset://`
//! images directly from `Store` via `assets.readVerifiedAsset`.
const std = @import("std");
const ui = @import("ui");
const web_surface = @import("../../host/web_surface.zig");
const model = @import("model.zig");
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
    host_key: ?HostKey,
    host_key_context: ?*anyopaque,
    focus_entered: ?InputCallback,
    focus_exited: ?InputCallback,
    left_press: ?InputCallback,
    input_context: ?*anyopaque,
) c_int;
extern fn zw_notes_web_detach(surface: *NativeSurface) void;
extern fn zw_notes_web_focus(surface: *NativeSurface) c_int;
extern fn zw_notes_web_release_focus(surface: *NativeSurface) void;
extern fn zw_notes_web_has_focus(surface: *NativeSurface) c_int;
extern fn zw_notes_web_open_external_url(url_bytes: [*]const u8, url_len: usize) c_int;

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
    open_find,
    save_now,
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
};

pub const ThemeOptions = struct {
    dark: bool,
    compact: bool,
    pad_x_px: ?f32 = null,
    fg: ui.Color,
    fg_muted: ui.Color,
    fg_subtle: ui.Color,
    accent: ui.Color,
    border: ui.Color,
    surface: ui.Color,
    overlay: ui.Color,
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
    visible: bool,
    input_enabled: bool,
    host_key: ?HostKey = null,
    host_key_context: ?*anyopaque = null,
    focus_entered: ?InputCallback = null,
    focus_exited: ?InputCallback = null,
    left_press: ?InputCallback = null,
    input_context: ?*anyopaque = null,
};

pub const EventHandler = *const fn (context: *anyopaque, event: InboundEvent) void;

pub const Surface = struct {
    allocator: std.mem.Allocator,
    store: *Store,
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
        const self = try allocator.create(Surface);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .store = store,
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
        self.allocator.destroy(self);
    }

    pub fn setInspectable(self: *Surface, enabled: bool) void {
        if (self.native) |native| {
            _ = zw_notes_web_set_inspectable(native, @intFromBool(enabled));
        }
    }

    pub fn loadDocument(self: *Surface, opts: LoadOptions) !void {
        const native = self.native orelse return error.NotesWebSurfaceClosed;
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

    pub fn revealRange(self: *Surface, start_byte: usize, end_byte: usize, query: []const u8) !void {
        const Payload = struct {
            type: []const u8 = "reveal_range",
            start_byte: usize,
            end_byte: usize,
            query: []const u8,
        };
        const json = try std.json.Stringify.valueAlloc(self.allocator, Payload{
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
            layout.host_key,
            layout.host_key_context,
            layout.focus_entered,
            layout.focus_exited,
            layout.left_press,
            layout.input_context,
        ) != 0;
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
        const library_id = model.LibraryId.parse(raw_lib) catch return 0;
        const verified = assets.readVerifiedAsset(
            std.heap.c_allocator,
            self.store,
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
        read_only: bool,
        mode: []const u8,
        heading_numbering: bool,
        compact: bool,
    };
    return std.json.Stringify.valueAlloc(a, Payload{
        .doc_session_id = opts.doc_session_id,
        .note_key = opts.note_key,
        .library_id = opts.library_id,
        .revision_token = opts.revision_token,
        .read_only = opts.read_only,
        .mode = opts.mode,
        .heading_numbering = opts.heading_numbering,
        .compact = opts.compact,
    }, .{});
}

fn cssRgba(buf: *[32]u8, c: ui.Color) []const u8 {
    const alpha = @as(f32, @floatFromInt(c.a)) / 255.0;
    return std.fmt.bufPrint(buf, "rgba({d},{d},{d},{d:.3})", .{ c.r, c.g, c.b, alpha }) catch "transparent";
}

pub fn encodeThemeJson(a: std.mem.Allocator, opts: ThemeOptions) ![]u8 {
    var fg_buf: [32]u8 = undefined;
    var fg_muted_buf: [32]u8 = undefined;
    var fg_subtle_buf: [32]u8 = undefined;
    var accent_buf: [32]u8 = undefined;
    var accent_soft_buf: [32]u8 = undefined;
    var border_buf: [32]u8 = undefined;
    var surface_buf: [32]u8 = undefined;
    var overlay_buf: [32]u8 = undefined;
    var pad_buf: [24]u8 = undefined;

    const accent_soft = opts.accent.withAlpha(if (opts.dark) 56 else 36);
    const pad_str: ?[]const u8 = if (opts.pad_x_px) |px| (std.fmt.bufPrint(&pad_buf, "{d:.0}px", .{@max(12.0, px)}) catch null) else null;
    const max_w_str: ?[]const u8 = if (pad_str != null) "100%" else null;

    const Vars = struct {
        @"--zw-fg": []const u8,
        @"--zw-fg-muted": []const u8,
        @"--zw-fg-subtle": []const u8,
        @"--zw-accent": []const u8,
        @"--zw-accent-soft": []const u8,
        @"--zw-border": []const u8,
        @"--zw-surface": []const u8,
        @"--zw-surface-elevated": []const u8,
        @"--zw-pad-x": ?[]const u8 = null,
        @"--zw-max-width": ?[]const u8 = null,
    };
    const Payload = struct {
        type: []const u8 = "set_theme",
        dark: bool,
        compact: bool,
        vars: Vars,
    };
    return std.json.Stringify.valueAlloc(a, Payload{
        .dark = opts.dark,
        .compact = opts.compact,
        .vars = .{
            .@"--zw-fg" = cssRgba(&fg_buf, opts.fg),
            .@"--zw-fg-muted" = cssRgba(&fg_muted_buf, opts.fg_muted),
            .@"--zw-fg-subtle" = cssRgba(&fg_subtle_buf, opts.fg_subtle),
            .@"--zw-accent" = cssRgba(&accent_buf, opts.accent),
            .@"--zw-accent-soft" = cssRgba(&accent_soft_buf, accent_soft),
            .@"--zw-border" = cssRgba(&border_buf, opts.border),
            .@"--zw-surface" = cssRgba(&surface_buf, opts.surface),
            .@"--zw-surface-elevated" = cssRgba(&overlay_buf, opts.overlay),
            .@"--zw-pad-x" = pad_str,
            .@"--zw-max-width" = max_w_str,
        },
    }, .{ .emit_null_optional_fields = false });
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
    if (std.mem.eql(u8, kind, "open_find")) return .open_find;
    if (std.mem.eql(u8, kind, "save_now")) return .save_now;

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

    return error.UnknownEventType;
}

fn jsonU64(val: ?std.json.Value) ?u64 {
    const v = val orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0 and std.math.isFinite(f)) @intFromFloat(f) else null,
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

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    const ev_mut = try parseInboundEvent(
        arena.allocator(),
        "{\"type\":\"doc_mutated\",\"doc_session_id\":42,\"markdown\":\"# 你好\\n- [x] 完成\",\"edit_seq\":3}",
    );
    try std.testing.expectEqual(@as(u64, 42), ev_mut.doc_mutated.doc_session_id);
    try std.testing.expectEqual(@as(u64, 3), ev_mut.doc_mutated.edit_seq);
    try std.testing.expectEqualStrings("# 你好\n- [x] 完成", ev_mut.doc_mutated.markdown);

    const ev_outline = try parseInboundEvent(
        arena.allocator(),
        "{\"type\":\"outline_changed\",\"doc_session_id\":42,\"headings\":[{\"level\":1,\"text\":\"架构总览\",\"number\":\"1\",\"block_index\":0,\"byte_offset\":0},{\"level\":2,\"text\":\"核心模块\",\"number\":\"1.1\",\"block_index\":2,\"byte_offset\":24}]}",
    );
    try std.testing.expectEqual(@as(usize, 2), ev_outline.outline_changed.headings.len);
    try std.testing.expectEqual(@as(u8, 2), ev_outline.outline_changed.headings[1].level);
    try std.testing.expectEqualStrings("核心模块", ev_outline.outline_changed.headings[1].text);
    try std.testing.expectEqualStrings("1.1", ev_outline.outline_changed.headings[1].number);

    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"open_find\"}")) == .open_find);
    try std.testing.expect((try parseInboundEvent(arena.allocator(), "{\"type\":\"save_now\"}")) == .save_now);
}
