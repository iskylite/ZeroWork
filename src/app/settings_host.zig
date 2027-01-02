//! Settings panel host extracted from `src/main.zig`.
const std = @import("std");
const ui = @import("ui");
const applog = @import("../platform/applog.zig");
const app_theme = @import("../ui/app_theme.zig");
const ws = @import("../ui/workspace.zig");
const Palette = ws.Palette;
const design = @import("../ui/design.zig");
const shell_styles = @import("../ui/shell_styles.zig");
const hosts_mod = @import("../config/hosts.zig");
const credential_store = @import("../config/credential_store.zig");
const scoped_modal = @import("../ui/scoped_modal.zig");
const wizard_mod = @import("../ui/wizard.zig");
const remote_editor = @import("../plugins/remote/editor_factory.zig");
const ssh_session = @import("../proto/ssh/session.zig");
const TerminalViewNode = @import("../ui/terminal_view.zig").TerminalViewNode;
const SessionRuntime = @import("../host/runtime_service.zig").Runtime;
const RuntimeConfig = @import("../config/runtime_config.zig").RuntimeConfig;
const SettingsController = @import("../config/settings_controller.zig").Controller;
const settings_content_view = @import("../config/settings_content_view.zig");
const MenuState = @import("../ui/context_menu_state.zig").State;
const MenuTrigger = @import("../ui/context_menu_state.zig").Trigger;
const ai_attachments = @import("../ai/local_text_attachments.zig");
const FileSheet = @import("../platform/file_sheet.zig").Sheet;
const application_host_mod = @import("../ui/application_host.zig");
const FloatingSurface = @import("../ui/floating_surface.zig");
const workspace_popup = FloatingSurface.workspace_popup;
const keybindings = @import("../config/keybindings.zig");
const HistoryHost = @import("../ui/history_host.zig").Host;
const NotificationHost = @import("../host/notification_host.zig").Host;
const App = @import("zenit_app").App;

pub fn SettingsModule(comptime Deps: type) type {
    return struct {
pub const SettingsHost = struct {
    pub const SettingsFilePicker = struct {
        sheet: FileSheet,
        request: union(enum) {
            diagnostics: @import("../host/diagnostic_export.zig").Plan,
            directory: struct { draft_id: u64, key: settings_content_view.Key },
            notes_backup_export,
            notes_backup_import,
        },

        fn deinit(self: *SettingsFilePicker) void {
            self.sheet.deinit();
            if (self.request == .diagnostics) self.request.diagnostics.deinit();
        }
    };

    const NotesBackup = @import("../plugins/notes/backup.zig");
    const NotesBackupDialog = @import("../ui/notes_backup_dialog.zig");
    const NotesBackupBubble = @import("../ui/export_bubble.zig");
    const NotesBackupJob = struct {
        const Kind = enum { export_archive, inspect_archive, import_commit };
        kind: Kind,
        allocator: std.mem.Allocator,
        io: std.Io,
        thread: ?std.Thread = null,
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        mutex: std.Io.Mutex = .init,
        phase: [128]u8 = @splat(0),
        phase_len: usize = 0,
        percent: std.atomic.Value(u8) = .init(0),
        archive_path: []u8,
        archive_name: []u8,
        store: *@import("../plugins/notes/store.zig").Store,
        scratchpad: ?*@import("../plugins/notes/scratchpad_store.zig").ScratchpadStore,
        export_opts: NotesBackup.ExportOptions = .{},
        selected_libs: []@import("../plugins/notes/model.zig").LibraryId = &.{},
        preview_in: ?*NotesBackup.ImportPreview = null,
        strategy: NotesBackup.ConflictStrategy = .smart_merge,
        export_res: ?NotesBackup.ExportResult = null,
        preview_out: ?NotesBackup.ImportPreview = null,
        import_res: ?NotesBackup.ImportResult = null,
        err: ?anyerror = null,

        fn report(raw: *anyopaque, text: []const u8, _: usize, _: usize, pct: u8) void {
            const self: *NotesBackupJob = @ptrCast(@alignCast(raw));
            self.percent.store(@min(pct, 100), .release);
            if (self.mutex.tryLock()) {
                defer self.mutex.unlock(self.io);
                const n = @min(text.len, self.phase.len);
                @memcpy(self.phase[0..n], text[0..n]);
                self.phase_len = n;
            }
        }

        fn run(self: *NotesBackupJob) void {
            const prog = NotesBackup.Progress{ .context = @ptrCast(self), .report = report };
            switch (self.kind) {
                .export_archive => {
                    self.export_res = NotesBackup.exportArchive(self.allocator, self.store, self.scratchpad, self.archive_path, self.export_opts, prog, &self.cancel) catch |e| {
                        self.err = e;
                        self.done.store(true, .release);
                        return;
                    };
                },
                .inspect_archive => {
                    self.preview_out = NotesBackup.inspectArchive(self.allocator, self.store, self.scratchpad, self.archive_path, prog, &self.cancel) catch |e| {
                        self.err = e;
                        self.done.store(true, .release);
                        return;
                    };
                },
                .import_commit => {
                    self.import_res = NotesBackup.commitImport(self.allocator, self.store, self.scratchpad, self.preview_in.?, self.strategy, prog, &self.cancel) catch |e| {
                        self.err = e;
                        self.done.store(true, .release);
                        return;
                    };
                },
            }
            self.done.store(true, .release);
        }

        fn deinit(self: *NotesBackupJob) void {
            self.cancel.store(true, .release);
            if (self.thread) |t| t.join();
            if (self.preview_out) |*p| p.deinit(self.store);
            if (self.selected_libs.len > 0) self.allocator.free(self.selected_libs);
            self.allocator.free(self.archive_name);
            self.allocator.free(self.archive_path);
            self.allocator.destroy(self);
        }
    };

    const RecordCleanup = @import("../host/record_cleanup.zig");

    const RecordCleanupView = @import("../ui/record_cleanup_view.zig");
    const DataCleanupView = @import("../ui/application_data_cleanup_view.zig");
    pub const CleanupOrigin = struct { draft_id: u64, page: usize, scroll: f32, focus: ?ui.hit.NodeHandle };
    const ThemeRegistry = @import("../config/theme_registry.zig").Registry;
    const AppearanceWorker = @import("../config/appearance_ui_worker.zig").Worker;
    const AppearanceContext = @import("../config/appearance_ui_context.zig").Context;
    const AppearanceCommand = @import("../config/appearance_ui_context.zig").Command;
    const FontResolved = @import("../config/appearance_font.zig").Resolved;
    const AppearanceApply = @import("../config/appearance_apply.zig");
    const BackgroundTexture = @import("../ui/background_texture.zig").Texture;
    const DecisionKind = enum { close, reset, credential_local, credential_keychain };
    file_picker: ?SettingsFilePicker = null,
    notification_window: ?@import("../host/notification_host.zig").WindowId = null,
    application_host: ?*application_host_mod.ApplicationHost = null,
    recorded_keys: @import("../config/keybindings.zig").Map = .{},
    recording: bool = false,
    keybinding_recorder: ?*@import("../config/keybinding_picker.zig").Recorder = null,
    allocator: std.mem.Allocator,
    cx: *ui.Cx,
    scope: *ui.Scope,
    controller: SettingsController,
    extensions_view: ?*@import("../config/ai_extensions_settings.zig").View = null,
    runtime: *RuntimeConfig,
    io: std.Io,
    panel: *ui.Node,
    status: *ui.Node,
    /// Left navigation list (rebuilt on page switch for the highlight).
    nav_list: *ui.Node = undefined,
    navigation: ?*ui.Node = null,
    header_title: ?*ui.Node = null,
    header_icon: ?*ui.Node = null,
    header_accessory: ?*ui.Node = null,
    logo_textures: [3]?u32 = .{ null, null, null },
    /// Right content column (rebuilt on page switch / save / discard).
    content: *ui.Node = undefined,
    open: bool = false,
    reveal: @import("../ui/layout_motion.zig").Reveal = .{ .enter_ms = 220, .exit_ms = 170, .easing = .cubic_out },
    content_scope: ?*ui.Scope = null,
    nav_scope: ?*ui.Scope = null,
    picker_nodes: std.ArrayList(*ui.Node) = .empty,
    card: ?*ui.Node = null,
    search_input: ?ui.widgets.input.InputResult = null,
    navigation_history: @import("../config/settings_navigation.zig").History = .{},
    back_disabled: ?*ui.Signal(bool) = null,
    forward_disabled: ?*ui.Signal(bool) = null,
    picker: ?*ui.Node = null,
    providers: ?*@import("../config/ai_provider_settings.zig").ProviderView = null,
    pending_ai_problem: ?@import("../config/settings_ai_draft.zig").Address = null,
    pending_rebuild: bool = false,
    workspace: ?*ws.Workspace = null,
    ai_host: ?*Deps.AiHost = null,
    mounted_page: ?settings_content_view.Mounted = null,
    mounted_page_index: usize = 0,
    mounted_filtered: bool = false,
    mounted_theme_library_open: bool = false,
    mounted_plugin_preview: ?@import("../config/plugin_page.zig").PreviewKind = null,
    search_scroll_offsets: [settings_pages_mod.pages.len]f32 = @splat(0),
    plugin_preview_scroll_offsets: [2][7]f32 = @splat(@splat(0)),
    focus_return: ?*ui.Node = null,
    decision_open: ?*ui.Signal(bool) = null,
    decision_title: ?*ui.Signal([]const u8) = null,
    decision_message: ?*ui.Signal([]const u8) = null,
    decision_dialog: ?*ui.Node = null,
    decision_icon: ?*ui.Node = null,
    decision_title_node: ?*ui.Node = null,
    decision_message_node: ?*ui.Node = null,
    decision_notice: ?*ui.Node = null,
    native_close_waiter: ?*bool = null,
    decision_kind: DecisionKind = .close,
    restore_scroll: bool = false,
    decision_cancel: ?*ui.Node = null,
    decision_cancel_label: ?*ui.Signal([]const u8) = null,
    decision_save: ?*ui.Node = null,
    decision_discard: ?*ui.Node = null,
    decision_reset: ?*ui.Node = null,
    decision_reset_label: ?*ui.Signal([]const u8) = null,
    record_cleanup: ?RecordCleanup.Controller = null,
    record_cleanup_dir: ?std.Io.Dir = null,
    record_cleanup_view: ?*RecordCleanupView.View = null,
    record_cleanup_material: ?*@import("../ui/background_layers.zig").View = null,
    record_cleanup_origin: ?CleanupOrigin = null,
    data_cleanup_view: ?*DataCleanupView.View = null,
    data_cleanup_origin: ?CleanupOrigin = null,
    notes_backup_dialog: ?*NotesBackupDialog.View = null,
    notes_backup_bubble: ?*NotesBackupBubble.View = null,
    notes_backup_preview: ?NotesBackup.ImportPreview = null,
    notes_backup_job: ?*NotesBackupJob = null,
    notes_backup_export_opts: NotesBackup.ExportOptions = .{},
    notes_backup_selected_libs: std.ArrayList(@import("../plugins/notes/model.zig").LibraryId) = .empty,
    notes_backup_last_path: ?[]u8 = null,
    registry: ThemeRegistry = undefined,
    appearance_state: AppearanceApply.State = undefined,
    appearance_context: AppearanceContext = undefined,
    resource_worker: ?AppearanceWorker = null,
    resource_dir: ?std.Io.Dir = null,
    appearance_initialized: bool = false,
    font_result: ?FontResolved = null,
    font_problem: ?anyerror = null,
    installation: ?@import("../config/theme_registry.zig").Installation = null,
    pending_save: ?bool = null,
    pending_discard_close: bool = false,
    loading_saved_background: bool = false,
    background_rotation: @import("../config/background_rotation.zig").Rotation = .{},
    app_runtime: ?*App = null,
    draft_texture: ?BackgroundTexture = null,
    pending_texture: ?BackgroundTexture = null,
    committed_texture: ?BackgroundTexture = null,
    retiring_texture: ?BackgroundTexture = null,
    preview_scope: ?*ui.Scope = null,
    preview_root: ?*ui.Node = null,
    preview_actions: ?settings_content_view.MaterialPreview = null,
    preview_viewport: ?*ui.Node = null,
    /// Renderer publication is installed by the application host. It shares
    /// this State/Registry with the instantaneous status theme transaction.
    on_appearance_publish: ?*const fn (*SettingsHost) void = null,
    on_material_preview: ?*const fn (*SettingsHost, bool) void = null,
    system_integration_feedback: [256]u8 = @splat(0),
    system_integration_feedback_len: usize = 0,

    const settings_pages_mod = @import("../config/settings_pages.zig");
    const settings_values_mod = @import("../config/settings_values.zig");

    pub fn initAppearance(self: *SettingsHost) !void {
        self.registry = try ThemeRegistry.init(self.allocator);
        errdefer self.registry.deinit();
        const directory = try std.Io.Dir.cwd().openDir(self.io, self.dataDirectory(), .{});
        errdefer directory.close(self.io);
        self.resource_worker = try AppearanceWorker.init(self.allocator, self.io, directory, "themes/favorites.json");
        errdefer self.resource_worker.?.deinit();
        self.resource_dir = directory;
        self.appearance_state = .{ .allocator = self.allocator };
        self.appearance_context = .{ .registry = &self.registry, .runtime = self.runtime, .context = self, .request = appearanceCommand, .busy = appearanceBusy, .font_status = fontStatus, .mount_image = mountAppearanceImage, .mount_material_preview = mountAppearanceMaterial };
        self.resource_worker.?.background_preflight = .{ .context = self, .prepare = prepareDraftTexture, .complete = completeDraftTexture };
        try self.resource_worker.?.loadLibrary(&self.registry);
        self.appearance_initialized = true;
        self.persistBackgroundProgress();
    }

    /// Includes the shared registry lease and deferred Save/Discard. Native
    /// close waits on this same gate instead of invalidating a worker's owner.
    pub fn busy(self: *const SettingsHost) bool {
        return self.controller.state() == .saving or self.pending_save != null or self.pending_discard_close or if (self.resource_worker) |*worker| worker.busy() else false;
    }
    pub fn appearanceBusy(raw: *anyopaque) bool {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        return self.busy();
    }
    pub fn fontStatus(raw: *anyopaque) @import("../config/appearance_ui_context.zig").FontStatus {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        return .{ .family_id = if (self.font_result) |font| font.family_id else 0, .actual_family = if (self.font_result) |font| font.actual_family else "", .cell_width = if (self.font_result) |font| font.cell_width else 0, .ascent = if (self.font_result) |font| font.ascent else 0, .descent = if (self.font_result) |font| font.descent else 0, .fallback = if (self.font_result) |font| font.fallback_reason != null else false, .problem = if (self.font_problem) |problem| @import("../config/appearance_font.zig").problemMessage(problem) else null };
    }
    pub fn validateFont(self: *SettingsHost) void {
        const registry = Deps.processState().font_registry orelse {
            self.font_problem = error.FontUnavailable;
            return;
        };
        const setting = self.controller.model.value.ui;
        if (self.font_problem == null) if (self.font_result) |font| {
            if (std.mem.eql(u8, font.requested_family, setting.font_family) and font.requested_size == @as(f32, @floatFromInt(setting.font_size)) and font.requested_weight == @import("../config/font_weight.zig").parse(setting.font_weight)) return;
        };
        const resolved = @import("../config/appearance_font.zig").resolve(self.allocator, registry, .{ .family = setting.font_family, .size = @floatFromInt(setting.font_size), .weight = setting.font_weight }) catch |err| {
            self.font_problem = err;
            if (self.mounted_page) |page| page.refreshFooter();
            return;
        };
        if (self.font_result) |*previous| previous.deinit(self.allocator);
        self.font_result = resolved;
        self.font_problem = null;
        if (self.mounted_page) |page| page.refreshFooter();
    }
    pub fn appearanceCommand(raw: *anyopaque, command: AppearanceCommand) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const worker = if (self.resource_worker) |*value| value else return;
        const dispatched = @import("../config/appearance_ui_picker.zig").dispatch(self.cx, worker, &self.controller, &self.registry, self.runtime.value.ui.theme, command) catch |err| {
            self.controller.theme_library.problem = err;
            self.refresh(@errorName(err));
            self.pending_rebuild = true;
            return;
        };
        if (dispatched) {
            // An explicit re-selection of the saved source refreshes its
            // resources even when the configuration identity is unchanged.
            self.appearance_context.selected_image_path = worker.selectedPath();
            self.pending_rebuild = true;
        } else switch (command) {
            .validate_font => self.validateFont(),
            .draft_values_changed => {
                self.validateFont();
                self.loadCurrentBackground();
                if (self.controller.model.value.ui.materials.background.path.len == 0) {
                    worker.clearSelectedPath();
                    self.appearance_context.selected_image_path = "";
                }
                if (self.on_material_preview) |update| update(self, self.appearance_context.preview_active);
                // TextInput and IME remain mounted during ordinary edits.
                if (self.mounted_page) |page| page.refreshFooter();
            },
            .preview_material => |active| self.setMaterialPreview(active),
            .restore_materials => {
                if (self.busy()) return;
                self.controller.restoreMaterials(self.runtime) catch |err| {
                    self.refresh(@errorName(err));
                    return;
                };
                if (self.draft_texture) |*texture| texture.deinit();
                self.draft_texture = null;
                worker.clearSelectedPath();
                self.appearance_context.selected_image_path = "";
                self.loadCurrentBackground();
                self.pending_rebuild = true;
                if (self.on_material_preview) |update| update(self, self.appearance_context.preview_active);
            },
            else => {},
        }
        self.cx.requestRedraw();
    }
    pub fn loadCurrentBackground(self: *SettingsHost) void {
        const worker = if (self.resource_worker) |*value| value else return;
        const selected = self.controller.model.value.ui.materials.background;
        if (!selected.enabled or selected.path.len == 0 or worker.busy()) return;
        if (self.controller.background.canSave(selected)) return;
        // Opening/reverting settings must preserve the live directory cursor.
        // The committed pixels and playlist are already validated and uploaded.
        if (self.appearance_state.asset) |*current| if (current.matches(selected)) {
            var copy = current.clone(self.allocator) catch |err| {
                self.refresh(@errorName(err));
                return;
            };
            const request = self.controller.background.select(selected.path) catch |err| {
                copy.deinit(self.allocator);
                self.refresh(@errorName(err));
                return;
            };
            copy.draft_id = request.draft_id;
            copy.asset_revision = request.asset_revision;
            _ = self.controller.completeBackground(&copy) catch |err| {
                self.refresh(@errorName(err));
                return;
            };
            return;
        };
        var request = self.controller.requestBackground(selected.path) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        self.loading_saved_background = selected.source == self.runtime.value.ui.materials.background.source and std.mem.eql(u8, selected.path, self.runtime.value.ui.materials.background.path);
        request.request.resume_progress = self.loading_saved_background;
        worker.startBackground(&request) catch |err| {
            self.loading_saved_background = false;
            _ = self.controller.failBackground(request.request, err);
            request.deinit();
            self.refresh(@errorName(err));
        };
    }
    /// Called by the application's safe hook even while the settings panel is
    /// hidden. It never destroys a node from inside its own input callback.
    pub fn poll(self: *SettingsHost) bool {
        self.pollFilePicker() catch |err| self.refresh(@errorName(err));
        self.pollNotesBackupJob();
        self.pollBackgroundRotation();
        self.pollRecordCleanup();
        if (self.data_cleanup_view) |view| if (view.open.get() and view.mode == .confirm) view.setBlocked(self.dataCleanupBlocked()) catch {};
        const worker = if (self.resource_worker) |*value| value else return false;
        if (!worker.busy()) return false;
        const result = worker.poll(&self.controller, &self.registry, self.runtime.value.ui.theme);
        if (result.selected_background) self.loading_saved_background = std.mem.eql(u8, worker.selectedPath(), self.runtime.value.ui.materials.background.path);
        self.appearance_context.selected_image_path = worker.selectedPath();
        if (result.pending) {
            if (worker.picker != null) self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms) else self.cx.requestRedraw();
            return false;
        }
        if (result.problem) |problem| {
            self.controller.theme_library.problem = if (result.kind == .background) self.controller.theme_library.problem else problem;
            self.refresh(@errorName(problem));
        }
        if (result.kind == .load_library) {
            self.validateFont();
            if (self.registry.get(self.runtime.value.ui.theme)) |current| {
                app_theme.selectTokens(current.ui_tokens);
                self.cx.setTheme(app_theme.widgetTheme(app_theme.currentName()));
            }
            self.loadCurrentBackground();
            if (self.on_appearance_publish) |publish| publish(self);
        }
        if (result.kind == .background and self.loading_saved_background) {
            self.loading_saved_background = false;
            if (result.problem == null and result.changed) if (self.controller.background.last_good) |good| {
                if (good.matches(self.runtime.value.ui.materials.background)) {
                    self.runtime.confirmLoadedBackground(&good) catch |err| {
                        self.refresh(@errorName(err));
                        return true;
                    };
                    const saved_asset = self.copyAsset(good) catch |err| {
                        self.refresh(@errorName(err));
                        self.pending_rebuild = true;
                        return true;
                    };
                    if (self.appearance_state.asset) |*old| old.deinit(self.allocator);
                    self.appearance_state.asset = saved_asset;
                    self.updateBackgroundIdentity();
                    self.replaceCommittedTexture(self.draft_texture);
                    self.draft_texture = null;
                    self.background_rotation.deadline_ms = null;
                    if (self.on_appearance_publish) |publish| publish(self);
                }
            };
        }
        if (result.kind == .installation) self.installation = worker.takeInstallation();
        if (result.kind == .abort_installation) {
            if (worker.takeInstallation()) |receipt| {
                self.installation = receipt;
                self.pending_discard_close = false;
            } else if (self.pending_discard_close) {
                self.pending_discard_close = false;
                self.discardAndClose();
            }
        }
        if (self.pending_save) |close_after_save| {
            self.pending_save = null;
            if (result.problem == null) self.saveWithClose(close_after_save);
        }
        if (result.changed or result.problem != null) {
            self.pending_rebuild = true;
            if (self.on_material_preview) |update| update(self, self.appearance_context.preview_active);
        }
        if (self.mounted_page) |page| page.refreshFooter();
        self.cx.requestRedraw();
        return result.changed;
    }
    pub fn persistBackgroundProgress(self: *SettingsHost) void {
        const directory = self.resource_dir orelse return;
        const progress = @import("../config/background_progress.zig");
        const background = self.runtime.value.ui.materials.background;
        if (background.source != .directory or background.path.len == 0) {
            directory.deleteFile(self.io, progress.filename) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.log.warn("Cannot clear background progress: {s}", .{@errorName(err)}),
            };
            return;
        }
        const current = if (self.appearance_state.asset) |*value| value else return;
        if (!current.matches(background)) return;
        const list = if (current.playlist) |*value| value else return;
        list.changeOrder(background.order == .random);
        progress.save(self.io, directory, self.allocator, current.path, list) catch |err| {
            std.log.warn("Cannot save background progress: {s}", .{@errorName(err)});
        };
    }
    pub fn updateBackgroundIdentity(self: *SettingsHost) void {
        // Only committed background changes reach here. Appearance rendering
        // reads the published path without saving the playlist again.
        self.persistBackgroundProgress();
        self.appearance_context.runtime_image_path = if (self.appearance_state.asset) |*current| current.selectedPath() else "";
    }
    pub fn pollBackgroundRotation(self: *SettingsHost) void {
        const background = self.runtime.value.ui.materials.background;
        const now: u64 = @intCast(std.Io.Clock.real.now(self.io).toMilliseconds());
        const key = @import("../config/background_rotation.zig").Rotation.identity(background, self.runtime.value.config_revision);
        const active = background.enabled and background.source == .directory and if (self.appearance_state.asset) |*current| current.matches(background) and if (current.playlist) |list| list.paths.items.len > 1 else false else false;
        const rotation = &self.background_rotation;
        rotation.sync(key, now, background.interval_minutes, active);
        // Keep draft previews stable; a completed job can wait without touching
        // either draft resources or the settings transaction's textures.
        if (!self.busy() and !self.appearance_context.preview_active) {
            if (rotation.take()) |job| {
                defer job.destroy();
                if (job.key == key and active) {
                    if (job.result) |*prepared| {
                        const texture = @import("../ui/background_texture.zig").upload(self.app_runtime orelse return, prepared) catch |err| {
                            rotation.reset(now, background.interval_minutes);
                            self.refresh(@errorName(err));
                            return;
                        };
                        if (self.appearance_state.asset) |*old| old.deinit(self.allocator);
                        self.appearance_state.asset = prepared.*;
                        job.result = null;
                        self.replaceCommittedTexture(texture);
                        self.appearance_state.material_revision +%= 1;
                        self.updateBackgroundIdentity();
                        if (self.open) self.pending_rebuild = true;
                        if (self.on_appearance_publish) |publish| publish(self);
                        self.cx.requestRedraw();
                    } else if (job.problem) |problem| self.refresh(@errorName(problem));
                    rotation.reset(now, background.interval_minutes);
                }
            }
            if (active and rotation.due(now)) {
                rotation.start(self.allocator, self.io, self.resource_dir.?, &self.appearance_state.asset.?, background.order == .random) catch |err| {
                    rotation.reset(now, background.interval_minutes);
                    self.refresh(@errorName(err));
                };
            }
        }
        if (rotation.job != null and !rotation.ready()) {
            self.cx.scheduleRedrawAfterNs(33 * std.time.ns_per_ms);
        } else if (active and !rotation.due(now)) {
            const delay = rotation.deadline_ms.? -| now;
            self.cx.scheduleRedrawAfterNs(@max(1, delay) * std.time.ns_per_ms);
        }
    }
    pub fn prepareDraftTexture(raw: *anyopaque, prepared: *const @import("../config/background_asset.zig").Prepared) !void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const app = self.app_runtime orelse return error.RendererNotReady;
        if (self.pending_texture) |*old| old.deinit();
        self.pending_texture = null;
        self.pending_texture = try @import("../ui/background_texture.zig").upload(app, prepared);
    }
    pub fn completeDraftTexture(raw: *anyopaque, accepted: bool) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (accepted) {
            if (self.draft_texture) |*old| old.deinit();
            self.draft_texture = self.pending_texture;
        } else if (self.pending_texture) |*failed| failed.deinit();
        self.pending_texture = null;
    }
    pub fn mountAppearanceImage(raw: *anyopaque, cx: *ui.Cx, _: *ui.Scope, width: f32, height: f32) !*ui.Node {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const draft = self.controller.background.last_good;
        const saved = self.appearance_state.asset;
        const use_saved = !self.appearance_context.preview_active and draft != null and saved != null and draft.?.asset_revision == saved.?.asset_revision and draft.?.matches(self.runtime.value.ui.materials.background);
        const texture = (if (use_saved) self.committed_texture else self.draft_texture orelse self.committed_texture) orelse return ui.iconTint(cx, ui.icons.image, app_theme.current().fg_3, .{ .width = .{ .px = width }, .height = .{ .px = height } });
        const frame = try ui.box(cx, .{ .width = .{ .px = width }, .height = .{ .px = height }, .overflow = .hidden, .overflow_hidden = true, .border = .{ .radius = 5 }, .flex_shrink = 0 }, .{});
        const scale = @max(width / @as(f32, @floatFromInt(texture.width)), height / @as(f32, @floatFromInt(texture.height)));
        const image_width = @as(f32, @floatFromInt(texture.width)) * scale;
        const image_height = @as(f32, @floatFromInt(texture.height)) * scale;
        const image = try ui.image(cx, texture.id, .{ .position = .absolute, .width = .{ .px = image_width }, .height = .{ .px = image_height } });
        image.setStyleInline(cx.allocator, .{ .inset = .{ .left = .{ .px = (width - image_width) / 2 }, .top = .{ .px = (height - image_height) / 2 } } });
        try frame.appendChild(cx.allocator, image);
        return frame;
    }
    pub const MaterialPreviewHook = struct {
        host: *SettingsHost,
        cx: *ui.Cx,
        frame: *ui.Node,
        view: *@import("../ui/background_layers.zig").View,
        /// Last (texture, materials, size) the preview was rebuilt from. The hook
        /// runs after every layout pass, so without this the preview rebuilt its
        /// texture on each frame of a scroll.
        cache_texture: ?u32 = null,
        cache_materials: ?@import("../config/background_asset.zig").Materials = null,
        cache_width: f32 = 0,
        cache_height: f32 = 0,
        fn run(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const rect = self.frame.globalRect();
            if (rect.w <= 0 or rect.h <= 0) return .done;
            const texture = self.host.draft_texture orelse self.host.committed_texture;
            const texture_id: ?u32 = if (texture) |value| value.id else null;
            const materials = self.host.controller.model.value.ui.materials;
            if (self.cache_texture == texture_id and self.cache_width == rect.w and self.cache_height == rect.h and
                self.cache_materials != null and std.meta.eql(self.cache_materials.?, materials)) return .done;
            self.cache_texture = texture_id;
            self.cache_materials = materials;
            self.cache_width = rect.w;
            self.cache_height = rect.h;
            const image: ?@import("../ui/background_layers.zig").Image = if (texture) |value| .{ .id = value.id, .width = value.width, .height = value.height, .repeating = value.repeating } else null;
            self.view.update(image, materials, rect.w, rect.h) catch {};
            return .done;
        }
        fn cleanup(self: *@This()) void {
            self.cx.removeAfterLayoutHook(self);
            self.cx.allocator.destroy(self);
        }
    };
    pub fn mountAppearanceMaterial(raw: *anyopaque, cx: *ui.Cx, scope: *ui.Scope, width: f32, height: f32) !*ui.Node {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const frame = try ui.box(cx, .{ .width = if (width > 0) .{ .px = width } else .fill(), .height = .{ .px = height }, .min_width = 0, .overflow = .hidden, .overflow_hidden = true, .composited_group = true, .background = app_theme.baseColors().app, .border = .{ .radius = 8 }, .flex_shrink = 0 }, .{});
        frame.meta.ownership.meta.test_id = "settings.background.material.surface";
        const view = try @import("../ui/background_layers.zig").View.mount(cx, scope);
        view.root.meta.ownership.meta.test_id = "settings.background.material.layer";
        try frame.appendChild(cx.allocator, view.root);
        const hook = try cx.allocator.create(MaterialPreviewHook);
        hook.* = .{ .host = self, .cx = cx, .frame = frame, .view = view };
        try scope.onCleanup(MaterialPreviewHook, hook, MaterialPreviewHook.cleanup);
        try cx.addAfterLayoutHook(hook, MaterialPreviewHook.run);
        return frame;
    }
    pub fn setMaterialPreview(self: *SettingsHost, active: bool) void {
        if (active and self.busy()) return;
        if (active) self.rememberScroll() else self.mounted_page = null;
        self.appearance_context.preview_active = active;
        self.reveal.snap(self.cx, self.open and !active);
        self.panel.setDisplay(if (active) .none else .flex);
        self.syncReveal();
        self.pending_rebuild = true;
        if (self.preview_root) |root| root.setDisplay(if (active) .flex else .none);
        if (self.on_material_preview) |update| update(self, active);
        self.cx.requestRedraw();
    }
    pub fn replaceCommittedTexture(self: *SettingsHost, next: ?BackgroundTexture) void {
        if (self.committed_texture) |previous| {
            if (self.retiring_texture) |*stale| stale.deinit();
            self.retiring_texture = previous;
        }
        self.committed_texture = next;
    }
    pub fn releaseRetiringTexture(self: *SettingsHost) void {
        if (self.retiring_texture) |*stale| stale.deinit();
        self.retiring_texture = null;
    }
    pub fn syncReveal(self: *SettingsHost) void {
        const layout_motion = @import("../ui/layout_motion.zig");
        if (self.appearance_context.preview_active) {
            layout_motion.applyCompositeMotion(self.panel, self.allocator, 1, 0, 0, 1, false);
            if (self.card) |card| layout_motion.applyCompositeMotion(card, self.allocator, 1, 0, 0, 1, false);
            return;
        }
        const frame = self.reveal.step(self.cx, self.open);
        const show = self.open or frame.linear > 0.001;
        if (!show) {
            layout_motion.applyCompositeMotion(self.panel, self.allocator, 1, 0, 0, 1, false);
            if (self.card) |card| layout_motion.applyCompositeMotion(card, self.allocator, 1, 0, 0, 1, false);
            self.panel.setHitTestVisible(false);
            if (self.panel.style.display != .none) self.panel.setDisplay(.none);
            return;
        }
        if (self.panel.style.display == .none) self.panel.setDisplay(.flex);
        self.panel.setHitTestVisible(self.open);
        layout_motion.applyCompositeMotion(self.panel, self.allocator, frame.eased, 0, 0, 1, frame.moving);
        if (self.card) |card| {
            const reduced = layout_motion.reduced(self.cx);
            const offset_y: f32 = if (reduced) 0 else 10.0 * (1.0 - frame.eased);
            const scale: f32 = if (reduced) 1 else 0.96 + 0.04 * frame.eased;
            layout_motion.applyCompositeMotion(card, self.allocator, frame.eased, 0, offset_y, scale, frame.moving);
        }
    }

    pub fn refresh(self: *SettingsHost, prefix: []const u8) void {
        if (self.controller.validationProblem() != null or self.controller.state() == .save_failed) {
            self.notifyProblem(prefix);
            if (self.mounted_page) |page| page.refreshFooter();
            self.cx.requestRedraw();
            return;
        }
        var buffer: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{s}{s}", .{ prefix, if (self.controller.model.dirty) " · 未保存" else "" }) catch return;
        self.status.setTextContent(self.allocator, writer.buffered()) catch return;
        self.status.setDisplay(.none);
        if (self.mounted_page) |page| page.refreshFooter();
        if (prefix.len > 0 and !std.mem.startsWith(u8, prefix, "已") and !std.mem.startsWith(u8, prefix, "正在")) self.notifyProblem(prefix);
        self.status.markRenderDirty();
        self.cx.requestRedraw();
    }

    pub fn notifyProblem(self: *SettingsHost, fallback: []const u8) void {
        const notifications = Deps.processState().notifications orelse return;
        const window = self.notification_window orelse return;
        var buffer: [2048]u8 = undefined;
        const invalid = self.controller.validationProblem() != null;
        const message = if (invalid) self.controller.validationMessage(&buffer) else @import("../ui/feedback_message.zig").message(fallback, &buffer);
        notifications.publishOperationError(window, null, "偏好设置", if (invalid) "无法保存设置" else "设置操作失败", message, if (invalid) .settings_problem else null) catch |err| applog.warn(.ui, "settings failure notification: {s}", .{@errorName(err)});
        self.cx.requestRedraw();
    }

    pub fn toggle(self: *SettingsHost) void {
        if (self.busy()) return;
        if (self.open) if (self.extensions_view) |view| if (view.busy() or view.hasEditor()) {
            self.refresh("请先完成扩展操作，并应用或取消 MCP 编辑。");
            return;
        };
        if (self.open) if (self.providers) |providers| if (providers.hasModelEditor()) {
            _ = providers.consumeEscape();
            return;
        };
        if (self.open) {
            switch (self.controller.requestClose()) {
                .blocked_saving => return,
                .confirmation_required => {
                    self.showDecision(.close) catch |err| self.refresh(@errorName(err));
                    return;
                },
                .allow => self.closeNow(),
            }
        } else {
            self.controller.discardLatest(self.runtime) catch |err| {
                self.refresh(@errorName(err));
                return;
            };
            self.controller.folded_sections = 0;
            self.controller.ai_fields.provider_open.clearRetainingCapacity();
            self.controller.ai_fields.connection_open.clearRetainingCapacity();
            self.controller.ai_fields.model_open.clearRetainingCapacity();
            self.controller.ai_fields.existing_open = false;
            self.controller.theme_library.open = false;
            self.selectPage(self.controller.search_return_page orelse self.controller.model.page_index);
            self.cx.overlay_stack.dismissGroup(workspace_popup, null);
            self.cx.overlay_stack.dismissUnownedPopovers(self.panel);
            self.open = true;
            self.navigation_history.reset(self.allocator);
            self.recordNavigation(false);
            self.validateFont();
            self.loadCurrentBackground();
            self.cx.dispatcher.cancelScrollGesture();
            if (self.panel.style.display == .none) self.reveal.snap(self.cx, false);
            self.panel.setDisplay(.flex);
            self.syncReveal();
            self.status.setDisplay(.none);
            self.pending_rebuild = true;
        }
        self.cx.requestRedraw();
    }

    pub fn closeNow(self: *SettingsHost) void {
        if (self.installation != null) {
            self.discardAndClose();
            return;
        }
        self.rememberScroll();
        if (self.appearance_initialized) {
            self.registry.discard(self.controller.draft_id);
            self.appearance_context.preview_active = false;
            if (self.preview_root) |root| root.setDisplay(.none);
            if (self.on_material_preview) |update| update(self, false);
        }
        const layout_motion = @import("../ui/layout_motion.zig");
        self.open = false;
        const closing_window = if (self.native_close_waiter) |waiter| waiter.* else false;
        if (closing_window or layout_motion.reduced(self.cx)) {
            self.reveal.snap(self.cx, false);
            layout_motion.applyCompositeMotion(self.panel, self.allocator, 1, 0, 0, 1, false);
            if (self.card) |card| layout_motion.applyCompositeMotion(card, self.allocator, 1, 0, 0, 1, false);
            self.panel.setDisplay(.none);
        } else {
            self.syncReveal();
        }
        if (self.record_cleanup_view) |view| view.hide();
        self.record_cleanup_origin = null;
        if (self.decision_open) |open| open.set(false);
        if (self.workspace) |workspace| {
            if (workspace.active_tab) |active| {
                if (active < workspace.tabs.items.len) {
                    self.cx.setFocus((if (workspace.tabs.items[active].terminal) |*terminal| terminal.root else workspace.tabs.items[active].root));
                    self.cx.requestRedraw();
                    return;
                }
            }
        }
        if (self.focus_return) |trigger| self.cx.setFocus(trigger);
        self.cx.requestRedraw();
    }

    pub fn searchChanged(self: *SettingsHost, query: []const u8) void {
        if (self.extensions_view) |view| if (view.busy() or view.hasEditor()) return;
        self.controller.setSearch(query) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        self.recordNavigation(true);
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn updateNavigationButtons(self: *SettingsHost) void {
        if (self.back_disabled) |signal| signal.set(self.navigation_history.target(false) == null);
        if (self.forward_disabled) |signal| signal.set(self.navigation_history.target(true) == null);
    }

    pub fn recordNavigation(self: *SettingsHost, refine_search: bool) void {
        if (!self.open) return;
        self.navigation_history.record(self.allocator, .{ .page = self.controller.model.page_index, .query = self.controller.search_query }, refine_search) catch |err| {
            self.refresh(@errorName(err));
        };
        self.updateNavigationButtons();
    }

    pub fn back(self: *SettingsHost) void {
        self.navigateHistory(false);
    }

    pub fn forward(self: *SettingsHost) void {
        self.navigateHistory(true);
    }

    pub fn navigateHistory(self: *SettingsHost, go_forward: bool) void {
        if (self.busy()) return;
        if (self.extensions_view) |view| if (view.busy() or view.hasEditor()) return;
        if (self.mounted_page) |page| if (page.isComposing()) return;
        const index = self.navigation_history.target(go_forward) orelse return;
        const location = self.navigation_history.entries.items[index];
        self.rememberScroll();
        self.controller.setSearch("") catch return;
        self.controller.model.selectPage(location.page);
        self.controller.model.selectKey(0);
        self.controller.setSearch(location.query) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        if (self.search_input) |input| {
            if (input.value) |value| value.set(location.query) else _ = input.state.setText(location.query);
        }
        self.navigation_history.index = index;
        self.updateNavigationButtons();
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn rememberScroll(self: *SettingsHost) void {
        if (self.mounted_page) |page| self.mountedScrollOffset().* = page.scroll_state.scroll_y;
    }

    // Save against the mounted view, not the already changed search/page state.
    // A short preview or empty search must not replace the list's reading position.
    pub fn mountedScrollOffset(self: *SettingsHost) *f32 {
        if (self.mounted_page_index == settings_pages_mod.themes_index and self.mounted_theme_library_open and !self.mounted_filtered) return &self.controller.theme_library.scroll;
        if (self.mounted_plugin_preview) |preview| return &self.plugin_preview_scroll_offsets[@intFromBool(self.mounted_filtered)][@backingInt(preview)];
        if (self.mounted_filtered) return &self.search_scroll_offsets[self.mounted_page_index];
        return &self.controller.scroll_offsets[self.mounted_page_index];
    }

    pub fn selectPage(self: *SettingsHost, index: usize) void {
        if (self.busy()) return;
        if (self.extensions_view) |view| if (view.busy() or view.hasEditor()) {
            self.refresh("请先完成扩展操作，并应用或取消 MCP 编辑。");
            return;
        };
        self.rememberScroll();
        self.controller.setSearch("") catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        if (self.search_input) |input| {
            if (input.value) |value| value.set("") else _ = input.state.setText("");
        }
        self.controller.model.selectPage(index);
        self.controller.model.selectKey(0);
        self.recordNavigation(false);
        self.pending_rebuild = true;
        self.status.setDisplay(.none);
    }

    pub fn save(self: *SettingsHost) void {
        self.saveWithClose(false);
    }

    pub fn locateSettingsProblem(self: *SettingsHost) void {
        const problem = self.controller.validationProblem() orelse return;
        self.cancelDecision();
        self.dismissPicker();
        self.pending_ai_problem = problem.ai_address;
        if (problem.page != @import("../config/settings_pages.zig").ai_models_index) self.controller.folded_sections = 0;
        self.selectPage(problem.page);
        self.controller.scroll_offsets[problem.page] = 0;
        self.cx.requestRedraw();
    }

    pub fn saveWithClose(self: *SettingsHost, close_after_save: bool) void {
        if (self.busy()) return;
        if (self.extensions_view) |view| if (view.busy() or view.hasEditor()) {
            self.refresh("请先完成扩展操作，并应用或取消 MCP 编辑。");
            return;
        };
        if (self.mounted_page) |page| if (page.isComposing()) return;
        if (self.providers) |providers| if (providers.isComposing() or providers.hasModelEditor()) return;
        if (!self.controller.model.dirty) {
            if (close_after_save) self.closeNow();
            return;
        }
        if (self.controller.validationProblem() != null) {
            self.notifyProblem("");
            self.locateSettingsProblem();
            return;
        }
        self.validateFont();
        if (self.font_problem) |problem| {
            self.refresh(@import("../config/appearance_font.zig").problemMessage(problem));
            if (self.mounted_page) |page| page.refreshFooter();
            return;
        }
        var staged_count: usize = 0;
        for (self.registry.records.items) |record| if (record.staged_for == self.controller.draft_id) {
            staged_count += 1;
        };
        if (self.installation) |*receipt| {
            const valid = receipt.ready and receipt.draft_id == self.controller.draft_id and receipt.entries.len == staged_count;
            if (!valid) {
                self.resource_worker.?.abortInstallation(receipt) catch |err| {
                    self.refresh(@errorName(err));
                    return;
                };
                self.installation = null;
                self.pending_save = close_after_save;
                self.cx.requestRedraw();
                return;
            }
        } else if (staged_count != 0) {
            self.resource_worker.?.prepareInstallation(&self.registry, self.controller.draft_id) catch |err| {
                self.refresh(@errorName(err));
                return;
            };
            self.pending_save = close_after_save;
            if (self.mounted_page) |page| page.refreshFooter();
            self.cx.requestRedraw();
            return;
        }
        var request = self.controller.beginSave(self.runtime, close_after_save) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        defer request.deinit();
        // A new CPU image gets an owned copy before commit. The draft retains
        // its last good pixels on any allocation, preflight or Config failure.
        var asset: ?@import("../config/background_asset.zig").Prepared = null;
        defer if (asset) |*image| image.deinit(self.allocator);
        const background = request.prepared.owned.?.value.ui.materials.background;
        const previous_background = self.runtime.value.ui.materials.background;
        if (background.enabled and (self.appearance_state.asset == null or !self.appearance_state.asset.?.matches(background) or if (self.controller.background.last_good) |draft_asset| draft_asset.asset_revision != self.appearance_state.asset.?.asset_revision else false)) {
            const good = self.controller.background.last_good orelse {
                _ = self.controller.failSave(&request, error.BackgroundNotPrepared);
                self.refresh("BackgroundNotPrepared");
                return;
            };
            asset = self.copyAsset(good) catch |err| {
                _ = self.controller.failSave(&request, err);
                self.refresh(@errorName(err));
                return;
            };
        }
        var prepared = AppearanceApply.prepare(self.allocator, &self.registry, &request.prepared, &self.appearance_state, AppearanceApply.Typography.fromResolved(self.font_result.?), if (asset) |*image| image else null, .{ .context = self, .check = prepareSaveTexture }) catch |err| {
            if (self.pending_texture) |*texture| texture.deinit();
            self.pending_texture = null;
            _ = self.controller.failSave(&request, err);
            self.refresh(@errorName(err));
            self.pending_rebuild = true;
            return;
        };
        asset = null; // AppearanceApply owns the copy from here.
        defer prepared.deinit();
        const background_progress_changed = prepared.asset != null or
            background.source != previous_background.source or
            background.order != previous_background.order or
            !std.mem.eql(u8, background.path, previous_background.path);
        defer {
            if (self.pending_texture) |*texture| texture.deinit();
            self.pending_texture = null;
        }
        const completed = self.appearance_state.completeSettings(self.io, std.Io.Dir.cwd(), &self.registry, &self.controller, self.runtime, &request, &prepared, if (self.installation) |*receipt| receipt else null) catch |err| {
            if (self.pending_texture) |*texture| texture.deinit();
            self.pending_texture = null;
            self.refresh(@errorName(err));
            self.pending_rebuild = true;
            return;
        };
        if (!completed) return;
        if (Deps.processState().notifications) |notifications| if (self.notification_window) |window| notifications.resolveOperationErrors(window, "偏好设置");
        if (background_progress_changed) self.updateBackgroundIdentity();
        if (self.installation) |*receipt| receipt.deinit();
        self.installation = null;
        if (self.pending_texture) |texture| {
            self.replaceCommittedTexture(texture);
            self.pending_texture = null;
        } else if (self.draft_texture) |texture| {
            self.replaceCommittedTexture(texture);
            self.draft_texture = null;
        }
        if (self.appearance_state.theme) |theme| {
            app_theme.selectTokens(theme.ui_tokens);
            self.cx.setTheme(app_theme.widgetTheme(app_theme.currentName()));
        }
        if (self.on_appearance_publish) |publish| publish(self);
        self.applyRuntimeSettings();
        self.pending_rebuild = true;
        self.status.setDisplay(.none);
        if (self.controller.close_ready) self.closeNow();
        self.cx.requestRedraw();
    }

    pub fn copyAsset(self: *SettingsHost, image: @import("../config/background_asset.zig").Prepared) !@import("../config/background_asset.zig").Prepared {
        return image.clone(self.allocator);
    }
    /// The status palette commits only this field against the latest Runtime;
    /// an unrelated settings draft and its raw validation errors stay owned.
    pub fn immediateTheme(self: *SettingsHost, id: []const u8) !void {
        if (!self.appearance_initialized) return error.AppearanceUnavailable;
        if (self.busy()) return error.AppearanceBusy;
        const record = self.registry.get(id) orelse return error.UnknownTheme;
        if (record.staged_for != null) return error.ThemeNotPrepared;
        const registry = Deps.processState().font_registry orelse return error.FontUnavailable;
        const setting = self.runtime.value.ui;
        var resolved = try @import("../config/appearance_font.zig").resolve(self.allocator, registry, .{ .family = setting.font_family, .size = @floatFromInt(setting.font_size), .weight = setting.font_weight });
        defer resolved.deinit(self.allocator);
        var candidate = self.runtime.value;
        candidate.ui.theme = record.id;
        var config = try self.runtime.prepare(candidate);
        defer config.deinit();
        var resource = try AppearanceApply.prepare(self.allocator, &self.registry, &config, &self.appearance_state, AppearanceApply.Typography.fromResolved(resolved), null, .{ .context = self, .check = prepareSaveTexture });
        defer resource.deinit();
        defer {
            if (self.pending_texture) |*texture| texture.deinit();
            self.pending_texture = null;
        }
        try self.appearance_state.commit(self.io, std.Io.Dir.cwd(), &self.registry, self.runtime, &config, &resource, null);
        if (self.pending_texture) |texture| {
            self.replaceCommittedTexture(texture);
            self.pending_texture = null;
        }
        app_theme.selectTokens(self.appearance_state.theme.?.ui_tokens);
        self.cx.setTheme(app_theme.widgetTheme(app_theme.currentName()));
        if (!self.controller.model.dirty) try self.controller.discardLatest(self.runtime);
        self.applyRuntimeSettings();
        if (self.on_appearance_publish) |publish| publish(self);
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }
    pub fn prepareSaveTexture(raw: *anyopaque, image: *const @import("../config/background_asset.zig").Prepared) !void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.controller.background.last_good) |draft| {
            if (self.draft_texture != null and draft.asset_revision == image.asset_revision and std.mem.eql(u8, draft.path, image.path)) return;
        }
        if (self.appearance_state.asset) |saved| {
            if (self.committed_texture != null and std.mem.eql(u8, saved.path, image.path)) return;
        }
        try prepareDraftTexture(raw, image);
    }

    pub fn applyRuntimeSettings(self: *SettingsHost) void {
        if (!@import("../platform/app_icon.zig").apply(self.runtime.value.ui.icon_background)) self.refresh("无法更新 Dock 图标，请稍后重试");
        if (Deps.processState().notifications) |notifications| notifications.updatePolicy(self.runtime.value.notify) catch |err| self.refresh(@errorName(err));
        if (Deps.processState().windows) |pw| pw.syncMcpServer();
        if (self.workspace) |workspace| {
            const setting = self.runtime.value.ui;
            Deps.applyCommandInfoSettings(workspace, setting.command_info);
            const font = self.appearance_state.layout.?.font;
            for (workspace.tabs.items) |tab| {
                if (tab.terminal == null) continue;
                // Timestamp visibility follows current preferences in archives too.
                tab.terminal.?.setTextRendering(setting);
                tab.terminal.?.setTimestampGutter(setting.timestamp_gutter);
                // Archive typography/layout belongs to the recording. Theme
                // colors are published separately through refreshAppearance.
                if (tab.archived) continue;
                tab.terminal.?.setLetterSpacing(setting.letter_spacing);
                tab.terminal.?.setTypographyFamily(setting.font_size, setting.line_height, font.weight, font.actual_family, font.family_id) catch {};
                tab.terminal.?.setFontVerticalMetrics(font.ascent, font.descent);
                tab.terminal.?.setCursorStyle(if (std.mem.eql(u8, setting.cursor_style, "bar")) .bar else if (std.mem.eql(u8, setting.cursor_style, "underline")) .underline else .block);
                tab.terminal.?.setInputLineHighlight(setting.input_line_highlight) catch {};
                // Keep the live terminal behavior in sync with the saved
                // completion toggle. New sessions receive the same value from
                // Workspace.mount; existing tabs must update immediately after
                // Settings → Save without rebuilding their terminal trees.
                tab.terminal.?.completion_enabled = self.runtime.value.completion.enabled;
                tab.terminal.?.refreshCompletionState();
            }
        }
    }

    pub fn discard(self: *SettingsHost) void {
        self.showDecision(.reset) catch |err| self.refresh(@errorName(err));
    }

    pub fn showDecision(self: *SettingsHost, kind: DecisionKind) !void {
        if (self.decision_open == null) {
            const open = try self.scope.createSignal(bool, false);
            const title = try self.scope.createText("", .{});
            const message = try self.scope.createText("", .{});
            const modal = try settings_content_view.mountDecisionModal(self.cx, self.scope, open);
            _ = try scoped_modal.bind(self.cx, self.scope, modal, .{ .owner = .{ .node = self.card orelse self.panel } });
            modal.dialog.meta.ownership.meta.test_id = "settings.confirmation";
            if (self.record_cleanup_material) |material| try material.isolate(self.scope, modal.dialog);
            modal.body.style.width = .fill();
            modal.body.style.height = .fill();
            modal.body.style.direction = .column;
            modal.body.style.padding = .{ .left = 14, .right = 14, .top = 17, .bottom = 16 };
            modal.body.style.gap = 9;
            const header = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 30 }, .flex_shrink = 0, .direction = .row, .align_items = .center, .gap = 6 }, .{});
            self.decision_dialog = modal.dialog;
            self.decision_icon = try ui.iconTint(self.cx, ui.icons.circle_help, app_theme.current().accent, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 } });
            self.decision_title_node = try ui.textFmt(self.cx, self.scope, "{s}", .{title}, .{ .font_size = 13, .font_weight = 700, .color = app_theme.current().fg_1 });
            try header.appendChild(self.allocator, self.decision_icon.?);
            try header.appendChild(self.allocator, self.decision_title_node.?);
            try header.appendChild(self.allocator, try ui.spacer(self.cx));
            const close = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .icon_asset = ui.icons.x, .a11y_label = "返回设置", .on_click = self.cx.on(SettingsHost, self, cancelDecision) }).mount(self.scope, self.cx);
            shell_styles.toolbarButton(self.allocator, close);
            close.setStyleInline(self.allocator, .{ .width = .{ .px = 22 }, .height = .{ .px = 22 } });
            try header.appendChild(self.allocator, close);
            _ = try @import("../ui/control_hint.zig").attach(self.cx, self.scope, close, "返回设置", .{});
            try modal.body.appendChild(self.allocator, header);
            self.decision_message_node = try ui.textFmt(self.cx, self.scope, "{s}", .{message}, .{ .font_size = 11.5, .color = app_theme.current().fg_2, .wrap = .word });
            self.decision_notice = try ui.text(self.cx, "保存失败保留草稿；恢复默认值也需保存后生效。", .{ .font_size = 10.5, .color = app_theme.current().fg_2, .wrap = .word });
            try modal.body.appendChild(self.allocator, self.decision_message_node.?);
            try modal.body.appendChild(self.allocator, self.decision_notice.?);
            try modal.body.appendChild(self.allocator, try ui.spacer(self.cx));
            const actions = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 34 }, .flex_shrink = 0, .direction = .row, .gap = 6 }, .{});
            const cancel_label = try self.scope.createText("继续编辑", .{});
            const cancel = try ui.widgets.Button(.{ .label = cancel_label, .variant = .secondary, .on_click = self.cx.on(SettingsHost, self, cancelDecision) }).mount(self.scope, self.cx);
            cancel.meta.ownership.meta.test_id = "settings.confirmation.cancel";
            try actions.appendChild(self.allocator, cancel);
            try actions.appendChild(self.allocator, try ui.spacer(self.cx));
            const discard_button = try ui.widgets.Button(.{ .label = "放弃", .variant = .secondary, .on_click = self.cx.on(SettingsHost, self, discardAndClose) }).mount(self.scope, self.cx);
            discard_button.setStyleInline(self.allocator, .{ .width = .{ .px = 80 }, .height = .{ .px = 34 } });
            discard_button.meta.ownership.meta.test_id = "settings.confirmation.discard";
            try actions.appendChild(self.allocator, discard_button);
            const save_button = try ui.widgets.Button(.{ .label = "保存关闭", .variant = .primary, .on_click = self.cx.on(SettingsHost, self, saveAndClose) }).mount(self.scope, self.cx);
            try app_theme.stylePrimary(self.cx, self.scope, save_button, null);
            save_button.setStyleInline(self.allocator, .{ .width = .{ .px = 104 }, .height = .{ .px = 34 } });
            save_button.meta.ownership.meta.test_id = "settings.confirmation.save";
            try actions.appendChild(self.allocator, save_button);
            const primary_label = try self.scope.createText("恢复", .{});
            const reset = try ui.widgets.Button(.{ .label = primary_label, .variant = .primary, .on_click = self.cx.on(SettingsHost, self, confirmDecision) }).mount(self.scope, self.cx);
            try app_theme.stylePrimary(self.cx, self.scope, reset, null);
            reset.setStyleInline(self.allocator, .{ .width = .{ .px = 96 }, .height = .{ .px = 34 } });
            reset.meta.ownership.meta.test_id = "settings.confirmation.reset";
            try actions.appendChild(self.allocator, reset);
            try modal.body.appendChild(self.allocator, actions);
            self.decision_open = open;
            self.decision_title = title;
            self.decision_message = message;
            self.decision_cancel = cancel;
            self.decision_cancel_label = cancel_label;
            self.decision_save = save_button;
            self.decision_discard = discard_button;
            self.decision_reset = reset;
            self.decision_reset_label = primary_label;
        }
        // This retained modal outlives settings content rebuilds. Refresh its
        // explicit paint slots before reopening, without replacing the draft,
        // signal bindings or the controls that restore focus.
        const colors = app_theme.current();
        self.decision_dialog.?.setBackground(colors.overlay);
        _ = self.decision_icon.?.setTint(colors.accent);
        self.decision_title_node.?.setTextColor(colors.fg_1);
        self.decision_message_node.?.setTextColor(colors.fg_2);
        self.decision_notice.?.setTextColor(colors.fg_2);
        self.decision_kind = kind;
        self.decision_cancel_label.?.set(if (kind == .close) "继续编辑" else "取消");
        settings_content_view.sizeDecisionCancel(self.allocator, self.decision_cancel.?, kind == .close);
        self.decision_title.?.set(switch (kind) {
            .close => "未保存的设置",
            .reset => "恢复默认设置？",
            .credential_local => "切换到本地存储？",
            .credential_keychain => if (credential_store.hasPendingLocalImport()) "将本地凭据导入钥匙串？" else "切换到 macOS 钥匙串？",
        });
        var problem_buffer: [2048]u8 = undefined;
        const invalid = kind == .close and self.controller.validationProblem() != null;
        self.decision_message.?.set(if (invalid) self.controller.validationMessage(&problem_buffer) else switch (kind) {
            .close => "设置更改尚未保存。",
            .reset => "载入默认值草稿？默认主题 Sauber；保存前仍可放弃。",
            .credential_local => "已保存的凭据将存入本地文件。文件不加密，仅当前用户可读写。",
            .credential_keychain => "保留钥匙串中已有的凭据；如同一项内容不同则停止。验证写入成功后才移除对应的本地副本。",
        });
        self.decision_message_node.?.setTextColor(if (invalid) colors.danger_ink else colors.fg_2);
        self.decision_notice.?.setTextContent(self.allocator, if (invalid) "请返回设置修正后保存，草稿已保留。" else switch (kind) {
            .close, .reset => "保存失败保留草稿；恢复默认值也需保存后生效。",
            .credential_local, .credential_keychain => "切换时，macOS 可能要求验证身份。",
        }) catch {};
        if (findSettingsText(self.decision_save.?, "保存关闭") orelse findSettingsText(self.decision_save.?, "返回修正")) |label| label.setTextContent(self.allocator, if (invalid) "返回修正" else "保存关闭") catch {};
        if (self.decision_save.?.behavior.interaction.a11y) |*a11y| a11y.label = if (invalid) "返回修正" else "保存关闭";
        self.decision_save.?.setDisplay(if (kind == .close) .flex else .none);
        self.decision_discard.?.setDisplay(if (kind == .close) .flex else .none);
        const conversion = kind == .credential_local or kind == .credential_keychain;
        self.decision_reset_label.?.set(if (kind == .credential_keychain and credential_store.hasPendingLocalImport()) "导入" else if (conversion) "切换" else "恢复");
        self.decision_reset.?.meta.ownership.meta.test_id = if (conversion) "settings.confirmation.credential_switch" else "settings.confirmation.reset";
        self.decision_reset.?.setDisplay(if (kind == .close) .none else .flex);
        const icon = if (conversion) ui.icons.lock else ui.icons.circle_help;
        if (icon.icon_id) |id| if (icon.pickRep(18)) |rep| {
            self.decision_icon.?.setIcon(.{ .icon_id = id, .rep = rep, .tint = colors.accent });
        };
        self.decision_open.?.set(true);
        self.cx.requestRedraw();
    }

    pub fn cancelDecision(self: *SettingsHost) void {
        if (self.native_close_waiter) |pending| pending.* = false;
        if (self.decision_open) |open| open.set(false);
    }
    pub fn discardAndClose(self: *SettingsHost) void {
        if (self.busy()) return;
        if (self.installation) |*receipt| {
            self.resource_worker.?.abortInstallation(receipt) catch |err| {
                self.refresh(@errorName(err));
                return;
            };
            self.installation = null;
            self.pending_discard_close = true;
            self.cx.requestRedraw();
            return;
        }
        self.registry.discard(self.controller.draft_id);
        self.controller.discardLatest(self.runtime) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        self.validateFont();
        if (self.resource_worker) |*worker| worker.clearSelectedPath();
        self.appearance_context.selected_image_path = "";
        if (self.draft_texture) |*texture| texture.deinit();
        self.draft_texture = null;
        self.closeNow();
    }
    pub fn revertDraft(self: *SettingsHost) void {
        if (self.busy() or self.installation != null) return;
        self.controller.discardLatest(self.runtime) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        self.registry.discard(self.controller.draft_id);
        self.validateFont();
        if (self.resource_worker) |*worker| worker.clearSelectedPath();
        self.appearance_context.selected_image_path = "";
        if (self.draft_texture) |*texture| texture.deinit();
        self.draft_texture = null;
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn saveAndClose(self: *SettingsHost) void {
        self.saveWithClose(true);
    }
    pub fn confirmDecision(self: *SettingsHost) void {
        if (self.busy()) return;
        switch (self.decision_kind) {
            .close => return,
            .reset => self.controller.resetDefaults(),
            .credential_local => self.startCredentialConversion(.local),
            .credential_keychain => self.startCredentialConversion(.keychain),
        }
        self.cancelDecision();
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn startCredentialConversion(self: *SettingsHost, target: credential_store.Storage) void {
        const process = Deps.processState().windows orelse return;
        if (process.credential_conversion != null or process.data_cleanup_owner != null) return;
        if (!credential_store.beginConversion(target)) {
            self.showCredentialStatus("凭据存储正在使用，请稍后重试。");
            return;
        }
        process.credential_conversion_target = target;
        process.credential_conversion_error = null;
        process.credential_conversion_done.store(false, .monotonic);
        process.credential_conversion = std.Thread.spawn(.{}, Deps.ProcessWindows.convertCredentials, .{ process, target }) catch {
            credential_store.endConversion();
            self.showCredentialStatus("无法启动凭据转换。请重试。");
            return;
        };
        self.showCredentialStatus(if (target == .local) "正在将凭据转为本地存储…" else "正在将凭据移入钥匙串…");
    }

    pub fn showCredentialStatus(self: *SettingsHost, message: []const u8) void {
        self.status.setTextContent(self.allocator, message) catch return;
        self.status.setDisplay(.flex);
        self.cx.requestRedraw();
    }

    /// Edits one key through the settings-value boundary (validation +
    /// dirty marking). Editing does NOT rebuild the row — the control the
    /// user is typing in must keep focus; the status line reports errors.
    pub fn editKey(self: *SettingsHost, key: settings_pages_mod.ConfigKey, value: settings_values_mod.Value) void {
        self.controller.editKey(key.section, key.key, value) catch |err| {
            var buffer: [128]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            writer.print("{s}: {s}.{s}", .{ @errorName(err), key.section, key.key }) catch return;
            self.status.setTextContent(self.allocator, writer.buffered()) catch return;
            self.status.markRenderDirty();
            return;
        };
        self.refresh("设置");
    }

    /// Full rebuild: navigation highlight + content rows.
    pub fn rebuildAll(self: *SettingsHost) void {
        if (self.appearance_context.preview_active) {
            self.rebuildPreview() catch |err| self.refresh(@errorName(err));
            return;
        }
        self.rebuildNav() catch |err| {
            applog.warn(.ui, "settings nav rebuild failed: {s}", .{@errorName(err)});
        };
        self.rebuildContent() catch |err| {
            applog.warn(.ui, "settings content rebuild failed: {s}", .{@errorName(err)});
        };
        self.rebuildPreview() catch |err| self.refresh(@errorName(err));
    }

    pub fn rebuildPreview(self: *SettingsHost) !void {
        if (self.preview_scope) |old| old.dispose();
        self.preview_scope = null;
        self.preview_actions = null;
        if (self.preview_root) |old| {
            if (old.parent) |parent| self.cx.detachChild(parent, old);
            self.cx.destroyDetached(old);
        }
        self.preview_root = null;
        if (!self.appearance_context.preview_active) return;
        const scope = try self.scope.childScope();
        self.preview_scope = scope;
        const mounted = try settings_content_view.mountMaterialPreviewActions(self.cx, scope, &self.controller, .{ .context = self, .changed = contentChanged, .request_edit = requestContentEdit, .action = contentAction, .appearance = &self.appearance_context });
        const area = if (self.preview_viewport) |viewport| viewport.globalRect() else ui.ComputedRect{ .x = 0, .y = 0, .w = self.cx.viewport.width, .h = self.cx.viewport.height };
        const width = @min(@as(f32, 660), @max(@as(f32, 1), area.w - 32));
        mounted.root.setStyleInline(self.allocator, .{ .position = .absolute, .width = .{ .px = width }, .height = .{ .px = 48 }, .inset = .{ .left = .{ .px = area.x + (area.w - width) / 2 }, .bottom = .{ .px = 58 } }, .z_index = 11000 });
        self.preview_root = mounted.root;
        self.preview_actions = mounted;
        try self.cx.root.?.appendChild(self.allocator, mounted.root);
    }

    /// Detaches all children of `node` (same pattern as Deps.QuickConnectHost and
    /// Deps.MenuHost rebuilds — nodes stay owned by the scope for cleanup).
    pub fn clearChildren(node: *ui.Node) void {
        var count = node.children.items.len;
        while (count > 0) : (count -= 1) {
            node.removeChild(node.children.items[count - 1]);
        }
    }

    pub fn openSettingsPage(self: *SettingsHost, index: usize) void {
        if (self.busy()) return;
        if (!self.open) self.toggle();
        if (!self.open) return;
        if (self.appearance_context.preview_active) self.setMaterialPreview(false);
        if (self.controller.model.page_index == index and self.controller.search_query.len == 0) {
            self.cx.requestRedraw();
            return;
        }
        self.selectPage(index);
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn loadLogoTextures(self: *SettingsHost) void {
        const app = self.app_runtime orelse return;
        const assets = @import("app_icon_assets");
        const bytes = [3][]const u8{ assets.transparent, assets.light, assets.dark };
        for (bytes, 0..) |png, i| {
            if (self.logo_textures[i] != null) continue;
            var decoded = @import("../config/background_asset.zig").decode(self.allocator, png, .{}) catch continue;
            defer decoded.deinit(self.allocator);
            self.logo_textures[i] = app.renderer.image_renderer.loadTexture(decoded.width, decoded.height, decoded.pixels) catch null;
        }
    }

    pub fn rebuildNav(self: *SettingsHost) !void {
        if (self.nav_scope) |old| old.dispose();
        self.nav_scope = null;
        while (self.nav_list.children.items.len > 0) {
            const child = self.nav_list.children.items[self.nav_list.children.items.len - 1];
            self.cx.detachChild(self.nav_list, child);
            self.cx.destroyDetached(child);
        }
        const nav_scope = try self.scope.childScope();
        self.nav_scope = nav_scope;
        const current = self.controller.model.page_index;
        const searching = std.mem.trim(u8, self.controller.search_query, " \t\r\n").len != 0;
        if (self.header_title) |title_node| {
            title_node.setTextContent(self.cx.allocator, if (searching) "搜索结果" else settings_pages_mod.pages[current].name) catch {};
            title_node.setTextColor(@import("../ui/app_theme.zig").current().fg_1);
        }
        const settings_styles = @import("../config/settings_styles.zig");
        const icons = [_]ui.SvgAsset{
            ui.icons.settings, // 0 通用
            ui.icons.get("app-window") orelse ui.icons.palette, // 1 界面
            ui.icons.palette, // 2 主题
            ui.icons.terminal, // 3 终端
            ui.icons.get("notebook") orelse ui.icons.file_text, // 4 笔记
            ui.icons.keyboard, // 5 快捷键
            ui.icons.network, // 6 SSH 与网络
            ui.icons.arrow_down_up, // 7 文件传输
            ui.icons.sparkles, // 8 AI 模型
            ui.icons.get("messages-square") orelse ui.icons.sparkles, // 9 AI 助手
            ui.icons.get("users") orelse ui.icons.sparkles, // 10 AI 编排
            ui.icons.get("layers") orelse ui.icons.sparkles, // 11 技能与 MCP
            ui.icons.get("server") orelse ui.icons.network, // 12 MCP 服务
            ui.icons.plug, // 13 协议插件
            ui.icons.bell, // 14 通知
            ui.icons.database, // 15 数据与日志
        };
        const test_ids = [_][]const u8{
            "settings.nav.general",
            "settings.nav.interface",
            "settings.nav.themes",
            "settings.nav.terminal",
            "settings.nav.notes",
            "settings.nav.keys",
            "settings.nav.ssh",
            "settings.nav.transfer",
            "settings.nav.ai.models",
            "settings.nav.ai",
            "settings.nav.ai.children",
            "settings.nav.ai.context",
            "settings.nav.mcp_server",
            "settings.nav.plugins",
            "settings.nav.notifications",
            "settings.nav.data",
        };
        const group_breaks = [_]usize{ 1, 3, 6, 8, 13, 14 };
        for (settings_pages_mod.pages, 0..) |page, index| {
            for (group_breaks) |brk| if (index == brk) {
                const spacer_node = try ui.box(self.cx, .{ .width = .fill(), .height = .{ .px = 10 }, .flex_shrink = 0, .hit_behavior = .pass_through }, .{});
                try self.nav_list.appendChild(self.cx.allocator, spacer_node);
            };
            const selected = !searching and index == current;
            const click = try self.cx.allocator.create(SettingsNavClick);
            click.* = .{ .host = self, .page_index = index };
            try nav_scope.onCleanup(SettingsNavClick, click, SettingsNavClick.cleanup);
            const recipe = settings_styles.navigationItem(selected);
            const btn = try ui.widgets.Button(.{ .a11y_label = page.name, .variant = .ghost, .disabled = self.controller.state() == .saving, .on_click = self.cx.on(SettingsNavClick, click, SettingsNavClick.activate), .base_style = recipe, .hover_style = settings_styles.navigationHover(selected), .pressed_style = settings_styles.navigationHover(selected) }).mount(nav_scope, self.cx);
            btn.setStyleInline(self.cx.allocator, recipe);
            if (btn.behavior.interaction.a11y) |*attrs| attrs.selected = selected;
            const badge = try ui.box(self.cx, .{
                .width = .{ .px = 20 },
                .height = .{ .px = 20 },
                .border = .{ .radius = 5.5 },
                .background = settings_styles.navBadgeColor(index),
                .align_items = .center,
                .justify = .center,
                .flex_shrink = 0,
                .hit_behavior = .pass_through,
            }, .{});
            try badge.appendChild(self.cx.allocator, try ui.iconTint(self.cx, icons[index], ui.Color.WHITE, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .flex_shrink = 0 }));
            try btn.appendChild(self.cx.allocator, badge);
            const ink = settings_styles.navigationInk(selected);
            try btn.appendChild(self.cx.allocator, try ui.text(self.cx, page.name, .{ .font_size = 12.5, .font_weight = if (selected) @as(u16, 600) else 450, .color = ink }));
            btn.meta.ownership.meta.test_id = test_ids[index];
            try self.nav_list.appendChild(self.cx.allocator, btn);
        }
    }

    pub fn contentOwnsFocus(self: *SettingsHost, focused: *ui.Node) bool {
        if (focused.isDescendantOf(self.content)) return true;
        if (self.header_accessory) |acc| if (focused.isDescendantOf(acc)) return true;
        for (self.picker_nodes.items) |picker| if (focused.isDescendantOf(picker)) return true;
        if (self.picker) |picker| if (focused.isDescendantOf(picker)) return true;
        const content_scope = self.content_scope orelse return false;
        // Portaled widget inputs may live outside the content node tree, but
        // their bound Scope still belongs to the page being replaced.
        var ancestor: ?*ui.Node = focused;
        while (ancestor) |node| : (ancestor = node.parent) {
            var owner = node.meta.ownership.scope.scope;
            while (owner) |scope| : (owner = scope.parent) {
                if (scope == content_scope) return true;
            }
        }
        return false;
    }

    pub fn rebuildContent(self: *SettingsHost) !void {
        var focus: ?settings_content_view.FocusSnapshot = null;
        if (self.mounted_page) |page| {
            if (self.mounted_page_index == self.controller.model.page_index) focus = try page.captureFocus(self.allocator);
        }
        defer if (focus) |*snapshot| snapshot.deinit(self.allocator);
        self.rememberScroll();
        // Deliver blur before page callbacks are released, while retaining
        // focus in persistent controls such as the settings search field.
        if (self.cx.focus_manager.current_focus) |focused| {
            if (self.contentOwnsFocus(focused)) self.cx.setFocus(null);
        }
        self.mounted_page = null;
        self.dismissPicker();
        self.providers = null;
        self.extensions_view = null;
        if (self.content_scope) |old| old.dispose();
        self.content_scope = null;
        // Scope callbacks are released while their nodes remain valid. Detach
        // and free the nodes immediately afterwards, including hidden pickers.
        for (self.picker_nodes.items) |node| {
            if (node.parent) |parent| self.cx.detachChild(parent, node);
            self.cx.destroyDetached(node);
        }
        self.picker_nodes.clearRetainingCapacity();
        while (self.content.children.items.len > 0) {
            const child = self.content.children.items[self.content.children.items.len - 1];
            self.cx.detachChild(self.content, child);
            self.cx.destroyDetached(child);
        }
        if (self.header_accessory) |acc| {
            while (acc.children.items.len > 0) {
                const child = acc.children.items[acc.children.items.len - 1];
                self.cx.detachChild(acc, child);
                self.cx.destroyDetached(child);
            }
        }
        const page_scope = try self.scope.childScope();
        self.content_scope = page_scope;
        self.content.style.padding = ui.Padding.ZERO;
        if (self.card) |card| {
            card.setStyleInline(self.allocator, .{
                .height = .{ .px = settings_content_view.constrainedModalHeight(self.controller.model.page_index, self.cx.viewport.height) },
                .width = .{ .px = @max(1, @min(@import("../ui/v3_geometry.zig").settings_width, self.cx.viewport.width - 32)) },
            });
        }
        self.loadLogoTextures();
        const view = try settings_content_view.mountPage(self.cx, page_scope, &self.controller, .{
            .context = @ptrCast(self),
            .changed = contentChanged,
            .request_edit = requestContentEdit,
            .action = contentAction,
            .action_state = contentActionState,
            .overlay_owner = self.card orelse self.panel,
            .mount_providers = mountProviders,
            .mount_extensions = mountExtensions,
            .mount_provider_action = mountProviderAction,
            .discovered_ai = discoveredSettingsAi,
            .read = readContentValue,
            .edit = editContentValue,
            .authorization_help = notificationAuthorizationHelp,
            .authorization_feedback = notificationAuthorizationFeedback,
            .keybindings = &self.controller.model.value.keys,
            .appearance = if (self.appearance_initialized) &self.appearance_context else null,
            .app_icon_textures = self.logo_textures,
            .header_accessory = self.header_accessory,
            .update_snapshot = readUpdateSnapshot,
            .system_integration_snapshot = readSystemIntegrationSnapshot,
            .notes_backup_snapshot = readNotesBackupSnapshot,
            .mcp_server_snapshot = readMcpServerSnapshot,
        });
        self.mounted_page = view;
        self.mounted_page_index = self.controller.model.page_index;
        self.mounted_filtered = self.controller.search_query.len != 0;
        self.mounted_theme_library_open = self.mounted_page_index == settings_pages_mod.themes_index and self.controller.theme_library.open;
        self.mounted_plugin_preview = if (self.mounted_page_index == settings_pages_mod.plugins_index) self.controller.plugin_page.preview_kind else null;
        self.restore_scroll = true;
        try self.content.appendChild(self.allocator, view.root);
        if (focus) |snapshot| _ = view.restoreFocus(snapshot);
        self.cx.requestRedraw();
    }

    pub fn restoreScroll(self: *SettingsHost) bool {
        if (self.appearance_context.preview_active) return false;
        if (!self.restore_scroll) return false;
        const page = self.mounted_page orelse return false;
        self.restore_scroll = false;
        // after_layout precedes ScrollArea's before_render size refresh.
        // Use its public laid-out nodes so setScrollY does not clamp to zero.
        page.scroll_state.viewport_height = @max(0, page.scroll_container.globalRect().h - page.scroll_container.style.padding.vertical());
        page.scroll_state.content_height = page.scroll_content.globalRect().h;
        ui.widgets.scroll_area.setScrollY(page.scroll_state, page.scroll_content, self.mountedScrollOffset().*);
        return true;
    }

    pub fn findSettingsText(node: *ui.Node, label: []const u8) ?*ui.Node {
        if (node.getText()) |text| if (std.mem.eql(u8, text.content, label)) return node;
        for (node.children.items) |child| if (findSettingsText(child, label)) |found| return found;
        return null;
    }

    pub fn readContentValue(raw: *anyopaque, key: settings_content_view.Key) ?settings_values_mod.Value {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, key.section, "updates")) if (Deps.processState().windows) |process| if (process.updater) |updater| if (!updater.coordinator.intent and updater.coordinator.draining() != 0) {
            if (std.mem.eql(u8, key.key, "state")) return .{ .text = "draining" };
            if (std.mem.eql(u8, key.key, "version_badge")) return .{ .text = "正在收尾" };
            if (std.mem.eql(u8, key.key, "available_title")) return .{ .text = "更新已取消，部分工作正在收尾" };
            if (std.mem.eql(u8, key.key, "status")) {
                const Message = struct {
                    var bytes: [192]u8 = undefined;
                };
                return .{ .text = std.fmt.bufPrint(&Message.bytes, "仍有 {d} 项工作正在收尾，其余工作继续运行", .{updater.coordinator.draining()}) catch "正在等待已发出的关闭请求" };
            }
        };
        if (std.mem.eql(u8, key.section, "updates")) {
            const Snapshot = struct {
                var value: @import("../update/client.zig").Status = .{};
            };
            @import("../update/client.zig").zw_update_status(&Snapshot.value);
            const state = Snapshot.value.state;
            if (std.mem.eql(u8, key.key, "release_channel")) return .{ .text = "正式版" };
            if (std.mem.eql(u8, key.key, "state")) return .{ .text = switch (state) {
                1 => "checking",
                2 => "available",
                3 => "downloading",
                4 => "verifying",
                5, 9, 11 => "ready",
                6, 7 => "preparing",
                8 => "installing",
                10 => "failed",
                else => "idle",
            } };
            if (std.mem.eql(u8, key.key, "available_version")) return .{ .text = if (state >= 2 and state <= 8 or state == 9 or state == 11) Snapshot.value.versionText() else "" };
            if (std.mem.eql(u8, key.key, "version_badge")) return .{ .text = switch (state) {
                1 => "正在检查",
                2 => "有新版本",
                3 => "下载中",
                4 => "校验中",
                5, 9, 11 => "已准备",
                6, 7 => "准备安装",
                8 => "安装中",
                10 => Snapshot.value.failureBadge(),
                12 => "暂无正式版",
                else => if (Snapshot.value.versionText().len != 0) "无需更新" else "待检查",
            } };
            if (std.mem.eql(u8, key.key, "available_title") and (state == 2 or state == 5 or state == 9 or state == 11)) {
                const Title = struct {
                    var bytes: [192]u8 = undefined;
                };
                return .{ .text = if (state == 2) (std.fmt.bufPrint(&Title.bytes, "{s} 正式版可用", .{Snapshot.value.versionText()}) catch "更新信息") else (std.fmt.bufPrint(&Title.bytes, "{s} · 已准备好安装", .{Snapshot.value.versionText()}) catch "更新信息") };
            }
            if (std.mem.eql(u8, key.key, "available_title")) return .{ .text = switch (state) {
                1 => "正在检查新版本…",
                2 => "发现可用的新版本",
                3 => "正在下载更新",
                4 => "正在检查更新包",
                5, 9, 11 => "更新已准备好安装",
                6, 7 => "正在准备安装",
                8 => "正在安装更新",
                10 => Snapshot.value.failureTitle(),
                12 => "暂无可用的正式版更新",
                else => if (Snapshot.value.versionText().len != 0) "当前无需更新" else "检查应用更新",
            } };
        }
        if (std.mem.eql(u8, key.section, "updates") and std.mem.eql(u8, key.key, "status")) {
            const Native = struct {
                extern fn zw_update_summary() [*:0]const u8;
            };
            return .{ .text = std.mem.span(Native.zw_update_summary()) };
        }
        if (std.mem.eql(u8, key.section, "updates") and std.mem.eql(u8, key.key, "last_check")) {
            const Native = struct {
                extern fn zw_update_last_check() [*:0]const u8;
            };
            return .{ .text = std.mem.span(Native.zw_update_last_check()) };
        }
        if (std.mem.eql(u8, key.section, "updates") and std.mem.eql(u8, key.key, "current_version")) {
            const Native = struct {
                extern fn zw_update_current_version() [*:0]const u8;
            };
            return .{ .text = std.mem.span(Native.zw_update_current_version()) };
        }
        if (std.mem.eql(u8, key.section, "updates")) {
            const metadata = @import("application_options");
            if (std.mem.eql(u8, key.key, "version_metadata")) return .{ .text = metadata.version_metadata };
        }
        if (std.mem.eql(u8, key.section, "data")) {
            if (std.mem.eql(u8, key.key, "credential_storage")) return .{ .text = if (@import("../config/credential_store.zig").usesLocal()) "本地文件" else "macOS 钥匙串" };
            if (std.mem.eql(u8, key.key, "credential_import_pending")) return .{ .boolean = credential_store.hasPendingLocalImport() };
            if (std.mem.eql(u8, key.key, "config_path")) return .{ .text = self.runtime.path };
            if (std.mem.eql(u8, key.key, "hosts_path")) return .{ .text = (self.workspace orelse return null).hosts_path };
        }
        if (std.mem.eql(u8, key.section, "data") and std.mem.eql(u8, key.key, "config_dir")) {
            return .{ .text = std.fs.path.dirname(self.runtime.path) orelse self.runtime.path };
        }
        if (std.mem.eql(u8, key.section, "data")) if (Deps.processState().windows) |process| {
            if (std.mem.eql(u8, key.key, "cache_dir")) return .{ .text = process.data_paths.cache_directory };
            if (std.mem.eql(u8, key.key, "logs_dir")) return .{ .text = process.data_paths.diagnostic_directory };
        };
        return null;
    }

    pub fn notificationAuthorizationHelp(_: *anyopaque) []const u8 {
        return if (Deps.processState().notifications) |notifications| notifications.authorizationHelp() else "当前无法使用系统通知。";
    }

    pub fn notificationAuthorizationFeedback(_: *anyopaque) ?[]const u8 {
        return if (Deps.processState().notifications) |notifications| notifications.authorization_feedback else null;
    }

    pub fn editContentValue(raw: *anyopaque, key: settings_content_view.Key, value: settings_values_mod.Value) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const before = settings_values_mod.read(self.controller.model.value, key.section, key.key);
        self.controller.editKey(key.section, key.key, value) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        const event_switch = std.mem.eql(u8, key.section, "notify") and
            (std.mem.eql(u8, key.key, "transfer_done") or std.mem.eql(u8, key.key, "reconnect") or std.mem.eql(u8, key.key, "ai_ready"));
        if (event_switch and before != null and before.? == .boolean and !before.?.boolean and value == .boolean and value.boolean) {
            if (Deps.processState().notifications) |notifications| if (self.notification_window) |window| {
                notifications.requestAuthorization(window) catch |err| {
                    self.refresh(if (err == error.AuthorizationRequestPending) "正在等待系统通知授权结果…" else @errorName(err));
                    return;
                };
                self.refresh("正在等待系统通知授权结果…");
            };
        }
    }

    pub fn contentChanged(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.controller.validationProblem() == null) if (Deps.processState().notifications) |notifications| if (self.notification_window) |window| notifications.resolveOperationErrors(window, "偏好设置");
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn readUpdateSnapshot(raw: *anyopaque) settings_content_view.UpdateSnapshot {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const client = @import("../update/client.zig");
        const SnapshotBuf = struct {
            var status: client.Status = .{};
            var reason: [512]u8 = @splat(0);
        };
        const Native = struct {
            extern fn zw_update_summary() [*:0]const u8;
            extern fn zw_update_last_check() [*:0]const u8;
            extern fn zw_update_current_version() [*:0]const u8;
        };
        client.zw_update_status(&SnapshotBuf.status);
        @memset(&SnapshotBuf.reason, 0);
        const can_install = client.zw_update_can_install(&SnapshotBuf.reason, SnapshotBuf.reason.len) != 0;
        var draining: usize = 0;
        if (Deps.processState().windows) |process| if (process.updater) |updater| {
            if (!updater.coordinator.intent) draining = updater.coordinator.draining();
        };
        _ = self;
        return .{
            .state = SnapshotBuf.status.state,
            .received = SnapshotBuf.status.received,
            .expected = SnapshotBuf.status.expected,
            .failure_stage = SnapshotBuf.status.failure_stage,
            .can_install = can_install,
            .manual_reason = std.mem.sliceTo(&SnapshotBuf.reason, 0),
            .version = SnapshotBuf.status.versionText(),
            .message = std.mem.span(Native.zw_update_summary()),
            .notes = SnapshotBuf.status.notesText(),
            .last_check = std.mem.span(Native.zw_update_last_check()),
            .current_version = std.mem.span(Native.zw_update_current_version()),
            .version_metadata = @import("application_options").version_metadata,
            .draining = draining,
        };
    }

    pub fn contentAction(raw: *anyopaque, action: settings_content_view.Action) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        switch (action) {
            .check_updates => {
                if (Deps.processState().windows) |process| if (process.updater) |updater| if (self.application_host) |host| {
                    updater.openFromWindow(host.window_id);
                    return;
                };
                @import("../update/client.zig").zw_update_open();
                return;
            },
            .check_updates_inline => {
                @import("../update/client.zig").zw_update_command(8);
                self.cx.requestRedraw();
                return;
            },
            .download_update => {
                @import("../update/client.zig").zw_update_command(2);
                self.cx.requestRedraw();
                return;
            },
            .cancel_update_download => {
                @import("../update/client.zig").zw_update_command(3);
                self.cx.requestRedraw();
                return;
            },
            .install_update => {
                if (Deps.processState().windows) |process| if (process.updater) |updater| if (self.application_host) |host| {
                    updater.installFromWindow(host.window_id);
                    return;
                };
                @import("../update/client.zig").zw_update_open();
                return;
            },
            .open_update_release => {
                @import("../update/client.zig").zw_update_command(6);
                return;
            },
            .save => {
                self.save();
                return;
            },
            .revert => {
                self.revertDraft();
                return;
            },
            .reset_defaults => {
                self.discard();
                return;
            },
            .open_config_dir => {
                self.openConfigDirectory() catch |err| self.refresh(@errorName(err));
                return;
            },
            .export_logs => {
                self.exportLogs() catch |err| self.refresh(@errorName(err));
                return;
            },
            .clear_all => {
                self.showDataCleanup() catch |err| self.refresh(@errorName(err));
                return;
            },
            .clear_logs => {
                self.clearLogs() catch |err| self.refresh(if (err == error.LiveSessionActive) "请先结束活动会话" else @errorName(err));
                return;
            },
            .import_theme => {
                self.importTheme() catch |err| self.refresh(@errorName(err));
                return;
            },
            .notification_permission => {
                self.openNotificationPermission() catch |err| self.refresh(switch (err) {
                    error.AuthorizationRequestPending => "正在等待系统通知授权结果…",
                    error.NotificationUnavailable => "当前无法使用系统通知，请从 ZeroWork.app 启动。",
                    error.OpenNotificationSettingsFailed => "无法打开系统设置，请前往「系统设置 → 通知 → ZeroWork」允许通知。",
                    else => "系统通知授权请求失败，请重试。",
                });
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
            .credential_local, .credential_keychain => {
                self.showDecision(if (action == .credential_local) .credential_local else .credential_keychain) catch |err| self.refresh(@errorName(err));
                return;
            },
            .set_default_markdown => {
                const sys = @import("../platform/system_integration.zig");
                if (!sys.isBundledApp()) {
                    self.setSystemFeedback("请从 /Applications/ZeroWork.app 启动后再设置默认打开应用。");
                } else if (sys.setDefaultMarkdownApp()) {
                    self.setSystemFeedback("已将 ZeroWork 设为 Markdown 文档默认打开应用。");
                } else {
                    self.setSystemFeedback("设置默认应用失败，可在访达「显示简介 → 打开方式」中手动更改。");
                }
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
            .refresh_system_services => {
                const sys = @import("../platform/system_integration.zig");
                _ = sys.refreshServices();
                self.setSystemFeedback("已向系统重新注册应用并刷新访达服务菜单。");
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
            .open_services_settings => {
                const sys = @import("../platform/system_integration.zig");
                if (sys.openServicesSettings()) {
                    self.setSystemFeedback("已打开系统键盘设置，请在「键盘快捷键 → 服务」中确认勾选。");
                } else {
                    self.setSystemFeedback("无法打开系统设置，请手动前往「系统设置 → 键盘 → 键盘快捷键 → 服务」。");
                }
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
            .install_cli_tool => {
                const sys = @import("../platform/system_integration.zig");
                var buf: [1024]u8 = undefined;
                if (sys.installCli(&buf)) |installed| {
                    var msg_buf: [256]u8 = undefined;
                    const msg = if (std.mem.indexOf(u8, installed, "/.local/bin/") != null)
                        std.fmt.bufPrint(&msg_buf, "已安装：{s}（请确认 ~/.local/bin 已加入 PATH）。", .{installed}) catch "已安装命令行工具 zw。"
                    else
                        std.fmt.bufPrint(&msg_buf, "已安装命令行工具：{s}", .{installed}) catch "已安装命令行工具 zw。";
                    self.setSystemFeedback(msg);
                } else {
                    self.setSystemFeedback("无法安装命令行工具 zw，请检查 /usr/local/bin 或 ~/.local/bin 权限。");
                }
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
            .uninstall_cli_tool => {
                const sys = @import("../platform/system_integration.zig");
                if (sys.uninstallCli()) {
                    self.setSystemFeedback("已卸载命令行工具 zw，后续启动不会自动重新安装。");
                } else {
                    self.setSystemFeedback("卸载 zw 失败，请检查文件权限。");
                }
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
            .notes_backup_export => {
                self.openNotesBackupExport();
                return;
            },
            .notes_backup_import => {
                self.openNotesBackupImport();
                return;
            },
            .open_notes_backup => {
                self.openSettingsPage(settings_pages_mod.notes_index);
                return;
            },
            .mcp_copy_token, .mcp_rotate_token, .mcp_copy_client_config, .mcp_disconnect_all, .mcp_toggle_pause, .mcp_clear_audit => {
                self.handleMcpAction(action);
                self.pending_rebuild = true;
                self.cx.requestRedraw();
                return;
            },
        }
        if (action == .save) self.applyRuntimeSettings();
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    fn setSystemFeedback(self: *SettingsHost, msg: []const u8) void {
        const len = @min(msg.len, self.system_integration_feedback.len);
        @memcpy(self.system_integration_feedback[0..len], msg[0..len]);
        self.system_integration_feedback_len = len;
    }

    pub fn readSystemIntegrationSnapshot(raw: *anyopaque) settings_content_view.SystemIntegrationSnapshot {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const sys = @import("../platform/system_integration.zig");
        const Buffers = struct {
            var handler_name: [256]u8 = @splat(0);
            var cli_path: [1024]u8 = @splat(0);
        };
        const md = sys.markdownDefaultStatus(&Buffers.handler_name);
        const cli = sys.cliStatus(&Buffers.cli_path);
        const fb: ?[]const u8 = if (self.system_integration_feedback_len != 0)
            self.system_integration_feedback[0..self.system_integration_feedback_len]
        else
            null;
        return .{
            .bundled_app = sys.isBundledApp(),
            .markdown_is_default = md.is_default,
            .markdown_handler_name = md.handler_name,
            .cli_installed = cli != null,
            .cli_path = cli orelse "",
            .feedback = fb,
        };
    }

    pub fn handleMcpAction(self: *SettingsHost, action: settings_content_view.Action) void {
        const pw = Deps.processState().windows orelse {
            self.setSystemFeedback("MCP 服务未就绪。");
            return;
        };
        pw.performMcpSettingsAction(action, &self.system_integration_feedback, &self.system_integration_feedback_len);
    }

    pub fn readMcpServerSnapshot(raw: *anyopaque) settings_content_view.McpServerSnapshot {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const pw = Deps.processState().windows orelse return .{};
        const fb: ?[]const u8 = if (self.system_integration_feedback_len != 0)
            self.system_integration_feedback[0..self.system_integration_feedback_len]
        else
            null;
        return pw.mcpServerSnapshot(fb);
    }

    fn notesPluginRef() ?*@import("../plugins/notes/plugin.zig").Plugin {
        const pw = Deps.processState().windows orelse return null;
        return pw.notes_plugin;
    }

    fn scratchpadStoreRef() ?*@import("../plugins/notes/scratchpad_store.zig").ScratchpadStore {
        const pw = Deps.processState().windows orelse return null;
        const sp = pw.scratchpad orelse return null;
        return &sp.store;
    }

    pub fn readNotesBackupSnapshot(raw: *anyopaque) settings_content_view.NotesBackupSnapshot {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const plugin = notesPluginRef() orelse return .{ .busy = self.notes_backup_job != null };
        const store = plugin.openStore() catch return .{ .busy = self.notes_backup_job != null };
        var stats = NotesBackup.collectStats(self.allocator, store, scratchpadStoreRef()) catch return .{ .busy = self.notes_backup_job != null };
        defer stats.deinit(self.allocator);
        return .{
            .libraries = stats.libraries,
            .notes = stats.notes,
            .images = stats.images,
            .total_bytes = stats.total_bytes,
            .last_backup_at = stats.last_backup_at,
            .busy = self.notes_backup_job != null,
        };
    }

    fn ensureNotesBackupBubble(self: *SettingsHost) ?*NotesBackupBubble.View {
        if (self.notes_backup_bubble) |b| return b;
        const b = NotesBackupBubble.View.mount(self.cx, self.scope, .{
            .context = @ptrCast(self),
            .on_cancel = onNotesBackupCancel,
            .on_open_file = onNotesBackupOpenFile,
            .on_reveal_in_finder = onNotesBackupReveal,
            .on_choose_location = onNotesBackupChooseAgain,
            .on_retry = onNotesBackupChooseAgain,
            .on_dismiss = onNotesBackupDismiss,
        }) catch return null;
        self.notes_backup_bubble = b;
        return b;
    }

    fn ensureNotesBackupDialog(self: *SettingsHost) ?*NotesBackupDialog.View {
        if (self.notes_backup_dialog) |d| return d;
        const d = NotesBackupDialog.View.mount(self.cx, self.scope, .{
            .context = @ptrCast(self),
            .on_export_confirm = onNotesBackupExportConfirm,
            .on_import_confirm = onNotesBackupImportConfirm,
            .on_cancel = onNotesBackupDialogCancel,
            .overlay_owner = if (self.open) (self.card orelse self.panel) else null,
        }) catch return null;
        self.notes_backup_dialog = d;
        return d;
    }

    pub fn openNotesBackupExport(self: *SettingsHost) void {
        if (self.notes_backup_job != null or self.file_picker != null) return;
        const plugin = notesPluginRef() orelse return;
        const store = plugin.openStore() catch return;
        NotesBackup.checkUnsavedDrafts(if (plugin.documents) |*d| d else null) catch {
            if (self.ensureNotesBackupBubble()) |b| {
                b.showFailed("无法导出笔记备份", "", "存在未保存或保存失败的笔记草稿，请先保存后再导出");
            }
            return;
        };
        var stats = NotesBackup.collectStats(self.allocator, store, scratchpadStoreRef()) catch return;
        defer stats.deinit(self.allocator);
        const dialog = self.ensureNotesBackupDialog() orelse return;
        dialog.showExport(&stats) catch {};
    }

    pub fn openNotesBackupImport(self: *SettingsHost) void {
        if (self.notes_backup_job != null or self.file_picker != null) return;
        const sheet = FileSheet.begin(self.cx, .{
            .kind = .file,
            .title = "选择笔记备份包（.zwnotes / .zip）",
            .prompt = "选择",
        }) catch return;
        self.file_picker = .{ .sheet = sheet, .request = .notes_backup_import };
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn onNotesBackupExportConfirm(raw: *anyopaque, opts: NotesBackupDialog.ExportSubmit) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        self.notes_backup_selected_libs.clearRetainingCapacity();
        for (opts.selected_libraries) |id| self.notes_backup_selected_libs.append(self.allocator, id) catch {};
        self.notes_backup_export_opts = .{
            .selected_libraries = self.notes_backup_selected_libs.items,
            .include_versions = opts.include_versions,
            .include_scratchpad = opts.include_scratchpad,
            .include_deleted = opts.include_deleted,
        };
        var name_buf: [64]u8 = undefined;
        const filename = NotesBackup.defaultBackupFilename(self.io, &name_buf) catch "ZeroWork-Notes-Backup.zwnotes";
        const sheet = FileSheet.begin(self.cx, .{
            .kind = .save,
            .title = "导出笔记备份",
            .initial = filename,
        }) catch return;
        self.file_picker = .{ .sheet = sheet, .request = .notes_backup_export };
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn onNotesBackupImportConfirm(raw: *anyopaque, strategy: NotesBackup.ConflictStrategy) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.notes_backup_job != null) return;
        const preview = if (self.notes_backup_preview) |*p| p else return;
        const plugin = notesPluginRef() orelse return;
        const store = plugin.openStore() catch return;
        const job = self.allocator.create(NotesBackupJob) catch return;
        job.* = .{
            .kind = .import_commit,
            .allocator = self.allocator,
            .io = self.io,
            .archive_path = self.allocator.dupe(u8, preview.archive_path) catch {
                self.allocator.destroy(job);
                return;
            },
            .archive_name = self.allocator.dupe(u8, preview.archive_name) catch {
                self.allocator.free(job.archive_path);
                self.allocator.destroy(job);
                return;
            },
            .store = store,
            .scratchpad = scratchpadStoreRef(),
            .preview_in = preview,
            .strategy = strategy,
        };
        job.thread = std.Thread.spawn(.{}, NotesBackupJob.run, .{job}) catch {
            job.deinit();
            return;
        };
        self.notes_backup_job = job;
        if (self.ensureNotesBackupBubble()) |b| {
            b.showProgressTitled("正在导入笔记备份", job.archive_name, 10, "正在写入知识库与笔记…");
        }
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn onNotesBackupDialogCancel(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.notes_backup_job == null) {
            if (self.notes_backup_preview) |*p| {
                const plugin = notesPluginRef();
                const store = if (plugin) |pl| if (pl.store) |*s| s else null else null;
                p.deinit(store);
                self.notes_backup_preview = null;
            }
        }
    }

    fn onNotesBackupCancel(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.notes_backup_job) |job| job.cancel.store(true, .release);
    }

    fn onNotesBackupOpenFile(_: *anyopaque, path: []const u8) void {
        _ = @import("../platform/system_integration.zig").revealInFinder(path);
    }

    fn onNotesBackupReveal(_: *anyopaque, path: []const u8) void {
        _ = @import("../platform/system_integration.zig").revealInFinder(path);
    }

    fn onNotesBackupChooseAgain(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        self.openNotesBackupImport();
    }

    fn onNotesBackupDismiss(_: *anyopaque) void {}

    fn startNotesBackupExportJob(self: *SettingsHost, path: []const u8) void {
        if (self.notes_backup_job != null) return;
        const plugin = notesPluginRef() orelse return;
        const store = plugin.openStore() catch return;
        const job = self.allocator.create(NotesBackupJob) catch return;
        const copied_libs = self.allocator.dupe(@import("../plugins/notes/model.zig").LibraryId, self.notes_backup_selected_libs.items) catch {
            self.allocator.destroy(job);
            return;
        };
        var opts = self.notes_backup_export_opts;
        opts.selected_libraries = copied_libs;
        job.* = .{
            .kind = .export_archive,
            .allocator = self.allocator,
            .io = self.io,
            .archive_path = self.allocator.dupe(u8, path) catch {
                self.allocator.free(copied_libs);
                self.allocator.destroy(job);
                return;
            },
            .archive_name = self.allocator.dupe(u8, std.fs.path.basename(path)) catch {
                self.allocator.free(copied_libs);
                self.allocator.free(job.archive_path);
                self.allocator.destroy(job);
                return;
            },
            .store = store,
            .scratchpad = scratchpadStoreRef(),
            .export_opts = opts,
            .selected_libs = copied_libs,
        };
        job.thread = std.Thread.spawn(.{}, NotesBackupJob.run, .{job}) catch {
            job.deinit();
            return;
        };
        self.notes_backup_job = job;
        if (self.ensureNotesBackupBubble()) |b| {
            b.showProgressTitled("正在导出笔记备份", job.archive_name, 5, "正在收集知识库与笔记…");
        }
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    fn startNotesBackupInspectJob(self: *SettingsHost, path: []const u8) void {
        if (self.notes_backup_job != null) return;
        const plugin = notesPluginRef() orelse return;
        const store = plugin.openStore() catch return;
        if (self.notes_backup_preview) |*p| {
            p.deinit(store);
            self.notes_backup_preview = null;
        }
        const job = self.allocator.create(NotesBackupJob) catch return;
        job.* = .{
            .kind = .inspect_archive,
            .allocator = self.allocator,
            .io = self.io,
            .archive_path = self.allocator.dupe(u8, path) catch {
                self.allocator.destroy(job);
                return;
            },
            .archive_name = self.allocator.dupe(u8, std.fs.path.basename(path)) catch {
                self.allocator.free(job.archive_path);
                self.allocator.destroy(job);
                return;
            },
            .store = store,
            .scratchpad = scratchpadStoreRef(),
        };
        job.thread = std.Thread.spawn(.{}, NotesBackupJob.run, .{job}) catch {
            job.deinit();
            return;
        };
        self.notes_backup_job = job;
        if (self.ensureNotesBackupBubble()) |b| {
            b.showProgressTitled("正在校验备份包", job.archive_name, 20, "正在解包并校验 SHA-256…");
        }
        self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
    }

    pub fn pollNotesBackupJob(self: *SettingsHost) void {
        const job = self.notes_backup_job orelse return;
        if (!job.done.load(.acquire)) {
            if (self.notes_backup_bubble) |b| {
                var stage_buf: [128]u8 = undefined;
                var stage: []const u8 = "正在处理…";
                if (job.mutex.tryLock()) {
                    defer job.mutex.unlock(self.io);
                    if (job.phase_len > 0) {
                        @memcpy(stage_buf[0..job.phase_len], job.phase[0..job.phase_len]);
                        stage = stage_buf[0..job.phase_len];
                    }
                }
                const title = switch (job.kind) {
                    .export_archive => "正在导出笔记备份",
                    .inspect_archive => "正在校验备份包",
                    .import_commit => "正在导入笔记备份",
                };
                b.showProgressTitled(title, job.archive_name, job.percent.load(.acquire), stage);
            }
            self.cx.scheduleRedrawAfterNs(60 * std.time.ns_per_ms);
            return;
        }
        self.notes_backup_job = null;
        if (job.thread) |t| {
            t.join();
            job.thread = null;
        }
        const bubble = self.ensureNotesBackupBubble();
        if (job.err) |err| {
            if (job.kind == .import_commit) {
                if (self.notes_backup_preview) |*p| {
                    p.deinit(job.store);
                    self.notes_backup_preview = null;
                }
            }
            const title = if (job.kind == .export_archive) "笔记备份导出失败" else "无法导入备份包";
            const msg: []const u8 = switch (err) {
                error.BackupCancelled => "操作已取消",
                error.ExportPrivateDestination => "不能导出到应用私有数据目录内部",
                error.BackupChecksumMismatch, error.ManifestMismatch, error.InvalidAssetDigest => "文件校验失败，备份包可能已损坏或被修改",
                error.EncryptedBackupUnsupported => "暂不支持导入加密压缩包",
                error.UnsafeBackupEntry => "备份包包含不安全的路径或链接条目",
                error.InvalidBackupArchive, error.MissingBackupManifest, error.InvalidBackupManifest => "备份包格式无效或缺少清单文件",
                error.UnsupportedBackupVersion => "备份包版本不受支持",
                else => @errorName(err),
            };
            if (bubble) |b| b.showFailed(title, job.archive_name, msg);
            job.deinit();
            self.pending_rebuild = true;
            self.cx.requestRedraw();
            return;
        }

        switch (job.kind) {
            .export_archive => {
                const res = job.export_res.?;
                var meta_buf: [128]u8 = undefined;
                const meta = std.fmt.bufPrint(&meta_buf, "{d} 个知识库 · {d} 篇笔记 · {d} 张图片", .{ res.libraries, res.notes, res.images }) catch "导出完成";
                if (bubble) |b| b.showDone("笔记备份已导出", job.archive_name, meta, false, job.archive_path);
            },
            .inspect_archive => {
                if (bubble) |b| b.hide();
                self.notes_backup_preview = job.preview_out;
                job.preview_out = null;
                if (self.ensureNotesBackupDialog()) |d| {
                    d.showImport(&self.notes_backup_preview.?) catch {};
                }
            },
            .import_commit => {
                const res = job.import_res.?;
                if (self.notes_backup_preview) |*p| {
                    p.deinit(job.store);
                    self.notes_backup_preview = null;
                }
                var meta_buf: [128]u8 = undefined;
                const meta = std.fmt.bufPrint(&meta_buf, "新增 {d} 篇 · 另存副本 {d} 篇 · 覆盖 {d} 篇 · 跳过 {d} 篇", .{
                    res.added_notes,
                    res.copied_notes,
                    res.overwritten_notes,
                    res.skipped_notes,
                }) catch "导入完成";
                if (bubble) |b| b.showDone("笔记备份已导入", job.archive_name, meta, false, "");
            },
        }
        job.deinit();
        self.pending_rebuild = true;
        self.cx.requestRedraw();
    }

    pub fn openNotificationPermission(self: *SettingsHost) !void {
        const notifications = Deps.processState().notifications orelse return error.NotificationUnavailable;
        if (!notifications.driver.capabilities.system_notifications) return error.NotificationUnavailable;
        const settings = notifications.driver.settings orelse {
            try notifications.refreshAuthorization();
            self.refresh("正在查询系统通知授权…");
            return;
        };
        if (settings.authorization == .not_determined) {
            const window = self.notification_window orelse return error.NotificationWindowClosed;
            try notifications.requestAuthorization(window);
            self.refresh("正在等待系统通知授权结果…");
            return;
        }
        if (settings.authorization == .unavailable) return error.NotificationUnavailable;
        var result = try std.process.run(self.allocator, self.io, .{
            .argv = &.{ "/usr/bin/open", "x-apple.systempreferences:com.apple.preference.notifications?id=com.zerowork.app" },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.OpenNotificationSettingsFailed;
        self.refresh("已打开系统通知设置，请允许 ZeroWork 通知。");
    }

    pub fn dataDirectory(self: *SettingsHost) []const u8 {
        return std.fs.path.dirname(self.runtime.path) orelse ".";
    }

    pub fn importTheme(self: *SettingsHost) !void {
        if (self.busy()) return error.AppearanceBusy;
        const request = try self.controller.requestThemeImport();
        appearanceCommand(self, .{ .pick_theme = request });
    }

    /// Reveal the resolved user-data directory using the platform's normal
    /// file manager.  The settings value is the actual runtime path, so this
    /// action never opens a guessed or hard-coded HOME location.
    pub fn openConfigDirectory(self: *SettingsHost) !void {
        const directory = self.dataDirectory();
        const argv = [_][]const u8{ "open", directory };
        var result = try std.process.run(self.allocator, self.io, .{
            .argv = &argv,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) return error.OpenConfigDirectoryFailed;
        self.refresh("已打开配置目录");
    }

    /// Capture the bounded original files before opening the destination
    /// sheet so later output and rotation do not expand the export.
    pub fn exportLogs(self: *SettingsHost) !void {
        const Export = @import("../host/diagnostic_export.zig");
        const Sequence = struct {
            var next: u64 = 1;
        };
        if (self.file_picker != null) return error.FileSheetUnavailable;
        if (Sequence.next == 0) return error.DiagnosticOperationExhausted;
        const operation_id = Sequence.next;
        Sequence.next = if (Sequence.next == std.math.maxInt(u64)) 0 else Sequence.next + 1;
        var capture_failure: Export.Failure = .{};
        var plan = Export.Plan.capture(self.allocator, self.io, self.dataDirectory(), .{ .operation_id = operation_id, .failure = &capture_failure, .diagnostic_directory = if (Deps.processState().windows) |process| process.data_paths.diagnostic_directory else null }) catch |err| {
            if (err == error.NoDiagnosticLogs) {
                self.refresh("暂无可导出的诊断日志");
                return;
            }
            var message: [240]u8 = undefined;
            self.refresh(std.fmt.bufPrint(&message, "读取诊断日志失败 · {s} · {s}", .{ capture_failure.sourceName(), @errorName(err) }) catch "读取诊断日志失败");
            return;
        };
        errdefer plan.deinit();
        const filename = "zerowork-diagnostics.tar.gz";
        const sheet = try FileSheet.begin(self.cx, .{ .kind = .save, .title = filename, .initial = filename });
        self.file_picker = .{ .sheet = sheet, .request = .{ .diagnostics = plan } };
        self.cx.requestRedraw();
    }

    pub fn finishDiagnosticExport(self: *SettingsHost, plan: *@import("../host/diagnostic_export.zig").Plan, target: []const u8) void {
        plan.write(target, .{}) catch |err| {
            var message: [240]u8 = undefined;
            const phase = if (plan.failure.stage == .publish) "发布诊断日志失败" else "写入诊断日志失败";
            self.refresh(std.fmt.bufPrint(&message, "{s} · {s} · {s}", .{ phase, plan.failure.sourceName(), @errorName(err) }) catch phase);
            return;
        };
        self.refresh("应用诊断日志已导出");
    }

    /// Rechecked at dispatch across every process-owned window and resource domain.
    pub fn dataCleanupBlocked(self: *SettingsHost) ?[]const u8 {
        if (credential_store.isConverting() or credential_store.startupPending()) return "请等待凭据操作完成";
        if (self.hasActiveCleanupSessions()) return "请先结束所有窗口的活动会话与后台连接";
        const process = Deps.processState().windows orelse return "应用尚未准备好，请稍后重试";
        if (process.ai_history_thread != null) return "请等待 AI 会话历史索引完成";
        if (process.data_cleanup_owner) |owner| if (owner != self) return "另一窗口正在清除应用数据";
        if (process.pending.items.len != 0) return "请等待新窗口创建完成";
        if (process.domain.tasks) |tasks| {
            for (0..tasks.manager.count()) |index| if (tasks.manager.progressAt(index)) |job| {
                switch (job.state) {
                    .succeeded, .failed, .cancelled => if (job.job_cleanup != .released) return "请等待传输资源释放",
                    else => return "请先结束全部传输任务",
                }
            };
            for (tasks.auxiliary_connections.items) |connection| if (!connection.released) return "请先结束后台传输连接";
            for (tasks.retained_connections.items) |connection| if (!connection.released) return "请先结束后台传输连接";
            for (tasks.shared_connections.items) |connection| if (!connection.released) return "请先结束共享传输连接";
        }
        for (process.runtime.windows.items) |managed| {
            const root = managed.app.cx.root orelse continue;
            const nav: *Deps.AppNavHost = @ptrCast(@alignCast(root.behavior.events.capture_context orelse continue));
            if (nav.native_close_pending) return "请等待窗口关闭完成";
            if (nav.hosts_import_picker != null) return "请先完成主机配置导入";
            if (nav.menu_host) |menu| if (menu.export_picker != null) return "请先完成会话日志导出";
            if (@import("../ui/session_export_jobs.zig").Manager.forCx(managed.app.cx)) |exports| {
                if (exports.picker != null or exports.job != null) return "请先完成会话日志导出";
            }
            if (nav.settings) |settings| {
                if (settings.busy() or settings.installation != null or settings.file_picker != null) return "请先完成设置资源操作";
                if (settings.record_cleanup) |*operation| if (operation.running) return "正在清理会话记录";
            }
            if (nav.wizard_host) |wizard| if (wizard.probe_controller.jobs.items.len != 0) return "请先结束连接测试";
            if (nav.ai) |ai| {
                if (ai.execution().thread_state.load(.acquire) != 0 or ai.model_discovery.busy() or ai.attachment_picker != null or ai.attachment_readers.items.len != 0 or ai.image_readers.items.len != 0 or (if (ai.transcript_images) |store| store.busy() else false)) return "请先结束 AI 请求与文件读取";
            }
        }
        return null;
    }

    pub fn showDataCleanup(self: *SettingsHost) !void {
        if (Deps.processState().windows) |process| if (process.data_cleanup_owner != null) return error.CleanupAlreadyRunning;
        if (self.data_cleanup_view == null) self.data_cleanup_view = try DataCleanupView.View.mount(self.cx, self.scope, .{ .context = self, .action = dataCleanupAction, .overlay_owner = self.card orelse self.panel });
        self.rememberScroll();
        const focused = if (self.mounted_page) |page| findSettingsTestId(page.root, "settings.data.clear_all") else self.cx.focus_manager.getFocused();
        self.data_cleanup_origin = .{ .draft_id = self.controller.draft_id, .page = self.mounted_page_index, .scroll = self.mountedScrollOffset().*, .focus = if (focused) |node| self.cx.node_registry.handleFor(node) else null };
        const view = self.data_cleanup_view.?;
        if (self.record_cleanup_material) |material| try material.isolate(self.scope, view.dialog);
        try view.showConfirmation();
        try view.setBlocked(self.dataCleanupBlocked());
    }

    pub fn dataCleanupAction(raw: *anyopaque, action: DataCleanupView.Action) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const process = Deps.processState().windows orelse return;
        switch (action) {
            .dismiss => {
                // After destructive work starts, returning to editable stale
                // snapshots would recreate data. Failure dismissal only exits.
                if (process.data_cleanup_owner != null) {
                    process.data_cleanup_exit = true;
                    return;
                }
                const origin = self.data_cleanup_origin orelse return;
                self.data_cleanup_origin = null;
                if (!self.open or origin.draft_id != self.controller.draft_id or origin.page != self.mounted_page_index) return;
                self.mountedScrollOffset().* = origin.scroll;
                if (self.mounted_page) |page| {
                    ui.widgets.scroll_area.setScrollY(page.scroll_state, page.scroll_content, origin.scroll);
                    if (self.cx.node_registry.resolve(origin.focus, null)) |node| self.cx.setFocus(node);
                }
                self.cx.requestRedraw();
            },
            .confirm, .retry => {
                const origin = self.data_cleanup_origin orelse return;
                if (!self.open or origin.draft_id != self.controller.draft_id) return;
                if (self.dataCleanupBlocked()) |reason| {
                    if (self.data_cleanup_view) |view| view.setBlocked(reason) catch {};
                    return;
                }
                process.data_cleanup_owner = self;
                process.data_cleanup_pending = true;
                if (self.data_cleanup_view) |view| view.updateWorking() catch {};
                self.cx.requestRedraw();
            },
        }
    }

    pub fn requireCleanupReceipt(receipt: anytype, awaiting: *bool) !void {
        switch (receipt) {
            .released => {},
            .awaiting => awaiting.* = true,
            .unknown => return error.CleanupResourcesUnknown,
        }
    }

    /// Idle controllers can still own an asynchronous native file worker.
    /// Drain its real shutdown receipt before removing any persistent data.
    pub fn quiesceDataWriters(_: *SettingsHost, process: *Deps.ProcessWindows) !void {
        const deadline = @import("../platform/realtime.zig").monotonicNs() + 5 * std.time.ns_per_s;
        while (true) {
            var awaiting = false;
            for (process.runtime.windows.items) |managed| {
                const root = managed.app.cx.root orelse continue;
                const nav: *Deps.AppNavHost = @ptrCast(@alignCast(root.behavior.events.capture_context orelse continue));
                if (nav.ai) |ai| if (ai.remote_picker) |picker| if (!picker.shutdown()) {
                    awaiting = true;
                };
                if (nav.file_application) |files| try requireCleanupReceipt(files.shutdownStep(), &awaiting);
                if (nav.application_host) |host| _ = try host.safeTick();
            }
            try requireCleanupReceipt(process.domain.local_adapter.shutdownStep(), &awaiting);
            if (process.domain.tasks) |tasks| try requireCleanupReceipt(tasks.shutdownStep(), &awaiting);
            if (process.domain.backgrounds) |backgrounds| try requireCleanupReceipt(backgrounds.shutdownStep(), &awaiting);
            if (!awaiting) return;
            if (@import("../platform/realtime.zig").monotonicNs() >= deadline) return error.CleanupResourcesNotReleased;
            var unused: [1]std.c.pollfd = undefined;
            _ = std.c.poll(&unused, 0, 2);
        }
    }

    /// Runs between native ticks after the confirmation frame, with all writers idle.
    pub fn performDataCleanup(self: *SettingsHost) void {
        const process = Deps.processState().windows orelse return;
        if (self.dataCleanupBlocked()) |reason| {
            process.data_cleanup_owner = null;
            if (self.data_cleanup_view) |view| {
                view.showConfirmation() catch {};
                view.setBlocked(reason) catch {};
            }
            return;
        }
        // A slow log syscall retains its own writer. Poll the real close
        // receipt before erasing directories; never join it on the UI thread.
        if (applog.shutdownStep() != .released) {
            process.data_cleanup_pending = true;
            self.cx.scheduleRedrawAfterNs(16 * std.time.ns_per_ms);
            return;
        }
        self.quiesceDataWriters(process) catch |err| {
            self.dataCleanupFailure("后台资源", err);
            return;
        };
        @import("../config/data_lifecycle.zig").beginReset(self.io, process.data_paths) catch |err| {
            self.dataCleanupFailure("清除标记", err);
            return;
        };
        @import("../config/credential_store.zig").eraseScope() catch |err| {
            self.dataCleanupFailure("凭据存储", err);
            return;
        };
        const report = @import("../config/data_lifecycle.zig").eraseOwned(self.io, process.data_paths) catch |err| {
            self.dataCleanupFailure("应用目录", err);
            return;
        };
        for (report.items[0..report.count]) |item| if (item.failure) |err| {
            self.dataCleanupFailure(switch (item.area) {
                .data => "应用数据",
                .cache => "缓存",
                .diagnostic => "诊断日志",
                .legacy => "旧数据",
            }, err);
            return;
        };
        process.data_cleanup_exit = true;
    }

    pub fn dataCleanupFailure(self: *SettingsHost, area: []const u8, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{s}清除失败：{s}。部分内容可能已删除；可重试或退出，应用不会继续保存配置。", .{ area, @errorName(err) }) catch "清除未完成，请重试或退出应用。";
        if (self.data_cleanup_view) |view| {
            view.showFailure(message, true) catch {};
            view.cancel_label.setTextContent(self.allocator, "退出应用") catch {};
        }
        self.cx.requestRedraw();
    }

    pub fn clearLogs(self: *SettingsHost) !void {
        try RecordCleanup.requireIdle(self.hasActiveCleanupSessions());
        if (self.record_cleanup) |*operation| if (operation.running) return error.CleanupAlreadyRunning;
        if (self.record_cleanup_view == null) self.record_cleanup_view = try RecordCleanupView.View.mount(self.cx, self.scope, .{ .context = self, .action = recordCleanupAction, .overlay_owner = self.card orelse self.panel });
        self.rememberScroll();
        const focused = if (self.mounted_page) |page| findSettingsTestId(page.root, "settings.data.clear_logs") else self.cx.focus_manager.getFocused();
        self.record_cleanup_origin = .{ .draft_id = self.controller.draft_id, .page = self.mounted_page_index, .scroll = self.mountedScrollOffset().*, .focus = if (focused) |node| self.cx.node_registry.handleFor(node) else null };
        const view = self.record_cleanup_view.?;
        if (self.record_cleanup_material) |material| try material.isolate(self.scope, view.dialog);
        if (self.record_cleanup) |*operation| {
            if (operation.progress().failed != 0) {
                try self.updateRecordCleanup();
                view.showResult();
                return;
            }
        }
        // No enumeration or file mutation occurs before explicit confirmation.
        try view.showConfirmation();
    }

    pub fn hasActiveCleanupSessions(self: *SettingsHost) bool {
        if (self.application_host) |host| {
            for (host.sessions.sessions.items) |entry| switch (entry.state) {
                .closed => {},
                .ended, .failed => if (entry.create_cleanup != .released) return true,
                .creating, .ready, .attached, .closing, .cleanup_unknown => return true,
            };
        } else if (self.workspace) |workspace| {
            for (workspace.tabs.items) |tab| if (!tab.archived) return true;
        }
        return false;
    }

    pub fn recordCleanupAction(raw: *anyopaque, action: RecordCleanupView.Action) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        switch (action) {
            .dismiss => self.restoreCleanupOrigin(),
            .confirm, .retry => self.startRecordCleanup(action == .retry) catch |err| {
                if (self.record_cleanup_view) |view| view.showProblem(err);
                self.refresh(if (err == error.LiveSessionActive) "请先结束活动会话" else @errorName(err));
            },
        }
    }

    pub fn startRecordCleanup(self: *SettingsHost, retry: bool) !void {
        const origin = self.record_cleanup_origin orelse return error.CleanupConfirmationExpired;
        if (origin.draft_id != self.controller.draft_id or !self.open) return error.CleanupConfirmationExpired;
        try RecordCleanup.requireIdle(self.hasActiveCleanupSessions());
        if (self.record_cleanup) |*operation| {
            if (operation.running) return error.CleanupAlreadyRunning;
            if (retry and operation.progress().failed != 0) {
                try operation.retryFailed(false);
                try self.updateRecordCleanup();
                return;
            }
        }
        self.releaseRecordCleanup();
        const directory = try std.Io.Dir.cwd().openDir(self.io, self.dataDirectory(), .{ .follow_symlinks = false });
        errdefer directory.close(self.io);
        var operation = try RecordCleanup.Controller.freeze(self.allocator, self.io, directory, self.hasActiveCleanupSessions());
        errdefer operation.deinit();
        try operation.begin(self.hasActiveCleanupSessions());
        self.record_cleanup_dir = directory;
        self.record_cleanup = operation;
        self.updateRecordCleanup() catch |err| self.refresh(@errorName(err));
        self.cx.requestRedraw();
    }

    pub fn pollRecordCleanup(self: *SettingsHost) void {
        const operation = if (self.record_cleanup) |*value| value else return;
        if (!operation.running) return;
        _ = operation.step(self.hasActiveCleanupSessions()) catch |err| {
            if (self.record_cleanup_view) |view| view.showProblem(err);
            operation.running = false;
            return;
        };
        self.updateRecordCleanup() catch |err| self.refresh(@errorName(err));
        self.cx.requestRedraw();
    }

    pub fn updateRecordCleanup(self: *SettingsHost) !void {
        const operation = if (self.record_cleanup) |*value| value else return;
        const progress = operation.progress();
        var index_missing = false;
        for (operation.records.items) |record| if (record.state == .failed and record.key != null and record.files.items.len != 0) {
            var all_removed = true;
            for (record.files.items) |file| all_removed = all_removed and file.removed;
            index_missing = index_missing or all_removed;
        };
        if (self.record_cleanup_view) |view| try view.update(progress, operation.firstFailure(), index_missing);
        var buffer: [128]u8 = undefined;
        self.refresh(try std.fmt.bufPrint(&buffer, "已清理 {d} 项 · 失败 {d} 项{s}", .{ progress.deleted, progress.failed, if (progress.done()) "" else " · 处理中" }));
    }

    pub fn restoreCleanupOrigin(self: *SettingsHost) void {
        const origin = self.record_cleanup_origin orelse return;
        self.record_cleanup_origin = null;
        if (!self.open or origin.draft_id != self.controller.draft_id or origin.page != self.mounted_page_index) return;
        self.mountedScrollOffset().* = origin.scroll;
        if (self.mounted_page) |page| {
            ui.widgets.scroll_area.setScrollY(page.scroll_state, page.scroll_content, origin.scroll);
            const target = self.cx.node_registry.resolve(origin.focus, null) orelse findSettingsTestId(page.root, "settings.data.clear_logs");
            if (target) |node| self.cx.setFocus(node);
        }
        self.cx.requestRedraw();
    }

    pub fn findSettingsTestId(node: *ui.Node, id: []const u8) ?*ui.Node {
        if (node.meta.ownership.meta.test_id) |actual| if (std.mem.eql(u8, actual, id)) return node;
        for (node.children.items) |child| if (findSettingsTestId(child, id)) |found| return found;
        return null;
    }

    pub fn releaseRecordCleanup(self: *SettingsHost) void {
        if (self.record_cleanup) |*operation| operation.deinit();
        self.record_cleanup = null;
        if (self.record_cleanup_dir) |directory| directory.close(self.io);
        self.record_cleanup_dir = null;
    }

    pub fn contentActionState(raw: *anyopaque, action: settings_content_view.Action) settings_content_view.ActionState {
        if (action == .credential_local or action == .credential_keychain) {
            if (credential_store.isConverting()) return .{ .enabled = false, .reason = "正在转换凭据" };
            return .{};
        }
        if (action != .clear_logs and action != .clear_all) return .{};
        if (action == .clear_all) {
            const self: *SettingsHost = @ptrCast(@alignCast(raw));
            if (self.dataCleanupBlocked()) |reason| return .{ .enabled = false, .reason = reason };
            return .{};
        }
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.record_cleanup) |*operation| if (operation.running) return .{ .enabled = false, .reason = "正在清理会话记录" };
        if (self.hasActiveCleanupSessions()) return .{ .enabled = false, .reason = "请先结束活动会话" };
        return .{};
    }

    pub fn mountExtensions(raw: *anyopaque, cx: *ui.Cx, scope: *ui.Scope) !*ui.Node {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const view = try @import("../config/ai_extensions_settings.zig").View.mount(cx, scope, &self.controller, self.dataDirectory(), .{ .context = raw, .changed = providersChanged });
        self.extensions_view = view;
        return view.root;
    }
    pub fn mountProviders(raw: *anyopaque, cx: *ui.Cx, scope: *ui.Scope) !*ui.Node {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const providers = try @import("../config/ai_provider_settings.zig").ProviderView.mountWithHooks(cx, scope, &self.controller, .{ .context = raw, .changed = providersChanged, .overlay_owner = self.card orelse self.panel, .header_accessory = self.header_accessory });
        self.providers = providers;
        if (self.pending_ai_problem) |address| {
            self.pending_ai_problem = null;
            providers.revealProblem(address);
        }
        return providers.root;
    }

    pub fn providersChanged(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.controller.validationProblem() == null) if (Deps.processState().notifications) |notifications| if (self.notification_window) |window| notifications.resolveOperationErrors(window, "偏好设置");
        if (self.mounted_page) |page| page.refreshFooter();
        self.cx.requestRedraw();
    }

    pub fn discoveredSettingsAi(raw: *anyopaque) @import("../config/config.zig").Ai {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        return if (self.ai_host) |host| host.effectiveAi() else self.runtime.value.ai;
    }

    pub fn mountProviderAction(raw: *anyopaque, cx: *ui.Cx, scope: *ui.Scope) !*ui.Node {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        const providers = self.providers orelse return error.ProviderViewUnavailable;
        return providers.mountAddProviderAction(scope, cx);
    }

    pub fn requestContentEdit(raw: *anyopaque, key: settings_content_view.Key, anchor: *ui.Node) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        self.dismissPicker();
        const page_scope = self.content_scope orelse return;
        if (std.mem.eql(u8, key.section, "keys")) {
            self.recorded_keys = self.controller.model.value.keys;
            const recorder = @import("../config/keybinding_picker.zig").mount(self.cx, page_scope, self.card orelse self.panel, anchor, &self.recorded_keys, key.key, .{
                .context = raw,
                .changed = recordedKeysChanged,
                .dismiss = dismissPickerCallback,
            }) catch return;
            self.picker = recorder.root;
            self.keybinding_recorder = recorder;
            self.recording = true;
            if (!recorder.portaled and recorder.root.parent == null) {
                self.picker_nodes.append(self.allocator, recorder.root) catch return;
                (self.card orelse self.panel).appendChild(self.allocator, recorder.root) catch return;
            }
            recorder.focus();
            return;
        }
        const picker = @import("../config/settings_picker.zig").mount(self.cx, page_scope, self.card orelse self.panel, anchor, &self.controller, key, .{
            .context = raw,
            .committed = contentChanged,
            .dismiss = dismissPickerCallback,
            .choose_directory = chooseSettingsDirectory,
        }) catch |err| {
            if (err != error.NativeDirectoryPickerDelegated) self.refresh(@errorName(err));
            return;
        };
        self.picker = picker.root;
        self.picker_nodes.append(self.allocator, picker.root) catch return;
        (self.card orelse self.panel).appendChild(self.allocator, picker.root) catch return;
        self.cx.requestRedraw();
    }

    pub fn dismissPicker(self: *SettingsHost) void {
        if (self.keybinding_recorder) |recorder| {
            recorder.close();
            self.keybinding_recorder = null;
        } else if (self.picker) |picker| picker.setDisplay(.none);
        self.picker = null;
        self.recording = false;
    }

    pub fn recordedKeysChanged(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        self.controller.editKeys(self.recorded_keys) catch return;
        self.pending_rebuild = true;
    }

    pub fn dismissPickerCallback(raw: *anyopaque) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        self.dismissPicker();
    }

    pub fn chooseSettingsDirectory(raw: *anyopaque, controller: *SettingsController, key: settings_content_view.Key) void {
        const self: *SettingsHost = @ptrCast(@alignCast(raw));
        if (self.file_picker != null) return;
        const sheet = FileSheet.begin(self.cx, .{ .kind = .folder, .title = "选择默认下载目录" }) catch |err| {
            self.refresh(@errorName(err));
            return;
        };
        self.file_picker = .{ .sheet = sheet, .request = .{ .directory = .{ .draft_id = controller.draft_id, .key = key } } };
        self.cx.requestRedraw();
    }

    pub fn pollFilePicker(self: *SettingsHost) !void {
        var picker = self.file_picker orelse return;
        const count = picker.sheet.count() orelse {
            self.cx.scheduleRedrawAfterNs(50 * std.time.ns_per_ms);
            return;
        };
        self.file_picker = null;
        defer picker.deinit();
        if (count == 0) return;
        var buffer: [4096]u8 = undefined;
        const path = try picker.sheet.path(0, &buffer);
        switch (picker.request) {
            .diagnostics => |*plan| self.finishDiagnosticExport(plan, path),
            .notes_backup_export => self.startNotesBackupExportJob(path),
            .notes_backup_import => self.startNotesBackupInspectJob(path),
            .directory => |request| {
                if (!self.open or request.draft_id != self.controller.draft_id or self.controller.state() == .saving) return;
                try self.controller.editKey(request.key.section, request.key.key, .{ .text = path });
                self.pending_rebuild = true;
                self.cx.requestRedraw();
            },
        }
    }

    pub fn rebuildLegacyContent(self: *SettingsHost) !void {
        const p = ws.Palette.fromTheme();
        const model = &self.controller.model;
        const page = model.page();

        // Header: page title + description.
        try self.content.appendChild(self.cx.allocator, try ui.text(self.cx, page.name, .{ .font_size = 13, .font_weight = 700, .color = p.fg }));
        try self.content.appendChild(self.cx.allocator, try ui.text(self.cx, page.description, .{ .font_size = 11, .color = p.fg_muted }));

        // Rows: one per settings key of this page — mockup .row spec:
        // min-h 38, 8px 纵向 padding；.rn 标签列（.t 12.5·500
        // + .d 10 fg3），右侧控件列。
        var key_buffer: [16]settings_pages_mod.ConfigKey = undefined;
        const page_keys = model.pageKeys(&key_buffer);
        for (page_keys) |key| {
            const row = try ui.box(self.cx, .{
                .width = .fill(),
                .direction = .row,
                .align_items = .center,
                .gap = 12,
                .padding = .{ .left = 0, .right = 0, .top = 8, .bottom = 8 },
            }, .{});
            // zenit flex 只是权重：主轴撑满必须显式 .width = .fill()。
            const labels = try ui.box(self.cx, .{ .direction = .column, .gap = 1, .flex = 1, .width = .fill(), .min_width = 0 }, .{});
            try labels.appendChild(self.cx.allocator, try ui.text(self.cx, key.key, .{ .font_size = 12.5, .font_weight = 500, .color = p.fg }));
            try labels.appendChild(self.cx.allocator, try ui.text(self.cx, key.section, .{ .font_size = 10, .color = p.fg_muted }));
            try row.appendChild(self.cx.allocator, labels);
            try row.appendChild(self.cx.allocator, try self.valueControl(key));
            try self.content.appendChild(self.cx.allocator, row);
        }

        self.cx.requestRedraw();
    }

    /// Builds the value control for one key: Inputs for text/number values,
    /// a toggle button for booleans.
    pub fn valueControl(self: *SettingsHost, key: settings_pages_mod.ConfigKey) !*ui.Node {
        const p = ws.Palette.fromTheme();
        const value = settings_values_mod.read(self.controller.model.value, key.section, key.key) orelse
            return ui.text(self.cx, "—", .{ .font_size = 11, .color = p.fg_muted });
        const click = try self.cx.allocator.create(SettingsEditCell);
        click.* = .{ .host = self, .key = key };
        switch (value) {
            .text, .unsigned, .decimal => {
                var initial_buffer: [128]u8 = undefined;
                var writer = std.Io.Writer.fixed(&initial_buffer);
                switch (value) {
                    .text => |text| writer.print("{s}", .{text}) catch {},
                    .unsigned => |number| writer.print("{d}", .{number}) catch {},
                    .decimal => |number| writer.print("{d}", .{number}) catch {},
                    else => {},
                }
                return design.input(self.cx, self.scope, .{
                    .value = writer.buffered(),
                    .placeholder = key.key,
                    .on_change = self.cx.on(SettingsEditCell, click, SettingsEditCell.onChange),
                }, .{});
            },
            .boolean => |enabled| {
                const ControlVariant = @import("ui").widgets.ControlVariant;
                const btn = try ui.widgets.Button(.{
                    .label = if (enabled) "已开启" else "已关闭",
                    .variant = if (enabled) ControlVariant.primary else ControlVariant.secondary,
                }).mount(self.scope, self.cx);
                btn.behavior.events.on_click = .{ .callback = onSettingsToggleClick, .context = @ptrCast(click) };
                return btn;
            },
        }
    }

    pub fn cleanup(self: *SettingsHost) void {
        if (self.notes_backup_job) |job| {
            job.deinit();
            self.notes_backup_job = null;
        }
        if (self.notes_backup_preview) |*p| {
            const store = if (notesPluginRef()) |pl| if (pl.store) |*s| s else null else null;
            p.deinit(store);
            self.notes_backup_preview = null;
        }
        self.notes_backup_selected_libs.deinit(self.allocator);
        if (self.notes_backup_last_path) |lp| self.allocator.free(lp);
        if (self.file_picker) |*picker| picker.deinit();
        self.releaseRecordCleanup();
        if (self.appearance_initialized) {
            self.background_rotation.deinit();
            self.resource_worker.?.shutdown(&self.registry) catch |err| {
                applog.warn(.ui, "appearance worker shutdown failed: {s}", .{@errorName(err)});
                if (self.resource_worker.?.takeInstallation()) |value| {
                    var failed = value;
                    failed.deinit();
                }
            };
            if (self.installation) |*receipt| {
                self.resource_worker.?.abortInstallation(receipt) catch |err| {
                    applog.warn(.ui, "appearance installation cleanup could not start: {s}", .{@errorName(err)});
                    receipt.deinit();
                };
                self.installation = null;
            }
            self.resource_worker.?.shutdown(&self.registry) catch |err| {
                applog.warn(.ui, "appearance installation cleanup failed: {s}", .{@errorName(err)});
                if (self.resource_worker.?.takeInstallation()) |value| {
                    var failed = value;
                    failed.deinit();
                }
            };
            self.resource_worker.?.deinit();
            if (self.font_result) |*font| font.deinit(self.allocator);
            if (self.pending_texture) |*texture| texture.deinit();
            if (self.draft_texture) |*texture| texture.deinit();
            if (self.committed_texture) |*texture| texture.deinit();
            if (self.retiring_texture) |*texture| texture.deinit();
            self.appearance_state.deinit();
            self.registry.deinit();
            if (self.resource_dir) |directory| directory.close(self.io);
        }
        if (self.app_runtime) |app| {
            for (&self.logo_textures) |*slot| {
                if (slot.*) |id| {
                    app.renderer.image_renderer.unloadTexture(id);
                    slot.* = null;
                }
            }
        }
        self.picker_nodes.deinit(self.allocator);
        self.navigation_history.reset(self.allocator);
        self.controller.deinit();
        self.allocator.destroy(self);
    }
};

pub const SettingsNavClick = struct {
    host: *SettingsHost,
    page_index: usize,

    pub fn activate(self: *SettingsNavClick) void {
        self.host.selectPage(self.page_index);
    }

    pub fn cleanup(self: *SettingsNavClick) void {
        self.host.allocator.destroy(self);
    }
};

pub fn onSettingsNavClick(raw: *anyopaque) void {
    const click: *SettingsNavClick = @ptrCast(@alignCast(raw));
    click.host.selectPage(click.page_index);
}

pub const SettingsEditCell = struct {
    host: *SettingsHost,
    key: @import("../config/settings_pages.zig").ConfigKey,

    pub fn onChange(self: *SettingsEditCell, text: []const u8) void {
        const values = @import("../config/settings_values.zig");
        const current = values.read(self.host.controller.model.value, self.key.section, self.key.key) orelse return;
        switch (current) {
            .text => self.host.editKey(self.key, .{ .text = text }),
            .unsigned => {
                const parsed = std.fmt.parseInt(u32, std.mem.trim(u8, text, " "), 10) catch return;
                self.host.editKey(self.key, .{ .unsigned = parsed });
            },
            .decimal => {
                const parsed = std.fmt.parseFloat(f32, std.mem.trim(u8, text, " ")) catch return;
                self.host.editKey(self.key, .{ .decimal = parsed });
            },
            else => {},
        }
    }
};

pub fn onSettingsToggleClick(raw: *anyopaque) void {
    const cell: *SettingsEditCell = @ptrCast(@alignCast(raw));
    const values = @import("../config/settings_values.zig");
    const current = values.read(cell.host.controller.model.value, cell.key.section, cell.key.key) orelse return;
    if (current == .boolean) {
        cell.host.editKey(cell.key, .{ .boolean = !current.boolean });
        // Rebuild so the toggle button label/state refreshes.
        cell.host.rebuildAll();
    }
}

    };
}
