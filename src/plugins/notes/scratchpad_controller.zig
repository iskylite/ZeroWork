//! Coordinates the persistent 5-slot ScratchpadStore, native NSPanel,
//! embedded V0.9 WebKit editor surface, Notes archiving, and terminal sending.
const std = @import("std");
const ui = @import("ui");
const panel = @import("../../platform/scratchpad_panel.zig");
const notes_plugin = @import("plugin.zig");
const ScratchpadStore = @import("scratchpad_store.zig").ScratchpadStore;
const WindowMode = @import("scratchpad_store.zig").WindowMode;
const web_surface = @import("web_surface.zig");
const web_theme = @import("web_theme.zig");
const app_theme = @import("../../ui/app_theme.zig");

pub const SendCodeFn = *const fn (ctx: *anyopaque, code: []const u8) bool;

pub const ScratchpadController = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: ScratchpadStore,
    notes: *notes_plugin.Plugin,
    surface: ?*web_surface.Surface = null,
    panel_ready: bool = false,
    web_ready: bool = false,
    flushing: bool = false,
    pending_focus: bool = false,
    doc_session_seq: u64 = 0,
    active_doc_session_id: u64 = 0,
    active_slot_buf: [32]u8 = undefined,
    send_code_ctx: ?*anyopaque = null,
    send_code_fn: ?SendCodeFn = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        data_dir: std.Io.Dir,
        notes: *notes_plugin.Plugin,
    ) !*ScratchpadController {
        const self = try allocator.create(ScratchpadController);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .store = try ScratchpadStore.init(allocator, io, data_dir),
            .notes = notes,
        };
        return self;
    }

    pub fn deinit(self: *ScratchpadController) void {
        self.send_code_fn = null;
        self.send_code_ctx = null;
        if (self.panel_ready) panel.setCallback(null, null);
        self.flush();
        if (self.surface) |surface| {
            surface.destroy();
            self.surface = null;
        }
        if (self.panel_ready) {
            panel.destroy();
            self.panel_ready = false;
        }
        self.store.deinit();
        self.allocator.destroy(self);
    }

    pub fn setSendCodeHandler(self: *ScratchpadController, ctx: ?*anyopaque, cb: ?SendCodeFn) void {
        self.send_code_ctx = ctx;
        self.send_code_fn = cb;
    }

    pub fn shouldAutoShowOnLaunch(self: *const ScratchpadController) bool {
        return self.store.window_mode == .desktop_sticky;
    }

    fn ensureReady(self: *ScratchpadController) bool {
        if (!self.panel_ready) {
            if (!panel.create()) return false;
            self.panel_ready = true;
            panel.setMode(@intFromEnum(self.store.window_mode));
            if (self.store.frame) |f| {
                panel.setFrame(f.x, f.y, f.w, f.h);
            }
            panel.setSlots(self.store.active_slot, self.store.occupiedMask());
            panel.setCallback(self, onPanelAction);
            self.syncTheme();
        }
        if (self.surface == null) {
            const editor_view = panel.editorView() orelse return false;
            const surface = web_surface.Surface.createWithCustomAssets(
                self.allocator,
                null,
                null,
                onWebEvent,
                self,
            ) catch return false;
            surface.setBackground(ui.Color.TRANSPARENT);
            _ = surface.attachToPanel(editor_view, .{ .x = 0, .y = 0, .w = 0, .h = 0 });
            self.surface = surface;
            self.syncTheme();
        }
        return true;
    }

    pub fn show(self: *ScratchpadController, slot_opt: ?u8, activate: bool) void {
        if (slot_opt) |slot| {
            self.flush();
            self.store.setActiveSlot(slot) catch {};
        }
        if (!self.ensureReady()) return;
        panel.setSlots(self.store.active_slot, self.store.occupiedMask());
        self.syncTheme();
        if (self.web_ready) self.loadActiveSlot();
        panel.show(activate);
        if (activate) {
            if (self.web_ready) {
                if (self.surface) |s| _ = s.focus();
            } else {
                self.pending_focus = true;
            }
        }
    }

    pub fn hide(self: *ScratchpadController) void {
        if (!self.panel_ready) return;
        self.flush();
        panel.hide();
    }

    pub fn toggle(self: *ScratchpadController, slot_opt: ?u8) void {
        if (self.panel_ready and panel.isVisible()) {
            if (slot_opt) |slot| {
                if (slot != self.store.active_slot) {
                    self.show(slot, true);
                    return;
                }
            }
            // In desktop_sticky mode the panel may be visible behind normal windows.
            if (self.store.window_mode == .desktop_sticky and !panel.isKey()) {
                self.show(slot_opt, true);
                return;
            }
            self.hide();
        } else {
            self.show(slot_opt, true);
        }
    }

    pub fn clipText(self: *ScratchpadController, text: []const u8) void {
        self.flush();
        const slot = self.store.appendClip(text) catch return;
        self.show(slot, true);
        self.toast("已记入临时笔记", false);
    }

    pub fn flush(self: *ScratchpadController) void {
        if (self.flushing) return;
        self.flushing = true;
        defer self.flushing = false;
        if (self.surface) |s| {
            _ = s.flushSync(120);
        }
        self.store.persist() catch {};
    }

    pub fn syncTheme(self: *ScratchpadController) void {
        const theme_opts = web_theme.build(.{
            .compact = true,
            .scratchpad = true,
            .dual_cards = false,
            .host_rail = false,
        });
        if (self.panel_ready) {
            const colors = app_theme.current();
            const base = app_theme.baseColors();
            const st = app_theme.states();
            const mat = app_theme.materialParameters();
            const surface_style = app_theme.surfaceStyle();
            const surface_alpha: u8 = if (surface_style == .use_theme)
                255
            else if (mat.transparency > 0)
                @max(@as(u8, 150), @min(@as(u8, 224), app_theme.layerFinalAlpha(1)))
            else if (theme_opts.dark)
                216
            else
                226;
            panel.setTheme(.{
                .dark = theme_opts.dark,
                .surface = base.overlay.withAlpha(surface_alpha),
                .fg = colors.fg_1,
                .fg_muted = colors.fg_2,
                .border = colors.border,
                .accent = colors.accent_ink,
                .hover = st.hover,
                .pressed = st.pressed,
            });
        }
        if (self.surface) |surface| {
            surface.setBackground(ui.Color.TRANSPARENT);
            surface.setTheme(theme_opts) catch {};
        }
    }

    fn loadActiveSlot(self: *ScratchpadController) void {
        const surface = self.surface orelse return;
        const slot = self.store.active_slot;
        self.doc_session_seq +%= 1;
        if (self.doc_session_seq == 0) self.doc_session_seq = 1;
        self.active_doc_session_id = self.doc_session_seq;
        const key = std.fmt.bufPrint(&self.active_slot_buf, "scratchpad:{d}", .{slot}) catch "scratchpad:0";
        surface.loadDocument(.{
            .doc_session_id = self.active_doc_session_id,
            .note_key = key,
            .library_id = "scratchpad",
            .revision_token = self.store.revision,
            .markdown = self.store.body(slot),
            .read_only = false,
            .mode = "rich",
            .heading_numbering = false,
            .compact = true,
            .title = "",
            .updated_at = self.store.updatedAt(slot),
            .can_lock = false,
            .floating = false,
            .doc_kind = "scratchpad",
        }) catch {};
        panel.setSlots(slot, self.store.occupiedMask());
    }

    fn toast(self: *ScratchpadController, message: []const u8, is_error: bool) void {
        const surface = self.surface orelse return;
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
        surface.sendRawJson(json) catch {};
    }

    fn onPanelAction(raw: ?*anyopaque, action_raw: c_int, value: c_int) callconv(.c) void {
        const self: *ScratchpadController = @ptrCast(@alignCast(raw orelse return));
        const action = std.enums.fromInt(panel.Action, action_raw) orelse return;
        switch (action) {
            .slot => {
                if (self.flushing or value < 0 or value >= 5) return;
                self.flush();
                self.store.setActiveSlot(@intCast(value)) catch {};
                self.loadActiveSlot();
                if (self.surface) |s| _ = s.focus();
            },
            .mode => {
                if (value < 0 or value > 2) return;
                const mode = std.enums.fromInt(WindowMode, @as(u8, @intCast(value))) orelse .floating;
                self.store.setWindowMode(mode) catch {};
                const msg = switch (mode) {
                    .transient => "已切换：随叫随退",
                    .floating => "已切换：置顶悬浮",
                    .desktop_sticky => "已切换：贴在桌面",
                };
                self.toast(msg, false);
            },
            .archive => {
                if (self.flushing) return;
                self.flush();
                const notes_store = self.notes.openStore() catch {
                    self.toast("无法打开笔记库", true);
                    return;
                };
                const result = self.store.archiveToLibrary(self.store.active_slot, notes_store, null) catch |err| {
                    if (err == error.EmptyScratchpad) {
                        self.toast("当前便签为空", false);
                    } else {
                        self.toast("收录到笔记库失败", true);
                    }
                    return;
                };
                defer result.deinit(self.allocator);
                const msg = std.fmt.allocPrint(self.allocator, "已收录到「{s}」", .{result.library_name}) catch "已收录到笔记库";
                defer if (!std.mem.eql(u8, msg, "已收录到笔记库")) self.allocator.free(msg);
                self.toast(msg, false);
            },
            .clear => {
                if (self.flushing) return;
                const target_slot = self.store.active_slot;
                self.flush();
                self.store.clearSlot(target_slot) catch return;
                self.loadActiveSlot();
                self.toast("已清空当前便签", false);
            },
            .close, .resign_hide => {
                if (self.flushing) return;
                self.flush();
            },
            .frame_changed => {
                var x: f64 = 0;
                var y: f64 = 0;
                var w: f64 = 0;
                var h: f64 = 0;
                if (panel.getFrame(&x, &y, &w, &h)) {
                    self.store.setFrame(.{ .x = x, .y = y, .w = w, .h = h }) catch {};
                }
            },
        }
    }

    fn onWebEvent(context: *anyopaque, event: web_surface.InboundEvent) void {
        const self: *ScratchpadController = @ptrCast(@alignCast(context));
        switch (event) {
            .ready => {
                self.web_ready = true;
                self.syncTheme();
                self.loadActiveSlot();
                if (self.pending_focus) {
                    self.pending_focus = false;
                    if (self.surface) |s| _ = s.focus();
                }
            },
            .doc_mutated => |m| {
                // Ignore stale/timed-out flush payloads from previous sessions.
                if (m.doc_session_id != self.active_doc_session_id) return;
                const slot = self.store.active_slot;
                self.store.updateBody(slot, m.markdown) catch |err| {
                    const msg = if (err == error.SlotTooLarge)
                        "保存失败：单条便签超过 1 MB 上限"
                    else
                        "保存失败：无法写入本地临时笔记";
                    self.toast(msg, true);
                    return;
                };
                panel.setSlots(self.store.active_slot, self.store.occupiedMask());
                if (self.surface) |s| s.sendRawJson("{\"type\":\"save_status\",\"status\":\"saved\"}") catch {};
            },
            .save_now => self.flush(),
            .request_dismiss => {
                if (self.store.window_mode == .transient) self.hide();
            },
            .undo_clear_scratchpad => {
                if (self.store.undoClear() catch false) {
                    self.loadActiveSlot();
                    self.toast("已撤销清空", false);
                }
            },
            .send_code_to_terminal => |code| {
                if (self.send_code_fn) |cb| {
                    if (self.send_code_ctx) |ctx| {
                        if (cb(ctx, code)) {
                            self.toast("已发送到活跃终端", false);
                            return;
                        }
                    }
                }
                if (panel.copyClipboard(code)) {
                    self.toast("未找到活跃终端，已复制到剪贴板", false);
                } else {
                    self.toast("未找到活跃终端，请先打开终端会话", true);
                }
            },
            .open_external_url => |url| {
                _ = web_surface.openExternalUrl(url);
            },
            .download_code_block => |req| {
                if (self.surface) |s| _ = s.saveTextFile(req.code, req.suggested_name);
            },
            else => {},
        }
    }
};
