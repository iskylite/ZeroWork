const std = @import("std");
const ui = @import("ui");
const TerminalView = @import("ui/terminal_view.zig").TerminalViewNode;
const Surface = @import("ui/terminal_surface.zig").Surface;
const Adapter = @import("vt/ghostty_adapter.zig").Adapter;
const identity = @import("host/identity.zig");
const a = std.testing.allocator;

test "notification displayed Local receipt retains owner output identity and cannot acknowledge scrollback or history" {
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(640, 200);
    var view = try TerminalView.mount(cx);
    defer view.releaseBuffers(cx);
    cx.root = view.root;
    var adapter = try Adapter.init(a, 2, 32);
    defer adapter.destroy();
    _ = try adapter.feed("0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6");
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(35), .generation = 4 };
    var surface: Surface = undefined;
    surface.owner = owner;
    surface.snapshot = .{ .owner = owner, .output_sequence = 7, .activity_sequence = 1, .geometry_revision = 1, .input_revision = 0, .read_only = false, .eof_seen = false, .projection = try adapter.copyProjection(a) };
    defer surface.snapshot.?.deinit(a);
    view.terminal_surface = &surface;
    defer view.terminal_surface = null;
    view.has_frame = true;
    try std.testing.expectEqual(@as(?u64, 7), view.notificationReadSequence(owner));
    var wrong = owner;
    wrong.generation += 1;
    try std.testing.expect(view.notificationReadSequence(wrong) == null);
    try adapter.scrollToRow(0);
    surface.snapshot.?.projection.deinit(a);
    surface.snapshot.?.projection = try adapter.copyProjection(a);
    try std.testing.expect(view.notificationReadSequence(owner) == null);
    try adapter.scroll(.bottom);
    surface.snapshot.?.projection.deinit(a);
    surface.snapshot.?.projection = try adapter.copyProjection(a);
    try std.testing.expectEqual(@as(?u64, 7), view.notificationReadSequence(owner));
    view.history.selected = 0;
    try std.testing.expect(view.notificationReadSequence(owner) == null);
    view.history.selected = null;
    try std.testing.expectEqual(@as(?u64, 1), view.notificationActivityReadSequence(owner));
    surface.snapshot.?.activity_sequence = 0;
    try std.testing.expect(view.notificationActivityReadSequence(owner) == null);
    surface.snapshot.?.activity_sequence = null;
    try std.testing.expectEqual(@as(?u64, 7), view.notificationActivityReadSequence(owner));
    surface.snapshot.?.output_sequence = 0;
    surface.snapshot.?.activity_sequence = 0;
    try std.testing.expect(view.notificationReadSequence(owner) == null);
    try std.testing.expect(view.notificationActivityReadSequence(owner) == null);
}

test "NotificationWindowHook clears visible unfocused tabs, checks real AI occlusion, decouples ledgers, clears group owners, and ignores KVM frame ticks" {
    const ws = @import("ui/workspace.zig");
    const config_mod = @import("config/config.zig");
    const host_mod = @import("host/notification_host.zig");
    const terminal_service = @import("host/terminal_service.zig");
    const plugin_ui = @import("host/plugin_ui_contract.zig");
    const group_view = @import("ui/group_workspace_model.zig");

    const TestDeps = struct {
        pub const SettingsHost = struct {
            open: bool = false,
        };
        pub const AiHost = struct {
            controller: struct {
                model: struct {
                    visible: bool = false,
                    expanded: bool = false,
                    maximized: bool = false,
                } = .{},
            } = .{},
            docked: bool = false,
            dock_maximized: bool = false,
            panel: *ui.Node,
            card_box: ?*ui.Node = null,
            request_content_owner: ?identity.ContentOwner = null,
            tail_follow: ?struct {
                following: bool = true,
                scroll: struct {
                    state: struct {
                        scroll_y: f32 = 0,
                        pub fn maxScrollY(_: @This()) f32 {
                            return 0;
                        }
                    } = .{},
                } = .{},
            } = null,
            pub fn requestDisplayed(_: *const @This()) bool {
                return true;
            }
        };
        pub const AppNavHost = struct {
            ai: ?*AiHost = null,
        };
        pub const TransferHost = struct {
            unused: u8 = 0,
        };
        pub fn appActive() bool {
            return true;
        }
    };
    const Hook = @import("app/notification_window_hook.zig").NotificationWindowModule(TestDeps).NotificationWindowHook;

    const ServiceStub = struct {
        status_value: terminal_service.Status,
        fn status(raw: *anyopaque, _: @import("host/session_host.zig").ServiceHandle) !terminal_service.Status {
            return (@as(*@This(), @ptrCast(@alignCast(raw)))).status_value;
        }
    };

    const KvmStub = struct {
        frames: u64 = 1,
        fn update(_: *anyopaque, _: plugin_ui.ContentUpdate) anyerror!void {}
        fn unmount(_: *anyopaque) void {}
        fn focusChanged(_: *anyopaque, _: bool) void {}
        fn frameSequence(raw: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.frames += 1;
            return self.frames;
        }
    };

    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 800);
    cx.window_active = true;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    const focus_sink = try ui.box(cx, .{ .width = .{ .px = 120 }, .height = .{ .px = 28 } }, .{});
    focus_sink.behavior.interaction.focusable = true;
    try root.appendChild(a, focus_sink);
    const strip = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 46 }, .flex_shrink = 0 }, .{});
    try root.appendChild(a, strip);
    const area = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1, .direction = .column }, .{});
    try root.appendChild(a, area);
    const empty = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .position = .absolute }, .{});
    try area.appendChild(a, empty);
    const sidebar = try ui.box(cx, .{ .display = .none }, .{});
    try root.appendChild(a, sidebar);

    const ai_panel = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 760 }, .top = .{ .px = 60 } }, .width = .{ .px = 360 }, .height = .{ .px = 420 } }, .{});
    try root.appendChild(a, ai_panel);
    const ai_dock_card = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 820 }, .top = .{ .px = 46 } }, .width = .{ .px = 380 }, .height = .{ .px = 754 } }, .{});
    try root.appendChild(a, ai_dock_card);

    const config: config_mod.Config = .{};
    const workspace = try ws.Workspace.init(a, cx, scope, std.testing.io, &config, "", sidebar, strip, area, empty);

    var notice: host_mod.Host = .{
        .allocator = a,
        .activity = .{ .allocator = a },
        .driver = undefined,
        .coordinator = try host_mod.notifications.Coordinator.init(a, .{ .quiet_hours = "00:00-00:00" }, .{}),
    };
    defer {
        notice.coordinator.deinit();
        notice.activity.deinit();
    }

    var settings: TestDeps.SettingsHost = .{};
    var ai: TestDeps.AiHost = .{ .panel = ai_panel };
    var nav: TestDeps.AppNavHost = .{ .ai = &ai };
    var transfer: TestDeps.TransferHost = .{};
    var hook: Hook = .{
        .host = &notice,
        .cx = cx,
        .workspace = workspace,
        .settings = &settings,
        .nav = &nav,
        .transfer = &transfer,
        .id = @fromBackingInt(1),
        .was_active = true,
    };
    workspace.setNotificationAttentionBridge(.{ .context = &hook, .has_dot = Hook.hasDot });

    const first_owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(51), .generation = 1 };
    const second_owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(52), .generation = 1 };
    const first_id = try workspace.createLocalSessionDirect(first_owner);
    const second_id = try workspace.createLocalSessionDirect(second_owner);
    const first_tab = workspace.sessionTab(first_id).?;
    const second_tab = workspace.sessionTab(second_id).?;

    var adapter1 = try Adapter.init(a, 3, 32);
    defer adapter1.destroy();
    _ = try adapter1.feed("line1\r\nline2\r\nline3\r\nline4");
    const snap1 = adapter1.snapshot();

    var stub1: ServiceStub = .{ .status_value = .{
        .owner = first_owner,
        .writable = true,
        .eof_seen = false,
        .geometry = .{ .revision = 1, .cols = 32, .rows = 3 },
        .output_sequence = snap1.output_sequence,
        .activity_sequence = snap1.activity_sequence,
        .pending_input_bytes = 0,
    } };
    var vtable: terminal_service.Service.VTable = undefined;
    vtable.status = ServiceStub.status;
    var surface1: Surface = undefined;
    surface1.owner = first_owner;
    surface1.service = .{
        .binding = .{ .resource_owner = .{ .session = first_owner }, .kind = .terminal, .binding_id = 1, .binding_generation = 1 },
        .context = &stub1,
        .vtable = &vtable,
    };
    surface1.snapshot = .{
        .owner = first_owner,
        .output_sequence = snap1.output_sequence,
        .activity_sequence = snap1.activity_sequence,
        .geometry_revision = 1,
        .input_revision = 0,
        .read_only = false,
        .eof_seen = false,
        .projection = try adapter1.copyProjection(a),
    };
    defer surface1.snapshot.?.deinit(a);
    first_tab.terminal.?.terminal_surface = &surface1;
    defer first_tab.terminal.?.terminal_surface = null;
    first_tab.terminal.?.has_frame = true;

    // Second tab starts with pure OSC metadata only (output_sequence > 0, activity_sequence == 0).
    var adapter2 = try Adapter.init(a, 3, 32);
    defer adapter2.destroy();
    _ = try adapter2.feed("\x1b]0;idle-shell\x07\x1b]7;file://host/tmp\x07");
    const snap2 = adapter2.snapshot();
    try std.testing.expectEqual(@as(u64, 0), snap2.activity_sequence.?);
    var stub2: ServiceStub = .{ .status_value = .{
        .owner = second_owner,
        .writable = true,
        .eof_seen = false,
        .geometry = .{ .revision = 1, .cols = 32, .rows = 3 },
        .output_sequence = snap2.output_sequence,
        .activity_sequence = snap2.activity_sequence,
        .pending_input_bytes = 0,
    } };
    var surface2: Surface = undefined;
    surface2.owner = second_owner;
    surface2.service = .{
        .binding = .{ .resource_owner = .{ .session = second_owner }, .kind = .terminal, .binding_id = 2, .binding_generation = 1 },
        .context = &stub2,
        .vtable = &vtable,
    };
    surface2.snapshot = .{
        .owner = second_owner,
        .output_sequence = snap2.output_sequence,
        .activity_sequence = snap2.activity_sequence,
        .geometry_revision = 1,
        .input_revision = 0,
        .read_only = false,
        .eof_seen = false,
        .projection = try adapter2.copyProjection(a),
    };
    defer surface2.snapshot.?.deinit(a);
    second_tab.terminal.?.terminal_surface = &surface2;
    defer second_tab.terminal.?.terminal_surface = null;
    second_tab.terminal.?.has_frame = true;

    workspace.selectTab(0);
    // Focus is deliberately on a non-terminal node (e.g. search/sidebar) AND AI is a collapsed pill + partial float.
    cx.setFocus(focus_sink);
    ai.controller.model.visible = true;
    ai.controller.model.expanded = false;
    cx.layout();

    hook.observe();
    // 1) Visible standalone terminal marks read despite focus elsewhere & collapsed AI pill;
    //    background tab with pure OSC metadata stays clean (no false unread bounce).
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = first_owner }));
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = second_owner }));

    // 2) Partial floating AI card and side-by-side docked AI do NOT block read receipts,
    //    while a full-covering floating AI card DOES block read receipts.
    ai.controller.model.expanded = true;
    cx.layout();
    _ = try adapter1.feed("\r\nline5");
    stub1.status_value.output_sequence = adapter1.snapshot().output_sequence;
    stub1.status_value.activity_sequence = adapter1.snapshot().activity_sequence;
    surface1.snapshot.?.projection.deinit(a);
    surface1.snapshot.?.projection = try adapter1.copyProjection(a);
    surface1.snapshot.?.output_sequence = stub1.status_value.output_sequence;
    surface1.snapshot.?.activity_sequence = stub1.status_value.activity_sequence;
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = first_owner }));

    ai.docked = true;
    ai.dock_maximized = false;
    ai_panel.setDisplay(.none);
    ai.card_box = ai_dock_card;
    cx.layout();
    try std.testing.expect(Hook.aiCardPainted(&ai));
    _ = try adapter1.feed("\r\nline6");
    stub1.status_value.output_sequence = adapter1.snapshot().output_sequence;
    stub1.status_value.activity_sequence = adapter1.snapshot().activity_sequence;
    surface1.snapshot.?.projection.deinit(a);
    surface1.snapshot.?.projection = try adapter1.copyProjection(a);
    surface1.snapshot.?.output_sequence = stub1.status_value.output_sequence;
    surface1.snapshot.?.activity_sequence = stub1.status_value.activity_sequence;
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = first_owner }));

    // Full-covering floating AI card blocks read receipts.
    ai.docked = false;
    ai.card_box = null;
    ai_panel.setDisplay(.flex);
    ai_panel.setStyleInline(a, .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } }, .width = .{ .px = 1200 }, .height = .{ .px = 800 } });
    cx.layout();
    _ = try adapter1.feed("\r\nline7");
    stub1.status_value.output_sequence = adapter1.snapshot().output_sequence;
    stub1.status_value.activity_sequence = adapter1.snapshot().activity_sequence;
    surface1.snapshot.?.projection.deinit(a);
    surface1.snapshot.?.projection = try adapter1.copyProjection(a);
    surface1.snapshot.?.output_sequence = stub1.status_value.output_sequence;
    surface1.snapshot.?.activity_sequence = stub1.status_value.activity_sequence;
    hook.observe();
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = first_owner }));

    // Closing AI clears the backlog immediately without touching focus.
    ai.controller.model.visible = false;
    cx.layout();
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = first_owner }));

    // 3) Scrolled-up terminal preserves unread output attention while clearing discrete notifications.
    try adapter1.scrollToRow(0);
    _ = try adapter1.feed("\r\nline8");
    stub1.status_value.output_sequence = adapter1.snapshot().output_sequence;
    stub1.status_value.activity_sequence = adapter1.snapshot().activity_sequence;
    surface1.snapshot.?.projection.deinit(a);
    surface1.snapshot.?.projection = try adapter1.copyProjection(a);
    surface1.snapshot.?.output_sequence = stub1.status_value.output_sequence;
    surface1.snapshot.?.activity_sequence = stub1.status_value.activity_sequence;
    _ = try notice.coordinator.publishNotification(.{
        .definition_id = "host.ai_attention",
        .owner = .{ .window_id = 1, .content = .{ .session = first_owner } },
        .operation_id = 1,
        .attempt_id = 1,
        .event_revision = 1,
        .phase = .accepted,
        .title = "AI 需要确认",
        .attention = .{ .kind = .task_blocked, .requires_action = true, .time_sensitive = true, .source_visible = false, .app_focused = false },
    }, .{ .monotonic_ms = 10, .local_minute = 0 });
    hook.observe();
    // Output attention stays unread while scrolled up, even though notification_sequence was marked read.
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = first_owner }));
    try adapter1.scroll(.bottom);
    surface1.snapshot.?.projection.deinit(a);
    surface1.snapshot.?.projection = try adapter1.copyProjection(a);
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = first_owner }));

    // Discrete AI/transfer activity on a tab with activity_sequence == 0 clears when visible.
    try notice.activity.observeAi(.{ .session = second_owner }, 1, 1);
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = second_owner }));
    workspace.selectTab(1);
    cx.layout();
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = second_owner }));

    // 4) Split-group view clears both visible member sessions AND the .group container owner.
    const group_owner: identity.GroupOwner = .{ .id = @fromBackingInt(7), .revision = 1 };
    var gview: group_view.View = .{ .id = 7 };
    defer gview.deinit(a);
    const group_root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row }, .{});
    try area.appendChild(a, group_root);
    gview.root = group_root;
    try workspace.group_views.append(a, &gview);
    defer _ = workspace.group_views.pop();
    const group_tab_id: identity.TabId = @fromBackingInt(9999);
    try workspace.model.appendBackground(group_tab_id, .{ .group = group_owner }, "group-7");
    workspace.active_group_view = 7;
    first_tab.root.setDisplay(.flex);
    second_tab.root.setDisplay(.flex);
    cx.layout();

    _ = try notice.coordinator.publishNotification(.{
        .definition_id = "host.ai_attention",
        .owner = .{ .window_id = 1, .content = .{ .group = group_owner } },
        .operation_id = 2,
        .attempt_id = 1,
        .event_revision = 1,
        .phase = .accepted,
        .title = "分栏组 AI 提醒",
        .attention = .{ .kind = .task_blocked, .requires_action = true, .time_sensitive = true, .source_visible = false, .app_focused = false },
    }, .{ .monotonic_ms = 20, .local_minute = 0 });
    try notice.activity.observeAi(.{ .group = group_owner }, 2, 1);
    _ = try notice.coordinator.publishNotification(.{
        .definition_id = "host.ai_attention",
        .owner = .{ .window_id = 1, .content = .{ .session = first_owner } },
        .operation_id = 3,
        .attempt_id = 1,
        .event_revision = 1,
        .phase = .accepted,
        .title = "成员提醒",
        .attention = .{ .kind = .task_blocked, .requires_action = true, .time_sensitive = true, .source_visible = false, .app_focused = false },
    }, .{ .monotonic_ms = 21, .local_minute = 0 });
    try std.testing.expect(Hook.hasDot(&hook, .{ .group = group_owner }));
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = first_owner }));
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .group = group_owner }));
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = first_owner }));
    try workspace.model.completeClose(group_tab_id, .{ .group = group_owner });
    workspace.active_group_view = null;

    // 5) Non-terminal KVM plugin tab ignores steady frame_sequence ticks in background,
    //    while discrete notifications still mark unread and clear when visible.
    const kvm_owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(53), .generation = 1 };
    const kvm_id = try workspace.createLocalSessionDirect(kvm_owner);
    const kvm_tab = workspace.sessionTab(kvm_id).?;
    if (kvm_tab.terminal) |*term| {
        term.releaseBuffers(cx);
        kvm_tab.terminal = null;
    }
    var kvm_stub: KvmStub = .{};
    const kvm_vtable: plugin_ui.RendererInstance.VTable = .{
        .update = KvmStub.update,
        .unmount = KvmStub.unmount,
        .focus_changed = KvmStub.focusChanged,
        .frame_sequence = KvmStub.frameSequence,
    };
    kvm_tab.plugin_renderer = .{ .context = &kvm_stub, .vtable = &kvm_vtable };
    defer kvm_tab.plugin_renderer = null;

    workspace.selectTab(0);
    cx.layout();
    hook.observe();
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = kvm_owner }));

    try notice.activity.observeAi(.{ .session = kvm_owner }, 9, 1);
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = kvm_owner }));
    const kvm_index = workspace.tabIndex(kvm_id).?;
    workspace.selectTab(kvm_index);
    cx.layout();
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = kvm_owner }));
}

test "NotificationWindowHook clears same-frame read receipt via observe bridge and honors quiet intervals" {
    const ws = @import("ui/workspace.zig");
    const config_mod = @import("config/config.zig");
    const host_mod = @import("host/notification_host.zig");
    const terminal_service = @import("host/terminal_service.zig");

    const TestDeps = struct {
        pub const SettingsHost = struct {
            open: bool = false,
        };
        pub const AiHost = struct {
            controller: struct {
                model: struct {
                    visible: bool = false,
                    expanded: bool = false,
                    maximized: bool = false,
                } = .{},
            } = .{},
            docked: bool = false,
            dock_maximized: bool = false,
            panel: *ui.Node,
            card_box: ?*ui.Node = null,
            request_content_owner: ?identity.ContentOwner = null,
            tail_follow: ?struct {
                following: bool = true,
                scroll: struct {
                    state: struct {
                        scroll_y: f32 = 0,
                        pub fn maxScrollY(_: @This()) f32 {
                            return 0;
                        }
                    } = .{},
                } = .{},
            } = null,
            pub fn requestDisplayed(_: *const @This()) bool {
                return true;
            }
        };
        pub const AppNavHost = struct {
            ai: ?*AiHost = null,
        };
        pub const TransferHost = struct {
            unused: u8 = 0,
        };
        pub fn appActive() bool {
            return true;
        }
    };
    const Hook = @import("app/notification_window_hook.zig").NotificationWindowModule(TestDeps).NotificationWindowHook;

    const ServiceStub = struct {
        status_value: terminal_service.Status,
        fn status(raw: *anyopaque, _: @import("host/session_host.zig").ServiceHandle) !terminal_service.Status {
            return (@as(*@This(), @ptrCast(@alignCast(raw)))).status_value;
        }
    };

    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(1200, 800);
    cx.window_active = true;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();

    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    const strip = try ui.box(cx, .{ .width = .fill(), .height = .{ .px = 46 }, .flex_shrink = 0 }, .{});
    try root.appendChild(a, strip);
    const area = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1, .direction = .column }, .{});
    try root.appendChild(a, area);
    const empty = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .position = .absolute }, .{});
    try area.appendChild(a, empty);
    const sidebar = try ui.box(cx, .{ .display = .none }, .{});
    try root.appendChild(a, sidebar);
    const ai_panel = try ui.box(cx, .{ .display = .none }, .{});
    try root.appendChild(a, ai_panel);

    const config: config_mod.Config = .{};
    const workspace = try ws.Workspace.init(a, cx, scope, std.testing.io, &config, "", sidebar, strip, area, empty);

    var notice: host_mod.Host = .{
        .allocator = a,
        .activity = .{ .allocator = a },
        .driver = undefined,
        .coordinator = try host_mod.notifications.Coordinator.init(a, .{ .quiet_hours = "00:00-00:00" }, .{}),
    };
    defer {
        notice.coordinator.deinit();
        notice.activity.deinit();
    }

    var settings: TestDeps.SettingsHost = .{};
    var ai: TestDeps.AiHost = .{ .panel = ai_panel };
    var nav: TestDeps.AppNavHost = .{ .ai = &ai };
    var transfer: TestDeps.TransferHost = .{};
    var hook: Hook = .{
        .host = &notice,
        .cx = cx,
        .workspace = workspace,
        .settings = &settings,
        .nav = &nav,
        .transfer = &transfer,
        .id = @fromBackingInt(1),
        .was_active = true,
    };
    workspace.setNotificationAttentionBridge(.{ .context = &hook, .has_dot = Hook.hasDot, .observe = Hook.observeFromBridge });

    var vtable: terminal_service.Service.VTable = undefined;
    vtable.status = ServiceStub.status;

    const owner_live: identity.SessionHandle = .{ .session_id = @fromBackingInt(71), .generation = 1 };
    const owner_bg: identity.SessionHandle = .{ .session_id = @fromBackingInt(72), .generation = 1 };
    const owner_reconnect: identity.SessionHandle = .{ .session_id = @fromBackingInt(73), .generation = 2 };
    const owner_caught_up: identity.SessionHandle = .{ .session_id = @fromBackingInt(74), .generation = 1 };
    const owner_unread: identity.SessionHandle = .{ .session_id = @fromBackingInt(75), .generation = 1 };
    const owner_unpolled: identity.SessionHandle = .{ .session_id = @fromBackingInt(76), .generation = 1 };

    const id_live = try workspace.createLocalSessionDirect(owner_live);
    const id_bg = try workspace.createLocalSessionDirect(owner_bg);
    const id_reconnect = try workspace.createLocalSessionDirect(owner_reconnect);
    const id_caught_up = try workspace.createLocalSessionDirect(owner_caught_up);
    const id_unread = try workspace.createLocalSessionDirect(owner_unread);
    const id_unpolled = try workspace.createLocalSessionDirect(owner_unpolled);

    var adapter = try Adapter.init(a, 3, 32);
    defer adapter.destroy();
    _ = try adapter.feed("ready");

    const makeSurface = struct {
        fn init(owner: identity.SessionHandle, stub: *ServiceStub, vt: *terminal_service.Service.VTable, ad: *Adapter, binding_id: u64) !Surface {
            var surface: Surface = undefined;
            surface.owner = owner;
            surface.service = .{
                .binding = .{ .resource_owner = .{ .session = owner }, .kind = .terminal, .binding_id = binding_id, .binding_generation = owner.generation },
                .context = stub,
                .vtable = vt,
            };
            surface.snapshot = .{
                .owner = owner,
                .output_sequence = 1,
                .activity_sequence = 1,
                .geometry_revision = 1,
                .input_revision = 0,
                .read_only = false,
                .eof_seen = false,
                .projection = try ad.copyProjection(a),
            };
            return surface;
        }
    }.init;

    var stub_live: ServiceStub = .{ .status_value = .{ .owner = owner_live, .writable = true, .eof_seen = false, .geometry = .{ .revision = 1, .cols = 32, .rows = 3 }, .output_sequence = 2, .activity_sequence = 2, .pending_input_bytes = 0 } };
    var surface_live = try makeSurface(owner_live, &stub_live, &vtable, &adapter, 1);
    defer surface_live.snapshot.?.deinit(a);
    workspace.sessionTab(id_live).?.terminal.?.terminal_surface = &surface_live;
    defer workspace.sessionTab(id_live).?.terminal.?.terminal_surface = null;
    workspace.sessionTab(id_live).?.terminal.?.has_frame = true;

    var stub_bg: ServiceStub = .{ .status_value = .{ .owner = owner_bg, .writable = true, .eof_seen = false, .geometry = .{ .revision = 1, .cols = 32, .rows = 3 }, .output_sequence = 2, .activity_sequence = 2, .quiet_activity_from = 0, .quiet_activity_to = 2, .pending_input_bytes = 0 } };
    var surface_bg = try makeSurface(owner_bg, &stub_bg, &vtable, &adapter, 2);
    defer surface_bg.snapshot.?.deinit(a);
    workspace.sessionTab(id_bg).?.terminal.?.terminal_surface = &surface_bg;
    defer workspace.sessionTab(id_bg).?.terminal.?.terminal_surface = null;
    workspace.sessionTab(id_bg).?.terminal.?.has_frame = true;

    var stub_reconnect: ServiceStub = .{ .status_value = .{ .owner = owner_reconnect, .writable = true, .eof_seen = false, .geometry = .{ .revision = 1, .cols = 32, .rows = 3 }, .output_sequence = 42, .activity_sequence = 42, .quiet_activity_from = 0, .quiet_activity_to = 42, .pending_input_bytes = 0 } };
    var surface_reconnect = try makeSurface(owner_reconnect, &stub_reconnect, &vtable, &adapter, 3);
    defer surface_reconnect.snapshot.?.deinit(a);
    workspace.sessionTab(id_reconnect).?.terminal.?.terminal_surface = &surface_reconnect;
    defer workspace.sessionTab(id_reconnect).?.terminal.?.terminal_surface = null;
    workspace.sessionTab(id_reconnect).?.terminal.?.has_frame = true;

    var stub_caught_up: ServiceStub = .{ .status_value = .{ .owner = owner_caught_up, .writable = true, .eof_seen = false, .geometry = .{ .revision = 1, .cols = 32, .rows = 3 }, .output_sequence = 5, .activity_sequence = 5, .pending_input_bytes = 0 } };
    var surface_caught_up = try makeSurface(owner_caught_up, &stub_caught_up, &vtable, &adapter, 4);
    defer surface_caught_up.snapshot.?.deinit(a);
    surface_caught_up.snapshot.?.output_sequence = 5;
    surface_caught_up.snapshot.?.activity_sequence = 5;
    workspace.sessionTab(id_caught_up).?.terminal.?.terminal_surface = &surface_caught_up;
    defer workspace.sessionTab(id_caught_up).?.terminal.?.terminal_surface = null;
    workspace.sessionTab(id_caught_up).?.terminal.?.has_frame = true;

    var stub_unread: ServiceStub = .{ .status_value = .{ .owner = owner_unread, .writable = true, .eof_seen = false, .geometry = .{ .revision = 1, .cols = 32, .rows = 3 }, .output_sequence = 5, .activity_sequence = 5, .pending_input_bytes = 0 } };
    var surface_unread = try makeSurface(owner_unread, &stub_unread, &vtable, &adapter, 5);
    defer surface_unread.snapshot.?.deinit(a);
    workspace.sessionTab(id_unread).?.terminal.?.terminal_surface = &surface_unread;
    defer workspace.sessionTab(id_unread).?.terminal.?.terminal_surface = null;
    workspace.sessionTab(id_unread).?.terminal.?.has_frame = true;

    var stub_unpolled: ServiceStub = .{ .status_value = .{ .owner = owner_unpolled, .writable = true, .eof_seen = false, .geometry = .{ .revision = 1, .cols = 32, .rows = 3 }, .output_sequence = 5, .activity_sequence = 5, .pending_input_bytes = 0 } };
    var surface_unpolled = try makeSurface(owner_unpolled, &stub_unpolled, &vtable, &adapter, 6);
    defer surface_unpolled.snapshot.?.deinit(a);
    surface_unpolled.snapshot.?.output_sequence = 5;
    surface_unpolled.snapshot.?.activity_sequence = 5;
    workspace.sessionTab(id_unpolled).?.terminal.?.terminal_surface = &surface_unpolled;
    defer workspace.sessionTab(id_unpolled).?.terminal.?.terminal_surface = null;
    workspace.sessionTab(id_unpolled).?.terminal.?.has_frame = true;

    // Seed baseline state: live tab is active with stale snapshot (1 < 2).
    workspace.selectTab(0);
    cx.layout();
    hook.observe();
    // Stale snapshot leaves live tab unread initially.
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_live }));
    // Same-frame surface refresh advances snapshot to 2 and observeNotificationAttention clears immediately.
    surface_live.snapshot.?.output_sequence = 2;
    surface_live.snapshot.?.activity_sequence = 2;
    workspace.observeNotificationAttention();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_live }));
    cx.window_active = false;
    workspace.refreshNotificationAttention();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_live }));

    // 1) Startup prompt [0, 2] in background stays clean; real output 3 sets dot.
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_bg }));
    stub_bg.status_value.output_sequence = 3;
    stub_bg.status_value.activity_sequence = 3;
    hook.observe();
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_bg }));

    // 2) Reconnected generation inheriting activity_sequence 42 with [0, 42] stays clean; 43 sets dot.
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_reconnect }));
    stub_reconnect.status_value.output_sequence = 43;
    stub_reconnect.status_value.activity_sequence = 43;
    hook.observe();
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_reconnect }));

    // 3) Caught-up tab (read = 5) receiving quiet redraw [5, 6] stays clean; real output 7 sets dot.
    cx.window_active = true;
    workspace.selectTab(3);
    cx.layout();
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_caught_up }));
    workspace.selectTab(0);
    cx.layout();
    stub_caught_up.status_value.output_sequence = 6;
    stub_caught_up.status_value.activity_sequence = 6;
    stub_caught_up.status_value.quiet_activity_from = 5;
    stub_caught_up.status_value.quiet_activity_to = 6;
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_caught_up }));
    stub_caught_up.status_value.output_sequence = 7;
    stub_caught_up.status_value.activity_sequence = 7;
    hook.observe();
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_caught_up }));

    // 4) Unread real output (read = 3, output = 5) followed by quiet redraw [5, 6] stays unread.
    _ = notice.coordinator.markRead(.{ .session = owner_unread }, 3, true);
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_unread }));
    stub_unread.status_value.output_sequence = 6;
    stub_unread.status_value.activity_sequence = 6;
    stub_unread.status_value.quiet_activity_from = 5;
    stub_unread.status_value.quiet_activity_to = 6;
    hook.observe();
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_unread }));

    // 5) Caught-up at 5 receiving unpolled real output 6 then quiet redraw [6, 7] stays unread.
    workspace.selectTab(5);
    cx.layout();
    hook.observe();
    try std.testing.expect(!Hook.hasDot(&hook, .{ .session = owner_unpolled }));
    workspace.selectTab(0);
    cx.layout();
    stub_unpolled.status_value.output_sequence = 7;
    stub_unpolled.status_value.activity_sequence = 7;
    stub_unpolled.status_value.quiet_activity_from = 6;
    stub_unpolled.status_value.quiet_activity_to = 7;
    hook.observe();
    try std.testing.expect(Hook.hasDot(&hook, .{ .session = owner_unpolled }));
}
