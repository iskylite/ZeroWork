//! Native tab host for in-place external Markdown editing, reusing the offline
//! Notes WebKit surface with symlink-safe local image serving and AI isolation.
const std = @import("std");
const ui = @import("ui");
const contract = @import("../../host/plugin_ui_contract.zig");
const identity = @import("../../host/identity.zig");
const PluginWindowHost = @import("../../ui/plugin_window_host.zig").Host;
const web_surface = @import("../notes/web_surface.zig");
const web_theme = @import("../notes/web_theme.zig");
const notes_model = @import("../notes/model.zig");
const notes_plugin_mod = @import("../notes/plugin.zig");
const config = @import("config.zig");
const file_io = @import("file_io.zig");

const ExternalPlugin = @import("plugin.zig").Plugin;

const View = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cx: *ui.Cx,
    slot: *ui.Node,
    owner: identity.SessionHandle,
    notes_plugin: *notes_plugin_mod.Plugin,
    reveal_in_finder: ?*const fn ([]const u8) bool,
    file_path: []u8,
    dir_path: []u8,
    title: []u8,
    library_tag: []u8,
    draft: []u8,
    stamp: file_io.FileStamp,
    read_only: bool = false,
    dirty: bool = false,
    conflict: bool = false,
    active: bool = false,
    doc_revision: u64 = 1,
    doc_session_id: u64 = 1,
    preparing_close: bool = false,
    disposed: bool = false,
    web_editor: ?*web_surface.Surface = null,
    web_ready: bool = false,
    web_theme_version: u32 = std.math.maxInt(u32),
    web_notes_prefs_version: u64 = 0,
    web_theme_compact: bool = false,
    sync_timer: ?u64 = null,
    save_feedback: ?ui.Handler(?[]const u8) = null,
    focus_content: ?contract.ContentFocus = null,

    fn deinit(self: *View) void {
        self.disposed = true;
        if (self.sync_timer) |timer| {
            self.cx.clearTimer(timer);
            self.sync_timer = null;
        }
        if (self.web_editor) |web| {
            web.destroy();
            self.web_editor = null;
        }
        self.allocator.free(self.file_path);
        self.allocator.free(self.dir_path);
        self.allocator.free(self.title);
        self.allocator.free(self.library_tag);
        self.allocator.free(self.draft);
        self.allocator.destroy(self);
    }

    fn ensureWebSurface(self: *View) void {
        if (self.web_editor != null) return;
        const win_host = PluginWindowHost.forCx(self.cx) orelse return;
        if (!win_host.native_web_surface) return;
        const web = web_surface.Surface.createWithCustomAssets(
            self.allocator,
            readAsset,
            self,
            onWebEvent,
            self,
        ) catch return;
        self.web_editor = web;
        web.setBackground(ui.Color.TRANSPARENT);
        self.web_theme_version = std.math.maxInt(u32);
    }

    fn readAsset(
        context: *anyopaque,
        library_id: []const u8,
        relative_path: []const u8,
        out_bytes: *[]u8,
        out_mime: *[*:0]const u8,
    ) bool {
        const self: *View = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, library_id, self.library_tag)) return false;
        const image = file_io.readRelativeImage(self.io, std.heap.c_allocator, self.dir_path, relative_path) catch return false;
        out_bytes.* = image.bytes;
        out_mime.* = image.mime;
        return true;
    }

    fn pushDocument(self: *View) void {
        const web = self.web_editor orelse return;
        self.doc_session_id +%= 1;
        if (self.doc_session_id == 0) self.doc_session_id = 1;
        const compact = self.slot.globalRect().w > 0 and self.slot.globalRect().w < 780;
        web.loadDocument(.{
            .doc_session_id = self.doc_session_id,
            .note_key = self.file_path,
            .library_id = self.library_tag,
            .revision_token = self.doc_revision,
            .markdown = self.draft,
            .read_only = self.read_only,
            .mode = "rich",
            .heading_numbering = false,
            .compact = compact,
            .title = self.title,
            .updated_at = std.Io.Clock.real.now(self.io).toMilliseconds(),
            .can_lock = false,
            .floating = false,
            .doc_kind = "external_file",
            .file_path = self.file_path,
        }) catch {};
        self.pushExternalLibraries();
        self.pushSaveStatus(if (self.dirty) "dirty" else "clean");
        if (self.conflict) self.pushConflictBanner("磁盘上的文件已被外部修改");
    }

    fn pushExternalLibraries(self: *View) void {
        const web = self.web_editor orelse return;
        const store = self.notes_plugin.openStore() catch return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const lib_ids = store.listLibraryIds(a, .active) catch return;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("external_libraries") catch return;
        jw.objectField("libraries") catch return;
        jw.beginArray() catch return;
        for (lib_ids) |lid| {
            var parsed = store.loadLibrary(a, lid, .active) catch continue;
            defer parsed.deinit();
            const hex = std.fmt.bytesToHex(parsed.value.id.bytes, .lower);
            jw.beginObject() catch return;
            jw.objectField("id") catch return;
            jw.write(&hex) catch return;
            jw.objectField("name") catch return;
            jw.write(parsed.value.name) catch return;
            jw.endObject() catch return;
        }
        jw.endArray() catch return;
        jw.endObject() catch return;
        web.sendRawJson(out.written()) catch {};
    }

    fn pushToast(self: *View, message: []const u8, is_error: bool) void {
        const web = self.web_editor orelse return;
        const Payload = struct {
            type: []const u8 = "toast",
            message: []const u8,
            is_error: bool,
        };
        const json = std.json.Stringify.valueAlloc(self.allocator, Payload{
            .message = message,
            .is_error = is_error,
        }, .{}) catch return;
        defer self.allocator.free(json);
        web.sendRawJson(json) catch {};
    }

    fn pushSaveStatus(self: *View, status: []const u8) void {
        const web = self.web_editor orelse return;
        const Payload = struct {
            type: []const u8 = "save_status",
            status: []const u8,
        };
        const json = std.json.Stringify.valueAlloc(self.allocator, Payload{ .status = status }, .{}) catch return;
        defer self.allocator.free(json);
        web.sendRawJson(json) catch {};
    }

    fn pushConflictBanner(self: *View, message: []const u8) void {
        const web = self.web_editor orelse return;
        const Payload = struct {
            type: []const u8 = "external_conflict",
            message: []const u8,
        };
        const json = std.json.Stringify.valueAlloc(self.allocator, Payload{ .message = message }, .{}) catch return;
        defer self.allocator.free(json);
        web.sendRawJson(json) catch {};
    }

    fn clearConflictBanner(self: *View) void {
        const web = self.web_editor orelse return;
        web.sendRawJson("{\"type\":\"external_conflict_clear\"}") catch {};
    }

    fn save(self: *View, force: bool) !void {
        if (self.read_only) return error.FileReadOnly;
        self.pushSaveStatus("saving");
        const next_stamp = file_io.saveFileAtomic(
            self.io,
            self.allocator,
            self.file_path,
            self.draft,
            self.stamp,
            force,
        ) catch |err| {
            if (err == error.ExternalConflict) {
                self.conflict = true;
                self.pushConflictBanner("磁盘上的文件已被外部修改，请选择重新加载或覆盖保存");
                self.pushSaveStatus("error");
            } else {
                self.pushSaveStatus("error");
                self.pushToast("保存失败，请检查文件权限或磁盘空间", true);
            }
            return err;
        };
        self.stamp = next_stamp;
        self.dirty = false;
        self.conflict = false;
        self.clearConflictBanner();
        self.pushSaveStatus("clean");
        self.pushToast("已保存", false);
    }

    fn reloadFromDisk(self: *View, notify: bool) void {
        const loaded = file_io.loadFile(self.io, self.allocator, self.file_path) catch {
            if (notify) self.pushToast("重新加载文件失败", true);
            return;
        };
        self.allocator.free(self.draft);
        self.draft = loaded.body;
        self.stamp = loaded.stamp;
        self.read_only = loaded.read_only;
        self.dirty = false;
        self.conflict = false;
        self.doc_revision +%= 1;
        self.clearConflictBanner();
        self.pushDocument();
        if (notify) self.pushToast("已重新加载磁盘版本", false);
    }

    fn checkDiskChange(self: *View) void {
        if (self.web_editor) |web| {
            _ = web.flushSync(150);
            if (self.disposed) return;
        }
        const changed = file_io.checkExternalChange(self.io, self.allocator, self.file_path, self.stamp) catch return;
        if (!changed) return;
        if (!self.dirty) {
            self.reloadFromDisk(false);
            self.pushToast("检测到外部修改，已自动刷新", false);
        } else {
            self.conflict = true;
            self.pushConflictBanner("磁盘上的文件已被外部修改，请选择重新加载或覆盖保存");
        }
    }

    fn importIntoLibrary(self: *View, requested_library_id: ?[]const u8) void {
        if (self.web_editor) |web| {
            _ = web.flushSync(150);
            if (self.disposed) return;
        }
        const notes_store_mod = @import("../notes/store.zig");
        if (self.draft.len > notes_store_mod.max_note_bytes) {
            self.pushToast("收录失败：文档超过笔记库单篇大小上限", true);
            return;
        }
        const store = self.notes_plugin.openStore() catch {
            self.pushToast("无法打开笔记库", true);
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var lib_id: ?notes_model.LibraryId = null;
        if (requested_library_id) |raw| {
            lib_id = notes_model.LibraryId.parse(raw) catch null;
        }
        if (lib_id == null) {
            const ids = store.listLibraryIds(a, .active) catch &.{};
            if (ids.len != 0) {
                lib_id = ids[0];
            } else {
                lib_id = store.createLibrary("外部导入") catch {
                    self.pushToast("创建「外部导入」笔记库失败", true);
                    return;
                };
            }
        }
        const target_lib = lib_id.?;
        const ext = std.fs.path.extension(self.title);
        const raw_title = if (ext.len != 0 and self.title.len > ext.len)
            self.title[0 .. self.title.len - ext.len]
        else
            self.title;
        var title_buf: [notes_model.max_title * 4]u8 = undefined;
        var title_len: usize = 0;
        var title_chars: usize = 0;
        if (std.unicode.Utf8View.init(raw_title)) |uv| {
            var it = uv.iterator();
            while (it.nextCodepointSlice()) |cp| {
                if (title_chars >= notes_model.max_title or title_len + cp.len > title_buf.len) break;
                @memcpy(title_buf[title_len..][0..cp.len], cp);
                title_len += cp.len;
                title_chars += 1;
            }
        } else |_| {}
        const note_title = if (title_len > 0) title_buf[0..title_len] else "外部导入";
        const key = store.createNote(target_lib, null, note_title) catch {
            self.pushToast("收录失败：无法创建笔记", true);
            return;
        };
        _ = store.changeNote(key, 1, .{ .save = .{ .title = note_title, .body_md = self.draft } }) catch {
            self.pushToast("收录失败：无法写入正文", true);
            return;
        };
        self.pushExternalLibraries();
        self.pushToast("已收录到笔记库", false);
    }

    fn onWebEvent(context: *anyopaque, event: web_surface.InboundEvent) void {
        const self: *View = @ptrCast(@alignCast(context));
        if (self.disposed) return;
        switch (event) {
            .ready => {
                self.web_ready = true;
                self.web_theme_version = std.math.maxInt(u32);
                self.web_notes_prefs_version = 0;
                self.syncFrame();
                self.pushDocument();
            },
            .request_workspace => self.pushExternalLibraries(),
            .doc_mutated => |m| {
                if (self.read_only or m.doc_session_id != self.doc_session_id) return;
                const copy = self.allocator.dupe(u8, m.markdown) catch return;
                self.allocator.free(self.draft);
                self.draft = copy;
                self.dirty = true;
                self.pushSaveStatus("dirty");
            },
            .save_now => {
                self.save(false) catch {};
            },
            .force_save_external => {
                self.save(true) catch {};
            },
            .reload_external => self.reloadFromDisk(true),
            .reveal_external_in_finder => {
                if (self.reveal_in_finder) |reveal| _ = reveal(self.file_path);
            },
            .import_external_to_library => |req| self.importIntoLibrary(req.library_id),
            .open_external_url => |url| {
                _ = web_surface.openExternalUrl(url);
            },
            .open_notes_settings => {
                if (PluginWindowHost.forCx(self.cx)) |win_host| win_host.openNotesSettings();
            },
            .update_notes_pref => |pref| {
                const win_host = PluginWindowHost.forCx(self.cx) orelse return;
                const cfg_mod = @import("../../config/config.zig");
                if (std.mem.eql(u8, pref.key, "page_width")) {
                    if (std.meta.stringToEnum(cfg_mod.NotesPageWidth, pref.value)) |w| {
                        win_host.updateNotesPref(.{ .page_width = w });
                    }
                } else if (std.mem.eql(u8, pref.key, "toc_mode")) {
                    if (std.meta.stringToEnum(cfg_mod.NotesTocMode, pref.value)) |m| {
                        win_host.updateNotesPref(.{ .toc_mode = m });
                    }
                }
            },
            .download_code_block => |req| {
                if (self.web_editor) |web| _ = web.saveTextFile(req.code, req.suggested_name);
            },
            else => {},
        }
    }

    fn syncFrame(self: *View) void {
        self.ensureWebSurface();
        const web = self.web_editor orelse return;
        const win_host = PluginWindowHost.forCx(self.cx) orelse {
            web.detach();
            return;
        };
        const compact = self.slot.globalRect().w > 0 and self.slot.globalRect().w < 780;
        const notes_version = @import("../../ui/app_theme.zig").notesPreferencesVersion();
        if (self.web_theme_version != self.cx.theme_version or self.web_notes_prefs_version != notes_version or self.web_theme_compact != compact) {
            web.setBackground(ui.Color.TRANSPARENT);
            web.setTheme(web_theme.build(.{
                .compact = compact,
                .dual_cards = false,
                .host_rail = false,
                .external_file = true,
            })) catch {};
            self.web_theme_version = self.cx.theme_version;
            self.web_notes_prefs_version = notes_version;
            self.web_theme_compact = compact;
        }
        _ = win_host.syncNotesWebSurface(.{
            .owner = self.owner,
            .surface = web,
            .slot = self.slot,
            .visible = self.active,
            .z_rank = 0,
            .focus_entered = onWebFocusEntered,
            .focus_exited = onWebFocusExited,
            .left_press = onWebLeftPress,
            .input_context = self,
        });
    }

    fn onSyncTimer(raw: ?*anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        self.sync_timer = null;
        if (!self.active) return;
        self.syncFrame();
        self.scheduleSync();
    }

    fn scheduleSync(self: *View) void {
        if (!self.active or self.sync_timer != null) return;
        self.sync_timer = self.cx.setTimer(32 * std.time.ns_per_ms, View.onSyncTimer, self) catch null;
    }

    fn onWebFocusEntered(raw: ?*anyopaque) callconv(.c) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        if (self.focus_content) |cb| _ = cb.focus(cb.context, self.owner);
    }

    fn onWebFocusExited(_: ?*anyopaque) callconv(.c) void {}

    fn onWebLeftPress(raw: ?*anyopaque) callconv(.c) void {
        const self: *View = @ptrCast(@alignCast(raw orelse return));
        if (self.focus_content) |cb| _ = cb.focus(cb.context, self.owner);
    }

    fn update(_: *anyopaque, _: contract.ContentUpdate) anyerror!void {}

    fn focusChanged(raw: *anyopaque, focused: bool) void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (focused) {
            self.checkDiskChange();
            if (self.web_editor) |web| _ = web.focus();
        }
    }

    fn presentationChanged(raw: *anyopaque, presentation: contract.ContentPresentation) void {
        const self: *View = @ptrCast(@alignCast(raw));
        const was_active = self.active;
        self.active = presentation == .active;
        if (self.active) {
            if (!was_active) self.checkDiskChange();
            self.syncFrame();
            self.scheduleSync();
        } else {
            if (self.sync_timer) |timer| {
                self.cx.clearTimer(timer);
                self.sync_timer = null;
            }
            if (self.web_editor) |web| {
                _ = web.flushSync(150);
                if (self.disposed) return;
                if (self.web_editor) |live| live.hide();
            }
        }
    }

    fn prepareClose(raw: *anyopaque) anyerror!void {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.disposed or self.preparing_close) return error.Busy;
        self.preparing_close = true;
        defer self.preparing_close = false;
        if (self.web_editor) |web| {
            _ = web.flushSync(150);
            if (self.disposed) return;
        }
        if (self.dirty) {
            if (self.read_only) return error.FileReadOnly;
            try self.save(false);
        }
    }

    fn unmount(raw: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(raw));
        self.deinit();
    }

    fn usesSplitCards(_: *anyopaque) bool {
        return false;
    }

    const vtable: contract.RendererInstance.VTable = .{
        .update = update,
        .focus_changed = focusChanged,
        .unmount = unmount,
        .presentation_changed = presentationChanged,
        .prepare_close = prepareClose,
        .uses_split_cards = usesSplitCards,
    };
};

pub fn mount(plugin: *ExternalPlugin, request: contract.ContentMount) !contract.RendererInstance {
    const a = request.cx.allocator;
    const file_path = try config.decode(a, request.connection.payload);
    errdefer a.free(file_path);
    const dir_path = try a.dupe(u8, std.fs.path.dirname(file_path) orelse "/");
    errdefer a.free(dir_path);
    const title = try a.dupe(u8, std.fs.path.basename(file_path));
    errdefer a.free(title);
    const library_tag = try std.fmt.allocPrint(a, "ext-{d}", .{@backingInt(request.owner.session_id)});
    errdefer a.free(library_tag);
    const loaded = try file_io.loadFile(plugin.io, a, file_path);
    errdefer a.free(loaded.body);

    const view = try a.create(View);
    view.* = .{
        .allocator = a,
        .io = plugin.io,
        .cx = request.cx,
        .slot = request.slot,
        .owner = request.owner,
        .notes_plugin = plugin.notes_plugin,
        .reveal_in_finder = plugin.reveal_in_finder,
        .file_path = file_path,
        .dir_path = dir_path,
        .title = title,
        .library_tag = library_tag,
        .draft = loaded.body,
        .stamp = loaded.stamp,
        .read_only = loaded.read_only,
        .save_feedback = request.save_feedback,
        .focus_content = request.focus_content,
    };
    request.slot.setStyleInline(a, .{
        .width = .fill(),
        .height = .fill(),
    });
    return .{ .context = view, .vtable = &View.vtable };
}
