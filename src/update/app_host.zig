const std = @import("std");
const ui = @import("ui");
const App = @import("zenit_app").App;
const client = @import("client.zig");
const admission = @import("admission.zig");
const close = @import("close_coordinator.zig");
const identity = @import("../host/identity.zig");
const session = @import("../host/session_host.zig");
const theme = @import("../ui/app_theme.zig");
const View = @import("../ui/app_update_view.zig");
const allocator = std.heap.c_allocator;
pub const Source = union(enum) { job: u64, session: identity.SessionHandle, aux: identity.WindowId };
pub const NoticeKind = enum { available, downloading, ready, failed };
pub fn Host(comptime Process: type) type {
    return struct {
        const Self = @This();
        process: *Process,
        coordinator: close.Coordinator = .{},
        sources: std.ArrayList(Source) = .empty,
        visible_sources: std.ArrayList(bool) = .empty,
        view: ?*View.View = null,
        view_scope: ?*ui.Scope = null,
        requested_window: ?identity.WindowId = null,
        view_window: ?identity.WindowId = null,
        draining_pill: ?*ui.Node = null,
        draining_pill_title: ?*ui.Node = null,
        draining_pill_scope: ?*ui.Scope = null,
        draining_pill_cx: ?*ui.Cx = null,
        draining_pill_window: ?identity.WindowId = null,
        draining_pill_count: usize = 0,
        last_draining_count: usize = 0,
        phase: enum { idle, confirm, closing, blocked, handoff, cancel_pending, committed } = .idle,
        snapshot: ?[:0]u8 = null,
        original_snapshot: ?[:0]u8 = null,
        started: u64 = 0,
        commit_sent: bool = false,
        confirmation_revision: ?u64 = null,
        exit: bool = false,
        status: client.Status = .{},
        previous: client.Status = .{},
        message: [2048]u8 = @splat(0),
        dirty: bool = true,
        install_blocked: bool = false,
        allow_unsaved: bool = false,
        can_force: bool = false,
        notified_kind: enum { none, available, downloading, ready, failed } = .none,
        notified_generation: u64 = 0,
        notified_available_version: [96]u8 = @splat(0),
        notified_ready_version: [96]u8 = @splat(0),
        notified_fact_id: ?u64 = null,
        notified_pending_reveal: bool = false,
        last_menu_state: c_int = -1,
        last_menu_version: [96]u8 = @splat(0),
        pub fn deinit(self: *Self) void {
            self.coordinator.deinit(allocator);
            self.sources.deinit(allocator);
            self.visible_sources.deinit(allocator);
            if (self.snapshot) |s| allocator.free(s);
            if (self.original_snapshot) |s| allocator.free(s);
            admission.set(false);
        }
        fn note(self: *Self, value: []const u8) void {
            @memset(&self.message, 0);
            @memcpy(self.message[0..@min(value.len, self.message.len - 1)], value[0..@min(value.len, self.message.len - 1)]);
            self.dirty = true;
        }
        fn source(self: *Self, value: Source) !void {
            const visible = switch (value) {
                .aux => |id| self.process.updateAuxReceipt(id) != .released,
                else => true,
            };
            for (self.sources.items, 0..) |old, i| if (std.meta.eql(old, value)) {
                self.visible_sources.items[i] = self.visible_sources.items[i] or visible;
                return;
            };
            try self.sources.ensureUnusedCapacity(allocator, 1);
            try self.visible_sources.ensureUnusedCapacity(allocator, 1);
            self.sources.appendAssumeCapacity(value);
            self.visible_sources.appendAssumeCapacity(visible);
        }
        fn inventory(self: *Self) !void {
            if (self.process.domain.tasks) |tasks| for (0..tasks.manager.count()) |i| if (tasks.manager.progressAt(i)) |p| {
                if (p.state != .succeeded and p.state != .failed and p.state != .cancelled or p.job_cleanup != .released) try self.source(.{ .job = p.job });
            };
            for (self.process.domain.attachments.items) |host| try self.source(.{ .aux = host.window_id });
            for (self.process.domain.sessions.sessions.items) |entry| if (entry.state != .closed) try self.source(.{ .session = entry.handle });
        }
        pub fn openFromWindow(self: *Self, window: identity.WindowId) void {
            self.requested_window = window;
            client.zw_update_open();
        }
        pub fn installFromWindow(self: *Self, window: identity.WindowId) void {
            self.requested_window = window;
            self.show() catch |err| {
                self.note(@errorName(err));
                return;
            };
            if (self.phase == .idle and (self.status.state == 5 or self.status.state == 9 or self.status.state == 11)) {
                self.activate() catch |err| {
                    self.note(@errorName(err));
                    return;
                };
                if (self.phase == .confirm) {
                    var has_visible_work = false;
                    for (self.sources.items, 0..) |source_value, index| {
                        if (self.visible_sources.items[index] and self.receipt(source_value) != .released) {
                            has_visible_work = true;
                            break;
                        }
                    }
                    if (!has_visible_work) {
                        self.begin() catch |err| self.note(@errorName(err));
                    }
                }
            } else {
                client.zw_update_open();
            }
        }
        fn presentationWindow(self: *Self, requested: ?identity.WindowId) ?*App {
            if (requested) |id| {
                for (self.process.runtime.windows.items) |managed| {
                    const nav = Process.navFor(managed.app) orelse continue;
                    const host = nav.application_host orelse continue;
                    if (host.window_id == id and nav.settings != null) return managed.app;
                }
                return null;
            }
            if (self.process.runtime.activeWindow()) |app| {
                if (Process.navFor(app)) |nav| if (nav.settings != null and nav.application_host != null) return app;
            }
            for (self.process.runtime.windows.items) |managed| {
                const nav = Process.navFor(managed.app) orelse continue;
                if (nav.settings != null and nav.application_host != null) return managed.app;
            }
            return null;
        }
        fn show(self: *Self) !void {
            const requested = self.requested_window;
            self.requested_window = null;
            if (self.view == null or self.phase == .idle) {
                const app = self.presentationWindow(requested) orelse return;
                const nav = Process.navFor(app).?;
                const window = nav.application_host.?.window_id;
                if (self.view_window != window) {
                    const scope = try nav.settings.?.scope.childScope();
                    errdefer scope.dispose();
                    const view = try View.View.mount(app.cx, scope, .{ .context = self, .action = action });
                    if (self.view_scope) |old_scope| old_scope.dispose();
                    self.view = view;
                    self.view_scope = scope;
                    self.view_window = window;
                }
            }
            self.view.?.show();
            self.dirty = true;
        }
        pub fn windowGone(self: *Self, id: identity.WindowId) void {
            if (self.view_window == id) {
                self.view = null;
                self.view_scope = null;
                self.view_window = null;
            }
            if (self.draining_pill_window == id) {
                self.draining_pill = null;
                self.draining_pill_title = null;
                self.draining_pill_scope = null;
                self.draining_pill_cx = null;
                self.draining_pill_window = null;
                self.draining_pill_count = 0;
            }
        }
        fn clearDrainingPill(self: *Self) void {
            if (self.draining_pill_scope) |s| s.dispose();
            if (self.draining_pill) |pill| {
                if (self.draining_pill_cx) |cx| {
                    if (pill.parent) |parent| cx.detachChild(parent, pill);
                    cx.destroyDetached(pill);
                }
            }
            self.draining_pill = null;
            self.draining_pill_title = null;
            self.draining_pill_scope = null;
            self.draining_pill_cx = null;
            self.draining_pill_window = null;
            self.draining_pill_count = 0;
        }
        fn openDraining(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.show() catch |err| self.note(@errorName(err));
        }
        fn syncDrainingPill(self: *Self) void {
            const count = if (!self.coordinator.intent) self.coordinator.draining() else 0;
            const show_pill = count != 0 and !self.modalOpen();
            if (!show_pill) {
                if (self.draining_pill) |pill| pill.setDisplay(.none);
                self.draining_pill_count = 0;
                return;
            }
            const app = self.presentationWindow(self.view_window) orelse return;
            const nav = Process.navFor(app) orelse return;
            const host = nav.application_host orelse return;
            const settings_host = nav.settings orelse return;
            const win_id = host.window_id;
            if (self.draining_pill != null and self.draining_pill_window != win_id) {
                self.clearDrainingPill();
            }
            if (self.draining_pill == null) {
                const root = app.cx.root orelse return;
                const scope = settings_host.scope.childScope() catch return;
                const pill = ui.boxStyled(app.cx, struct {
                    fn s(_: *const ui.ThemeTokens) ui.BoxStyle {
                        const colors = theme.current();
                        return .{
                            .position = .absolute,
                            .inset = .{ .bottom = .{ .px = 18 }, .left = .{ .px = 16 } },
                            .max_width = 520,
                            .height = .{ .px = 42 },
                            .direction = .row,
                            .align_items = .center,
                            .gap = 12,
                            .padding = .{ .left = 14, .right = 10 },
                            .background = colors.overlay,
                            .glass = theme.toastGlass(),
                            .border = .{ .width = 0.75, .color = colors.warn.withAlpha(110), .radius = 21 },
                            .shadow = theme.floatingPaneShadow(),
                            .z_index = 9500,
                            .hit_behavior = .@"opaque",
                        };
                    }
                }.s, .{}) catch {
                    scope.dispose();
                    return;
                };
                pill.meta.ownership.meta.test_id = "update.workspace.draining_pill";
                const col = ui.box(app.cx, .{ .direction = .column, .gap = 1, .flex = 1, .min_width = 0 }, .{}) catch {
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                const title_node = ui.text(app.cx, "更新已取消", .{ .font_size = 11.5, .font_weight = 600, .color = theme.current().fg_1, .wrap = .none, .text_overflow = .ellipsis }) catch {
                    app.cx.destroyDetached(col);
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                theme.bindInk(title_node, "fg_1");
                const sub_node = ui.text(app.cx, "已发出的关闭请求继续完成，其余会话与任务正常运行。", .{ .font_size = 10, .color = theme.current().fg_2, .wrap = .none, .text_overflow = .ellipsis }) catch {
                    app.cx.destroyDetached(title_node);
                    app.cx.destroyDetached(col);
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                theme.bindInk(sub_node, "fg_2");
                col.appendChild(app.cx.allocator, title_node) catch {
                    app.cx.destroyDetached(sub_node);
                    app.cx.destroyDetached(title_node);
                    app.cx.destroyDetached(col);
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                col.appendChild(app.cx.allocator, sub_node) catch {
                    app.cx.destroyDetached(sub_node);
                    app.cx.destroyDetached(col);
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                pill.appendChild(app.cx.allocator, col) catch {
                    app.cx.destroyDetached(col);
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                const btn = ui.widgets.Button(.{
                    .label = "查看进度",
                    .variant = .secondary,
                    .base_style = .{ .height = .{ .px = 26 }, .padding = .{ .left = 10, .right = 10 }, .corner_radius = 13, .font_size = 11, .font_weight = 550, .flex_shrink = 0 },
                }).mount(scope, app.cx) catch {
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                btn.behavior.events.on_click = .{ .callback = openDraining, .context = self };
                btn.meta.ownership.meta.test_id = "update.workspace.draining_pill.open";
                pill.appendChild(app.cx.allocator, btn) catch {
                    app.cx.destroyDetached(btn);
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                root.appendChild(app.cx.allocator, pill) catch {
                    app.cx.destroyDetached(pill);
                    scope.dispose();
                    return;
                };
                self.draining_pill = pill;
                self.draining_pill_title = title_node;
                self.draining_pill_scope = scope;
                self.draining_pill_cx = app.cx;
                self.draining_pill_window = win_id;
            }
            self.draining_pill.?.setDisplay(.flex);
            if (self.draining_pill_count != count) {
                self.draining_pill_count = count;
                var buf: [96]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "更新已取消 · 仍有 {d} 项工作正在收尾", .{count}) catch "更新已取消 · 仍有工作正在收尾";
                if (self.draining_pill_title) |t| t.setTextContent(app.cx.allocator, msg) catch {};
            }
        }
        fn action(raw: *anyopaque, a: View.Action) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            switch (a) {
                .release_page => client.zw_update_command(6),
                .cancel => self.cancelInstall(),
                .primary => self.activate() catch |err| {
                    self.note(@errorName(err));
                },
            }
        }
        fn activate(self: *Self) !void {
            if (self.phase == .idle and self.install_blocked and self.can_force) self.allow_unsaved = true;
            // A preflight failure belongs to that attempt, not to the package.
            // Reusing it after the user deletes a conversation reports a ghost draft.
            if (self.phase == .idle or self.phase == .confirm) {
                self.install_blocked = false;
                self.can_force = false;
                self.note("");
            }
            switch (self.phase) {
                .confirm => {
                    try self.begin();
                    return;
                },
                .blocked => {
                    for (self.coordinator.work.items) |*work| if (work.receipt == .unknown and work.operation != null) {
                        const original = work.operation.?;
                        const retried = try self.issue(self.sources.items[work.owner - 1]);
                        if (retried != original) return error.CloseOperationChanged;
                        work.receipt = .awaiting;
                    };
                    self.phase = .closing;
                    self.started = now();
                    self.dirty = true;
                    return;
                },
                .idle => {},
                else => return,
            }
            switch (self.status.state) {
                2 => client.zw_update_command(2),
                5, 9, 11 => {
                    char: {
                        var reason: [512]u8 = @splat(0);
                        if (client.zw_update_can_install(&reason, reason.len) == 0) {
                            self.install_blocked = true;
                            self.note(std.mem.sliceTo(&reason, 0));
                            break :char;
                        }
                        if (self.process.updateDraftReason(self.allow_unsaved)) |reasonText| {
                            self.install_blocked = true;
                            self.can_force = self.process.updateDraftReason(true) == null;
                            self.note(reasonText);
                            return;
                        }
                        try self.inventory();
                        self.confirmation_revision = self.process.updateRevision();
                        self.phase = .confirm;
                        self.dirty = true;
                    }
                },
                else => client.zw_update_command(1),
            }
        }
        fn begin(self: *Self) !void {
            if (self.process.updateDraftReason(self.allow_unsaved)) |reason| {
                self.install_blocked = true;
                self.can_force = self.process.updateDraftReason(true) == null;
                self.note(reason);
                self.phase = .idle;
                return;
            }
            admission.set(true);
            errdefer admission.set(false);
            if (self.confirmation_revision) |ticket| if (ticket != self.process.updateRevision()) {
                try self.inventory();
                self.confirmation_revision = self.process.updateRevision();
                self.note("工作区已变化，请重新确认");
                admission.set(false);
                return;
            };
            self.process.prepareNotesForUpdate() catch {
                self.note("请返回笔记处理未完成的保存或导入，再重试更新。");
                admission.set(false);
                return;
            };
            // Revalidate under the admission gate before issuing ANY close.
            const revision = self.process.updateRevision();
            try self.inventory();
            const current = try self.process.updateSnapshot();
            defer allocator.free(current);
            var first: ?[:0]u8 = if (self.original_snapshot == null) try allocator.dupeSentinel(u8, current, 0) else null;
            errdefer if (first) |value| allocator.free(value);
            const saved = blk: {
                if (self.original_snapshot) |original| {
                    var initial = try std.json.parseFromSlice(std.json.Value, allocator, original, .{});
                    defer initial.deinit();
                    var latest = try std.json.parseFromSlice(std.json.Value, allocator, current, .{});
                    defer latest.deinit();
                    try initial.value.object.put(initial.arena.allocator(), "latest", latest.value);
                    const combined = try std.json.Stringify.valueAlloc(allocator, initial.value, .{});
                    defer allocator.free(combined);
                    break :blk try allocator.dupeSentinel(u8, combined, 0);
                }
                break :blk try allocator.dupeSentinel(u8, current, 0);
            };
            errdefer allocator.free(saved);
            if (revision != self.process.updateRevision()) {
                self.phase = .confirm;
                self.note("工作区已变化，请重新确认");
                allocator.free(saved);
                if (first) |value| allocator.free(value);
                admission.set(false);
                return;
            }
            if (client.zw_update_save_snapshot(saved.ptr) == 0) {
                self.phase = .idle;
                self.note("工作区快照保存失败，尚未结束任何任务");
                allocator.free(saved);
                if (first) |value| allocator.free(value);
                admission.set(false);
                return;
            }
            var owners: std.ArrayList(u64) = .empty;
            defer owners.deinit(allocator);
            for (0..self.sources.items.len) |i| try owners.append(allocator, i + 1);
            for (self.coordinator.work.items) |*work| {
                if (work.receipt == .released and self.receipt(self.sources.items[work.owner - 1]) != .released) {
                    work.operation = null;
                    work.receipt = .awaiting;
                }
            }
            try self.coordinator.begin(allocator, owners.items);
            if (first) |value| {
                self.original_snapshot = value;
                first = null;
            }
            if (self.snapshot) |old| allocator.free(old);
            self.snapshot = saved;
            self.coordinator.saved();
            self.phase = .closing;
            self.started = now();
            self.commit_sent = false;
            self.note("");
        }
        fn cancelInstall(self: *Self) void {
            if (self.phase == .committed or self.status.state == 8) return;
            if (self.phase == .handoff or self.phase == .cancel_pending or (self.status.state == 6 or self.status.state == 7)) {
                self.coordinator.cancel();
                self.phase = .cancel_pending;
                client.zw_update_command(5);
                self.note("正在等待安装程序确认取消…");
                return;
            }
            if (self.status.state == 3 or self.status.state == 4) client.zw_update_command(3);
            self.coordinator.cancel();
            admission.set(false);
            self.phase = .idle;
            self.allow_unsaved = false;
            self.can_force = false;
            self.install_blocked = false;
            // Dismissal finishes the attempt even when no close was dispatched.
            self.note("");
            if (self.view) |v| v.hide();
        }
        fn issue(self: *Self, sourceValue: Source) !u64 {
            switch (sourceValue) {
                .job => |job| {
                    try self.process.updateCancelJob(job);
                    return job;
                },
                .aux => |window| {
                    self.process.updateCancelAux(window);
                    return @backingInt(window);
                },
                .session => |handle| {
                    if (self.process.domain.ownerForHandle(handle)) |host| {
                        if (host.legacyForHandle(handle)) |legacy| return (try host.requestCloseLegacy(legacy)).operation_id;
                    }
                    if (try self.process.updateCloseDetachedNotes(handle)) |operation| return operation;
                    return (try self.process.domain.stopBackgroundOwner(handle)).operation_id;
                },
            }
        }
        fn receipt(self: *Self, sourceValue: Source) close.Receipt {
            return switch (sourceValue) {
                .job => |job| self.process.updateJobReceipt(job),
                .aux => |window| self.process.updateAuxReceipt(window),
                .session => |handle| blk: {
                    const state = self.process.domain.sessions.queryState(handle) orelse break :blk .unknown;
                    break :blk switch (state.lifecycle) {
                        .closed => .released,
                        .cleanup_unknown => .unknown,
                        else => .awaiting,
                    };
                },
            };
        }
        pub fn testRoute(self: *Self, body: []const u8, buffer: []u8) ?[]const u8 {
            const Input = struct { action: []const u8 = "snapshot", theme_name: []const u8 = "sauber", received: u64 = 7500000, expected: u64 = 20200000, legacy: bool = false, envelope: []const u8 = "", archive: []const u8 = "" };
            var parsed = std.json.parseFromSlice(Input, allocator, body, .{}) catch return "{\"ok\":false}";
            defer parsed.deinit();
            const command = parsed.value;
            if (std.mem.eql(u8, command.action, "expire_check")) {
                const Native = struct {
                    extern fn zw_update_test_expire_check() void;
                };
                Native.zw_update_test_expire_check();
            }
            if (std.mem.eql(u8, command.action, "fixture_feed")) {
                const Native = struct {
                    extern fn zw_update_test_package_feed([*:0]const u8, [*:0]const u8) void;
                };
                const envelope = allocator.dupeSentinel(u8, command.envelope, 0) catch return "{\"ok\":false}";
                defer allocator.free(envelope);
                const archive = allocator.dupeSentinel(u8, command.archive, 0) catch return "{\"ok\":false}";
                defer allocator.free(archive);
                Native.zw_update_test_package_feed(envelope, archive);
            }
            if (std.mem.eql(u8, command.action, "drafts")) return self.process.updateTestDrafts(buffer);
            if (std.mem.eql(u8, command.action, "legacy_preflight")) self.process.updateTestLegacyPreflight(command.legacy);
            if (std.mem.eql(u8, command.action, "downloading")) {
                const Native = struct {
                    extern fn zw_update_test_downloading(u64, u64) void;
                };
                Native.zw_update_test_downloading(command.received, command.expected);
            }
            if (std.mem.eql(u8, command.action, "ready")) {
                const Native = struct {
                    extern fn zw_update_test_ready() void;
                };
                Native.zw_update_test_ready();
            }
            if (std.mem.eql(u8, command.action, "open")) client.zw_update_open();
            if (std.mem.eql(u8, command.action, "theme")) {
                self.process.updateTestTheme(command.theme_name) catch return "{\"ok\":false}";
            }
            const Native = struct {
                extern fn zw_update_current_version() [*:0]const u8;
            };
            var writer = std.Io.Writer.fixed(buffer);
            std.json.Stringify.value(.{ .pid = std.c.getpid(), .app_version = std.mem.span(Native.zw_update_current_version()), .update_state = self.status.state, .received = self.status.received, .expected = self.status.expected, .button = if (self.view) |v| .{ .base = v.primary_base.peek().background, .actual = v.primary.getBackground(), .gradient = v.primary.style.gradient(), .variant = v.primary_variant.peek(), .danger = v.danger, .token = theme.current().action_danger } else null, .phase = @tagName(self.phase), .draft_reason = self.process.updateDraftReason(false), .allow_unsaved = self.allow_unsaved, .can_force = self.can_force, .gate = admission.blocked(), .intent = self.coordinator.intent, .batch = self.coordinator.batch, .generation = self.coordinator.generation, .draining = self.coordinator.draining(), .released = self.coordinator.released(), .work = self.coordinator.work.items, .message = std.mem.sliceTo(&self.message, 0) }, .{}, &writer) catch return "{\"ok\":false}";
            return writer.buffered();
        }
        pub fn failed(self: *Self, err: anyerror) void {
            self.note(@errorName(err));
            if (self.phase == .handoff or self.phase == .cancel_pending or self.phase == .committed) return;
            self.coordinator.cancel();
            self.phase = .idle;
            admission.set(false);
        }
        pub fn notifyCloseBlocked(self: *Self) void {
            self.note("请先在更新窗口取消更新，待安装程序确认后即可关闭应用。");
            client.zw_update_open();
        }
        pub fn isActive(self: *const Self) bool {
            if (self.phase != .idle or self.coordinator.draining() != 0) return true;
            return switch (self.status.state) {
                1, 3, 4, 6, 7 => true,
                else => false,
            };
        }
        pub fn tick(self: *Self) !void {
            client.zw_update_tick();
            client.zw_update_status(&self.status);
            if (!std.meta.eql(self.previous, self.status)) {
                self.previous = self.status;
                self.dirty = true;
            }
            if (self.view_window) |id| if (self.process.domain.ownerForWindow(id) == null) {
                self.windowGone(id);
            };
            if (self.draining_pill_window) |id| if (self.process.domain.ownerForWindow(id) == null) {
                self.windowGone(id);
            };
            if (client.zw_update_take_present() != 0) {
                const safety_gate = self.phase != .idle or self.coordinator.draining() != 0 or self.status.state == 5 or self.status.state == 9 or self.status.state == 11;
                var presented_inline = false;
                if (!safety_gate) {
                    if (self.presentationWindow(self.requested_window)) |app| {
                        if (Process.navFor(app)) |nav| if (nav.settings) |settings| {
                            if (!settings.busy()) {
                                self.requested_window = null;
                                settings.openSettingsPage(@import("../config/settings_pages.zig").general_index);
                                presented_inline = true;
                            }
                        };
                    }
                }
                if (!presented_inline) try self.show();
            }
            self.syncNotifications();
            self.syncDrainingPill();
            self.syncMenuTitle();
            for (self.coordinator.work.items) |work| if (work.operation == null and self.receipt(self.sources.items[work.owner - 1]) == .released) self.coordinator.observeReleased(work.owner);
            // Poll issued operations even after cancellation and before a new plan.
            for (self.coordinator.work.items) |work| if (work.operation) |operation| {
                if (work.receipt != .released) {
                    const receiptValue = self.receipt(self.sources.items[work.owner - 1]);
                    if (receiptValue != work.receipt) {
                        _ = self.coordinator.receive(self.coordinator.batch, work.owner, operation, receiptValue);
                        self.dirty = true;
                    }
                }
            };
            if (self.phase == .closing) {
                if (now() - self.started > 15 * std.time.ns_per_s and self.coordinator.draining() != 0) {
                    self.phase = .blocked;
                    self.note("部分任务尚未确认释放。可继续等待原关闭操作，或取消更新返回工作区。");
                } else {
                    var issued_any = false;
                    while (self.coordinator.next()) |owner| {
                        const op = try self.issue(self.sources.items[owner - 1]);
                        try self.coordinator.issued(owner, op);
                        issued_any = true;
                    }
                    if (issued_any) {
                        self.started = now();
                        self.dirty = true;
                    } else if (self.coordinator.canPrepare()) {
                        // Final resource inventory: no newly created owner may escape
                        // the frozen plan, including retained/background work.
                        const count = self.sources.items.len;
                        try self.inventory();
                        if (count != self.sources.items.len) {
                            self.coordinator.cancel();
                            self.phase = .idle;
                            admission.set(false);
                            self.note("任务清单发生变化，请重新确认后安装");
                        } else if (self.process.updateFinalReceipt() != .released) {
                            self.phase = .blocked;
                            self.note("仍有后台资源尚未释放，应用未退出。请等待收尾后重试或取消更新。");
                        } else {
                            self.phase = .handoff;
                            const colors = helperColors();
                            client.zw_update_prepare(self.snapshot.?.ptr, &colors);
                            self.dirty = true;
                        }
                    }
                }
            }
            if (self.phase == .handoff and self.status.state == 7 and self.coordinator.intent and !self.commit_sent) {
                client.zw_update_command(4);
                self.commit_sent = true;
            }
            if ((self.phase == .handoff or self.phase == .cancel_pending) and self.status.state == 8) {
                self.phase = .committed;
                self.exit = true;
                self.dirty = true;
            }
            if ((self.phase == .cancel_pending or self.phase == .handoff) and self.status.state == 9) {
                self.phase = .idle;
                admission.set(false);
                self.note(self.status.messageText());
            }
            if (self.phase == .handoff and self.status.state == 10) {
                self.coordinator.cancel();
                self.phase = .idle;
                admission.set(false);
                self.note(self.status.messageText());
            }
            if (self.status.state == 11) {
                self.exit = false;
                self.phase = .idle;
                self.coordinator.cancel();
                admission.set(false);
                self.dirty = true;
            }
            const draining_now = self.coordinator.draining();
            if (draining_now != self.last_draining_count) {
                self.last_draining_count = draining_now;
                self.dirty = true;
            }
            if (self.dirty) {
                self.dirty = false;
                for (self.process.runtime.windows.items) |managed| {
                    const nav = Process.navFor(managed.app) orelse continue;
                    const settings = nav.settings orelse continue;
                    if (settings.open) {
                        if (managed.app.cx.root) |root| root.markLayoutDirty();
                        managed.app.cx.requestRedraw();
                    }
                }
                try self.render();
            }
        }
        fn render(self: *Self) !void {
            const v = self.view orelse return;
            var details: [2048]u8 = undefined;
            var footer: [128]u8 = undefined;
            var p: View.Presentation = .{ .title = "应用更新", .description = "从官方 GitHub Release 检查新版本", .primary = "检查更新", .show_release = true };
            const custom = std.mem.sliceTo(&self.message, 0);
            var totals: [4]usize = @splat(0);
            var done: [4]usize = @splat(0);
            var pending: [4]usize = @splat(0);
            var unknown: [4]bool = @splat(false);
            var values: [4][96]u8 = undefined;
            var rows: [4]View.Row = undefined;
            var row_count: usize = 0;
            var total: usize = 0;
            var released: usize = 0;
            const task_surface = self.phase == .confirm or self.phase == .closing or self.phase == .blocked or (!self.coordinator.intent and self.coordinator.draining() != 0);
            if (task_surface) {
                for (self.sources.items, 0..) |source_value, index| {
                    if (!self.visible_sources.items[index]) continue;
                    var receipt_value = self.receipt(source_value);
                    var issued = false;
                    for (self.coordinator.work.items) |work| if (work.owner == index + 1) {
                        if (work.operation != null) receipt_value = work.receipt;
                        issued = work.operation != null;
                        break;
                    };
                    if (self.phase == .confirm and self.receipt(source_value) == .released) continue;
                    const category: usize = switch (source_value) {
                        .job => 1,
                        .aux => 2,
                        .session => |handle| blk: {
                            const snapshot = self.process.domain.sessions.queryState(handle) orelse break :blk 3;
                            break :blk if (snapshot.purpose == .interactive and (std.mem.eql(u8, snapshot.protocol_id, "local") or std.mem.eql(u8, snapshot.protocol_id, "ssh"))) 0 else 3;
                        },
                    };
                    totals[category] += 1;
                    total += 1;
                    if (receipt_value == .released) {
                        done[category] += 1;
                        released += 1;
                    } else if (issued) {
                        pending[category] += 1;
                        unknown[category] = unknown[category] or receipt_value == .unknown;
                    }
                }
                for ([_][]const u8{ "终端连接", "文件传输", "AI 与连接测试", "KVM 与后台转发" }, 0..) |label, i| {
                    if (totals[i] == 0) continue;
                    const continuing = totals[i] - done[i] - pending[i];
                    const value = if (self.phase == .confirm) try std.fmt.bufPrint(&values[row_count], "{d} 个", .{totals[i]}) else if (!self.coordinator.intent and pending[i] > 0 and continuing > 0) try std.fmt.bufPrint(&values[row_count], "收尾 {d} / 继续 {d}", .{ pending[i], continuing }) else if (done[i] == totals[i]) try std.fmt.bufPrint(&values[row_count], "已结束 {d}", .{done[i]}) else if (unknown[i]) try std.fmt.bufPrint(&values[row_count], "等待释放 {d}", .{pending[i]}) else if (pending[i] > 0) try std.fmt.bufPrint(&values[row_count], "正在结束 {d}", .{pending[i]}) else if (self.coordinator.intent) try std.fmt.bufPrint(&values[row_count], "等待结束 {d}", .{continuing}) else try std.fmt.bufPrint(&values[row_count], "继续运行 {d}", .{continuing});
                    rows[row_count] = .{ .label = label, .value = value, .tone = if (self.phase == .confirm) .neutral else if (done[i] == totals[i]) .success else if (unknown[i]) .warning else if (pending[i] != 0) .accent else .neutral };
                    row_count += 1;
                }
                p.rows = rows[0..row_count];
            }
            switch (self.phase) {
                .confirm => {
                    p.title = "结束当前工作并安装更新？";
                    p.description = "保存工作区快照后，由 ZeroWork 统一结束以下工作。";
                    p.message = "未完成的传输和 AI 任务将被取消，历史记录会保留。\n已结束的工作不会恢复；断开连接不保证远端命令停止。";
                    if (self.allow_unsaved) {
                        p.title = "仍然安装更新？";
                        p.description = "未保存的设置、编辑内容和未发送输入可能丢失。";
                        p.message = "确认后保存工作区快照并结束当前工作，随后安装更新并重启。";
                    }
                    p.primary = if (self.allow_unsaved) "仍然安装并重启" else "结束任务并安装";
                    p.cancel = "取消";
                    p.danger = true;
                    p.show_release = false;
                },
                .closing, .blocked => {
                    p.title = if (self.phase == .blocked) "仍有任务未结束" else "正在结束任务";
                    p.description = if (self.phase == .blocked) "仍在等待资源释放，尚未进入安装阶段。" else "结束完成后，将准备安装更新并重新打开 ZeroWork。";
                    p.message = "取消后不再关闭其他工作，已发出的请求仍会收尾。";
                    p.primary = if (self.phase == .blocked) "继续等待" else "";
                    p.cancel = "取消更新";
                    p.footer = try std.fmt.bufPrint(&footer, "已结束 {d} / {d} 项工作", .{ released, total });
                    p.show_release = false;
                    p.warning = self.phase == .blocked;
                },
                .handoff => {
                    p.title = if (self.commit_sent) "正在确认安装状态" else "正在准备安装";
                    p.description = "工作区快照已保存，全部工作已结束。";
                    p.summary = if (self.commit_sent) "安装程序已就绪，正在确认是否进入安装阶段。\n安装程序确认开始安装后，应用才会退出。" else "等待安装程序准备就绪\n此时尚未授权替换应用，仍可取消更新。";
                    p.message = "取消需要安装程序确认，已结束的工作不会恢复。";
                    p.primary = "";
                    p.cancel = "取消更新";
                    p.show_release = false;
                },
                .cancel_pending => {
                    p.title = "正在确认取消更新";
                    p.description = "已发送取消请求，正在等待安装程序确认。";
                    p.summary = "确认取消后，应用将继续运行。\n如果安装已经开始，将显示安装进度。";
                    p.message = "请等待确认取消或开始安装的结果。";
                    p.primary = "";
                    p.cancel = "";
                    p.cancellable = false;
                    p.show_release = false;
                },
                .committed => {
                    p.title = "正在安装更新";
                    p.description = "安装提交已确认，正在退出应用。";
                    p.summary = "独立安装程序会在应用正常退出后替换并验证新版。";
                    p.primary = "";
                    p.cancel = "";
                    p.cancellable = false;
                    p.show_release = false;
                },
                .idle => switch (self.status.state) {
                    1 => {
                        p.title = "正在检查更新";
                        p.description = "正在连接官方 GitHub Release…";
                        p.primary = "";
                    },
                    2 => {
                        p.title = "发现新版本";
                        p.description = try std.fmt.bufPrint(&details, "ZeroWork {s} · Apple Silicon", .{self.status.versionText()});
                        p.summary = self.status.notesText();
                        p.primary = "下载更新";
                    },
                    3 => {
                        p.title = "正在下载更新";
                        p.description = try std.fmt.bufPrint(&details, "已下载 {d:.1} MB / {d:.1} MB", .{ @as(f64, @floatFromInt(self.status.received)) / 1_000_000, @as(f64, @floatFromInt(self.status.expected)) / 1_000_000 });
                        p.progress = self.status.downloadPercent();
                        p.help = "下载完成后会验证更新包。取消下载会删除未完成的更新包。";
                        p.primary = "";
                        p.cancel = "取消下载";
                    },
                    4 => {
                        p.title = "正在检查更新包";
                        p.description = "正在检查完整性、发布签名与应用身份。";
                        p.help = "取消校验会删除未验证的更新包。";
                        p.primary = "";
                        p.cancel = "取消校验";
                    },
                    5, 9, 11 => {
                        p.title = "更新已准备好安装";
                        p.description = try std.fmt.bufPrint(&details, "ZeroWork {s} · 更新包校验通过", .{self.status.versionText()});
                        p.help = "安装前会检查未保存的内容并保存工作区快照，随后退出并重新打开 ZeroWork。";
                        p.primary = "安装并重启";
                        p.cancel = "稍后安装";
                    },
                    10 => {
                        p.title = self.status.failureTitle();
                        p.description = self.status.messageText();
                        p.message = self.status.failureHint();
                        p.primary = "重新检查";
                        p.warning = true;
                    },
                    12 => {
                        p.title = "暂无可用的正式版更新";
                        p.description = self.status.messageText();
                        p.primary = "重新检查";
                    },
                    else => {
                        p.description = self.status.messageText();
                    },
                },
            }
            if (self.phase == .idle and self.coordinator.draining() != 0) {
                p.title = "更新已取消，仍在结束部分工作";
                p.footer = try std.fmt.bufPrint(&footer, "仍有 {d} 项正在收尾", .{self.coordinator.draining()});
                p.description = "已发出的结束请求继续收尾，不会再安装更新。";
                p.summary = "";
                p.message = "其余工作继续运行，已经结束的工作不会恢复。";
                p.primary = "准备再次更新";
                p.cancel = "返回工作区";
                p.show_release = false;
            }
            if (custom.len != 0) p.message = custom;
            if (self.phase == .idle and self.install_blocked) {
                p.title = "暂时无法安装更新";
                p.description = custom;
                p.summary = "";
                p.help = "尚未结束任何工作。更新包会保留，处理完成后可重新检查并继续安装。";
                p.primary = if (self.can_force) "仍然安装…" else "重新检查";
                p.cancel = "返回处理";
                p.message = if (self.can_force) "可返回处理，也可选择仍然安装。未保存的内容可能丢失。" else "";
                p.danger = self.can_force;
                p.warning = true;
            }
            p.blocking = self.phase == .confirm or admission.blocked();
            try v.update(p);
        }
        fn modalOpen(self: *const Self) bool {
            return if (self.view) |v| v.open.peek() else false;
        }
        fn copyVersion(dst: *[96]u8, value: []const u8) void {
            @memset(dst, 0);
            const count = @min(value.len, dst.len - 1);
            @memcpy(dst[0..count], value[0..count]);
        }
        fn syncNotifications(self: *Self) void {
            const modal_open = self.modalOpen();
            if (self.phase == .committed or self.status.state == 0) {
                if (self.notified_kind != .none) {
                    self.process.updateResolveNotices();
                    self.notified_kind = .none;
                    self.notified_fact_id = null;
                    self.notified_pending_reveal = false;
                }
                if (self.status.state == 0) {
                    @memset(&self.notified_available_version, 0);
                    @memset(&self.notified_ready_version, 0);
                }
                return;
            }
            if (modal_open) self.notified_pending_reveal = false;
            const version = self.status.versionText();
            switch (self.status.state) {
                1 => {
                    if (self.notified_kind == .failed) {
                        self.process.updateResolveNotices();
                        self.notified_kind = .none;
                        self.notified_fact_id = null;
                        self.notified_pending_reveal = false;
                    }
                },
                2 => {
                    if (version.len == 0) return;
                    if (modal_open) {
                        copyVersion(&self.notified_available_version, version);
                        self.notified_kind = .available;
                        self.notified_generation = self.status.generation;
                        return;
                    }
                    if (!std.mem.eql(u8, std.mem.sliceTo(&self.notified_available_version, 0), version)) {
                        var title_buf: [256]u8 = undefined;
                        const title = std.fmt.bufPrint(&title_buf, "发现新版本 {s}", .{version}) catch "发现新版本";
                        const detail = "点击查看更新说明并下载安装。";
                        if (self.process.updateNotify(.available, self.status.generation, title, detail)) |pub_res| {
                            copyVersion(&self.notified_available_version, version);
                            self.notified_kind = .available;
                            self.notified_generation = self.status.generation;
                            self.notified_fact_id = pub_res.fact_id;
                            self.notified_pending_reveal = !pub_res.shown_in_app;
                        }
                    }
                },
                3 => {
                    if (version.len == 0 or self.status.automatic_mode != 2) return;
                    if (modal_open) {
                        self.notified_kind = .downloading;
                        self.notified_generation = self.status.generation;
                        return;
                    }
                    if (self.notified_kind != .downloading or self.notified_generation != self.status.generation) {
                        var title_buf: [256]u8 = undefined;
                        const title = std.fmt.bufPrint(&title_buf, "正在后台下载 ZeroWork {s}", .{version}) catch "正在自动下载更新";
                        self.process.updateResolveNotices();
                        if (self.process.updateNotify(.downloading, self.status.generation, title, "完成后自动校验签名。")) |pub_res| {
                            copyVersion(&self.notified_available_version, version);
                            self.notified_kind = .downloading;
                            self.notified_generation = self.status.generation;
                            self.notified_fact_id = pub_res.fact_id;
                            self.notified_pending_reveal = !pub_res.shown_in_app;
                        }
                    }
                },
                5 => {
                    if (version.len == 0) return;
                    if (modal_open) {
                        copyVersion(&self.notified_ready_version, version);
                        self.notified_kind = .ready;
                        self.notified_generation = self.status.generation;
                        return;
                    }
                    if (!std.mem.eql(u8, std.mem.sliceTo(&self.notified_ready_version, 0), version)) {
                        var title_buf: [256]u8 = undefined;
                        const title = std.fmt.bufPrint(&title_buf, "ZeroWork {s} 已下载完成", .{version}) catch "更新已下载完成";
                        self.process.updateResolveNotices();
                        if (self.process.updateNotify(.ready, self.status.generation, title, "更新包已校验通过，重启后生效。")) |pub_res| {
                            copyVersion(&self.notified_ready_version, version);
                            self.notified_kind = .ready;
                            self.notified_generation = self.status.generation;
                            self.notified_fact_id = pub_res.fact_id;
                            self.notified_pending_reveal = !pub_res.shown_in_app;
                        }
                    }
                },
                10 => {
                    if (self.status.automatic_mode != 2 or (self.status.failure_stage != 3 and self.status.failure_stage != 4)) return;
                    if (modal_open) {
                        self.notified_kind = .failed;
                        self.notified_generation = self.status.generation;
                        return;
                    }
                    if (self.notified_kind != .failed or self.notified_generation != self.status.generation) {
                        self.process.updateResolveNotices();
                        const detail = self.status.messageText();
                        if (self.process.updateNotify(.failed, self.status.generation, self.status.failureTitle(), if (detail.len != 0) detail else "自动下载更新未能完成，请打开更新窗口重试。")) |pub_res| {
                            self.notified_kind = .failed;
                            self.notified_generation = self.status.generation;
                            self.notified_fact_id = pub_res.fact_id;
                            self.notified_pending_reveal = !pub_res.shown_in_app;
                        }
                    }
                },
                else => {},
            }
            if (self.notified_pending_reveal and !modal_open) {
                if (self.notified_fact_id) |fact_id| {
                    if (self.process.updateRevealNotice(fact_id)) self.notified_pending_reveal = false;
                } else self.notified_pending_reveal = false;
            }
        }
        fn syncMenuTitle(self: *Self) void {
            const version = self.status.versionText();
            if (self.last_menu_state == self.status.state and std.mem.eql(u8, std.mem.sliceTo(&self.last_menu_version, 0), version)) return;
            self.last_menu_state = self.status.state;
            copyVersion(&self.last_menu_version, version);
            var buf: [160]u8 = @splat(0);
            const title: [:0]const u8 = if (version.len == 0) "检查更新…" else switch (self.status.state) {
                2 => formatZ(&buf, "发现新版本 {s}…", .{version}) orelse "发现新版本…",
                3, 4 => formatZ(&buf, "正在下载更新 {s}…", .{version}) orelse "正在下载更新…",
                5, 9, 11 => formatZ(&buf, "重启并更新到 {s}…", .{version}) orelse "重启并更新…",
                else => "检查更新…",
            };
            self.process.updateMenuTitle(title);
        }
        fn formatZ(buf: *[160]u8, comptime fmt: []const u8, args: anytype) ?[:0]const u8 {
            const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch return null;
            buf[text.len] = 0;
            return buf[0..text.len :0];
        }
        fn now() u64 {
            return @intCast(@max(0, @import("../platform/realtime.zig").monotonicNs()));
        }
        fn helperColors() [16]f32 {
            const c = theme.current();
            var result: [16]f32 = undefined;
            for ([_]ui.Color{ c.overlay, c.fg_1, c.fg_2, c.action_accent }, 0..) |color, i| {
                result[i * 4] = @as(f32, @floatFromInt(color.r)) / 255;
                result[i * 4 + 1] = @as(f32, @floatFromInt(color.g)) / 255;
                result[i * 4 + 2] = @as(f32, @floatFromInt(color.b)) / 255;
                result[i * 4 + 3] = @as(f32, @floatFromInt(color.a)) / 255;
            }
            return result;
        }
    };
}
