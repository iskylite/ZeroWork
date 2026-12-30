//! Cx layout and exact owned facts; no provider/remote IO is mocked as native evidence.
const std = @import("std");
const ui = @import("ui");
const facts = @import("ai/tool_results.zig");
const loop = @import("ai/tool_loop.zig");
const View = @import("ui/ai_tool_results_view.zig");
const a = std.testing.allocator;
test {
    _ = @import("ai/execution_result_projection.zig");
    _ = @import("ui/ai_card_scroll.zig");
    _ = @import("ui/ai_tool_header_projection.zig");
}
fn find(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |test_id| if (std.mem.eql(u8, test_id, id)) return node;
    for (node.children.items) |child| if (find(child, id)) |result| return result;
    return null;
}
test "fetch_url result view explains legacy capability rejection and retains it in history" {
    var store = facts.Store.init(a);
    defer store.deinit();
    const identity = @import("host/identity.zig");
    const context: @import("ai/host_tools.zig").Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    var run = loop.Loop.init(a, .{ .owner = context.binding, .members = .{} }, 1, .{});
    const blocks = try a.alloc(@import("ai/host_tools.zig").Block, 1);
    blocks[0] = .{ .structured = try a.dupe(u8, "{\"code\":\"CapabilityUnavailable\",\"stage\":\"network_policy\",\"recovery_hint\":\"HTTP 运行时不可用\"}") };
    try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = context.binding, .turn_id = 1, .call_id = "legacy-fetch" }, .name = "host__fetch_uurl", .arguments = "{\"url\":\"https://example.com/\"}", .arguments_hash = @splat(1), .dispatched = true, .host_result = .{ .status = .rejected, .blocks = blocks, .receipt = .{ .conversation_id = context.conversation_id, .task_id = context.task_id, .operation_id = 1, .binding_revision = 1 } } });
    _ = try store.capture(&run, &.{});
    run.deinit();
    var copy = try store.cloneTurns(&.{.{ .user = false, .text = @constCast("done"), .turn = .{ .id = 1 } }});
    defer copy.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const state = try View.State.mount(cx, scope, copy.records.items[0]);
    cx.root = state.root;
    const status = find(state.root, "ai.tool.result.status").?.getText().?.content;
    try std.testing.expect(std.mem.indexOf(u8, status, "能力不可用") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "已拒绝") == null);
    const diagnostic = find(state.root, "ai.tool.result.diagnostic").?.getText().?.content;
    try std.testing.expect(std.mem.indexOf(u8, diagnostic, "CapabilityUnavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic, "HTTP 运行时不可用") != null);
}
test "tool result view shows actual mixed target facts after source ledger destruction with bounded internal scrolling" {
    var store = facts.Store.init(a);
    defer store.deinit();
    var run = loop.Loop.init(a, .{ .owner = .{ .group = 7 }, .members = .{} }, 4, .{});
    const outcome = try loop.Outcome.copy(a, &.{
        .{ .session_id = 101, .status = .succeeded, .transport = .local, .stdout = "Error is ordinary stdout with exit zero", .exit = 0 },
        .{ .session_id = 102, .status = .cancelled, .transport = .ssh, .stdout = "actual partial output", .stderr = "actual stderr retained", .local_released = true, .remote_effect_unknown = true },
        .{ .session_id = 103, .status = .unknown, .transport = .local, .local_released = false, .remote_effect_unknown = false, .signal = 9 },
    });
    try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = .{ .group = 7 }, .turn_id = 4, .call_id = "call-real-facts" }, .name = "run_command", .arguments = "{\"session_ids\":[101,102],\"command\":\"actual command\"}", .arguments_hash = @splat(7), .dispatched = true, .outcome = outcome });
    _ = try store.capture(&run, &.{ .{ .owner = .{ .session_id = @fromBackingInt(101), .generation = 2 }, .label = "本机 · zsh" }, .{ .owner = .{ .session_id = @fromBackingInt(102), .generation = 9 }, .label = "SSH · original@remote:22" } });
    run.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .{ .px = 572 }, .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    try View.appendForOwner(cx, scope, root, &store, .{ .session = 101 });
    try std.testing.expectEqual(@as(usize, 0), root.children.items.len);
    try View.appendForOwner(cx, scope, root, &store, .{ .group = 7 });
    const card = find(root, store.records.items[0].testId()).?;
    for (0..4) |_| {
        cx.frame_time_ms += 100;
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(f32, 32), card.globalRect().h);
    try std.testing.expect(!store.records.items[0].expanded);
    find(card, "ai.tool.result.disclosure").?.parent.?.behavior.events.on_click.?.invoke();
    for (0..4) |_| {
        cx.frame_time_ms += 100;
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(@as(f32, 216), card.globalRect().h);
    const card_rect = card.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 572), card_rect.w, 0.1);
    const title_rect = find(root, "ai.tool.result.title").?.globalRect();
    const summary_rect = find(root, "ai.tool.result.status").?.globalRect();
    const elapsed_rect = find(root, "ai.tool.result.elapsed").?.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 10), find(root, "ai.tool.result.icon").?.globalRect().x - card_rect.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 30), title_rect.x - card_rect.x, 0.1);
    const separator_rect = find(root, "ai.tool.result.separator").?.globalRect();
    try std.testing.expect(title_rect.w < 84);
    try std.testing.expectApproxEqAbs(@as(f32, 6), separator_rect.x - title_rect.x - title_rect.w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 6), summary_rect.x - separator_rect.x - separator_rect.w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 44), elapsed_rect.w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 12), card_rect.x + card_rect.w - elapsed_rect.x - elapsed_rect.w, 0.1);
    const target_button = find(root, "ai.tool.result.target.101").?;
    const target_row = target_button.children.items[target_button.children.items.len - 1];
    try std.testing.expectApproxEqAbs(target_button.globalRect().x, target_row.globalRect().x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 22), target_row.children.items[1].globalRect().x - target_row.globalRect().x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 186), target_row.children.items[1].globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 226), target_row.children.items[3].globalRect().x - target_row.globalRect().x, 0.1);

    try std.testing.expectEqual(@as(f32, 150), find(root, "ai.tool.result.details").?.globalRect().h);
    try std.testing.expectEqual(@as(f32, 24), find(root, "ai.tool.result.stdout_scroll").?.globalRect().h);
    try std.testing.expectEqualStrings("Error is ordinary stdout with exit zero", find(root, "ai.tool.result.stdout").?.getText().?.content);
    const state = try View.State.mount(cx, scope, store.records.items[0]);
    // Attach before assertions so any failure still destroys the complete native tree.
    try root.appendChild(a, state.root);
    const disclosure = find(state.root, "ai.tool.result.disclosure").?;
    try std.testing.expectEqual(@as(f32, 0), state.status_icon.?.getOpacity());
    try std.testing.expectEqual(@as(f32, 1), state.disclosure_icon.?.getOpacity());
    disclosure.parent.?.behavior.events.on_hover.?.invoke();
    cx.layout();
    try std.testing.expectEqual(@as(f32, 0), state.status_icon.?.getOpacity());
    try std.testing.expectEqual(@as(f32, 1), state.disclosure_icon.?.getOpacity());
    disclosure.parent.?.behavior.events.on_leave.?.invoke();
    cx.layout();
    try std.testing.expectEqual(@as(f32, 0), state.status_icon.?.getOpacity());
    try std.testing.expectEqual(@as(f32, 1), state.disclosure_icon.?.getOpacity());

    try state.select(1);
    try std.testing.expectEqualStrings("actual partial output", state.stdout.getText().?.content);
    try std.testing.expectEqualStrings("actual stderr retained", state.stderr.getText().?.content);
    try std.testing.expectEqualStrings("目录 未知", state.identity.getText().?.content);
    try std.testing.expect(std.mem.indexOf(u8, state.metadata.getText().?.content, "本地句柄") == null);
    try std.testing.expectEqualStrings("远端执行结果待核实", state.feedback.getText().?.content);
    try std.testing.expect(std.mem.startsWith(u8, state.metadata.getText().?.content, "未获退出码"));
}

test "tool header projection owns long Chinese text across assembled approval and completed step updates" {
    const Step = @import("ui/ai_step_view.zig");
    const events = @import("ai/step_events.zig");
    const command = try std.mem.join(a, "", &@as([240][]const u8, @splat("检查生产目录与部署参数")));
    defer a.free(command);
    const raw = try std.json.Stringify.valueAlloc(a, .{ .command = command, .session_ref = "s1:0123456789abcdef0123456789abcdef:101:2", .request_key = "private-call-key" }, .{});
    defer a.free(raw);
    var steps: std.ArrayList(events.Step) = .empty;
    defer {
        for (steps.items) |*step| step.deinit(a);
        steps.deinit(a);
    }
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(332, 480);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .{ .px = 332 }, .height = .fill(), .direction = .column }, .{});
    var headers: [5]*ui.Node = undefined;
    const prefixes = [_][]const u8{ "准备中", "进行中", "待确认", "进行中", "已完成" };
    inline for (.{ .assembling, .running, .approval, .approved, .succeeded }, 0..) |phase, index| {
        try events.apply(a, &steps, .{ .call_id = "same-call", .name = "host.run_in_terminal", .command = if (index == 0) "{\"command\":\"装配中" else if (index == 1) raw else "", .phase = phase, .at_ms = index * 10 });
        const step = &steps.items[0];
        const node = try Step.mount(cx, scope, .{ .title = Step.title(step.name), .tool_name = step.name, .projection = step.command, .decision = step.decision, .detail = "实际详情保持原值", .phase = step.phase, .elapsed_ms = 20, .expanded = &step.expanded });
        try cx.root.?.appendChild(a, node);
        headers[index] = find(node, "ai.step.projection").?;
        const expected = if (index == 0) try a.dupe(u8, "准备中") else if (prefixes[index].len > 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ prefixes[index], command }) else try a.dupe(u8, command);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, headers[index].getText().?.content);
    }
    // Replacing the worker-owned arguments cannot invalidate mounted headers.
    try events.apply(a, &steps, .{ .call_id = "same-call", .command = "{\"command\":\"后续调用\"}", .phase = .succeeded, .at_ms = 50 });
    cx.layout();
    _ = cx.render();
    for (headers[1..], 1..) |header, index| {
        const expected = if (prefixes[index].len > 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ prefixes[index], command }) else try a.dupe(u8, command);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, header.getText().?.content);
        const bounds = header.globalRect();
        try std.testing.expect(bounds.w > 0 and bounds.x + bounds.w <= 332);
        try std.testing.expectEqual(.ellipsis, header.getText().?.text_overflow);
    }
    try std.testing.expectEqualStrings("工具调用", Step.title("fixture_private__tool_identity"));
}

test "tool header projection keeps terminal status ahead of approval and preserves an already projected error" {
    const Step = @import("ui/ai_step_view.zig");
    for ([_]struct { phase: @import("ai/step_events.zig").Phase, status: []const u8 }{
        .{ .phase = .failed, .status = "失败" },
        .{ .phase = .cancelled, .status = "已取消" },
        .{ .phase = .rejected, .status = "已拒绝" },
        .{ .phase = .succeeded, .status = "已完成" },
    }) |case| {
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        var expanded = false;
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        const card = try Step.mount(cx, scope, .{ .title = "执行命令", .tool_name = "host.run_command", .projection = "{\"command\":\"pwd\"}", .detail = "实际详情", .decision = true, .phase = case.phase, .elapsed_ms = 10, .expanded = &expanded });
        try cx.root.?.appendChild(a, card);
        const expected = try std.fmt.allocPrint(a, "{s} · pwd", .{case.status});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, find(cx.root.?, "ai.step.projection").?.getText().?.content);
        const failure = try Step.mount(cx, scope, .{ .title = "执行命令", .tool_name = "host.run_command", .projection = "请求失败 · 未执行 · InvalidArguments", .projection_is_status = true, .detail = "完整错误与参数", .phase = .failed, .elapsed_ms = 0, .show_elapsed = false, .expanded = &expanded });
        try cx.root.?.appendChild(a, failure);
        try std.testing.expectEqualStrings("请求失败 · 未执行 · InvalidArguments", find(failure, "ai.step.projection").?.getText().?.content);
    }
}

const HeaderSdk = @typeInfo(@typeInfo(@FieldType(ui.Cx, "system_sdk")).optional.child).pointer.child;
const HeaderBackend = @typeInfo(@FieldType(HeaderSdk, "vtable")).pointer.child;
const HeaderPump = @typeInfo(@FieldType(HeaderBackend, "pump_events")).pointer.child;
const HeaderClipboard = struct {
    copied: ?[]u8 = null,
    fn deinit(_: *anyopaque, _: std.mem.Allocator) void {}
    fn pump(_: *anyopaque, _: @typeInfo(HeaderPump).@"fn".param_types[1].?, _: u32) @typeInfo(HeaderPump).@"fn".return_type.? {
        return .{ .should_continue = true };
    }
    fn set(raw: *anyopaque, value: []const u8) error{OutOfMemory}!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.copied) |old| a.free(old);
        self.copied = try a.dupe(u8, value);
    }
    fn get(_: *anyopaque, out: []u8) error{}![]const u8 {
        return out[0..0];
    }
    const vtable: HeaderBackend = .{ .name = "header-copy-test", .deinit = deinit, .pump_events = pump, .clipboard = .{ .set_text = set, .get_text = get } };
};

test "tool header projection leaves real result arguments and clipboard content unchanged" {
    const raw = "{\"name\":\"部署检查与生产环境\",\"initial_session_ref\":\"s1:0123456789abcdef0123456789abcdef:101:3\",\"request_key\":\"exact-provider-request\"}";
    var record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "private-provider-call-id", .name = "host.create_group", .arguments = raw, .command = raw, .arguments_hash = @splat(3), .targets = &.{}, .dispatched = true, .decision = true, .expanded = true };
    defer record.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(332, 480);
    var clipboard: HeaderClipboard = .{};
    defer if (clipboard.copied) |value| a.free(value);
    var sdk = HeaderSdk.init(a, &clipboard, &HeaderClipboard.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    cx.system_sdk = &sdk;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const state = try View.State.mount(cx, scope, &record);
    cx.root = state.root;
    state.root.setStyleInline(a, .{ .width = .{ .px = 332 } });
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqualStrings("创建会话组", find(state.root, "ai.tool.result.title").?.getText().?.content);
    try std.testing.expectEqualStrings("结果待核实 · 部署检查与生产环境", find(state.root, "ai.tool.result.status").?.getText().?.content);
    try std.testing.expectEqualStrings(raw, find(state.root, "ai.tool.result.command").?.getText().?.content);
    find(state.root, "ai.tool.result.copy_command").?.behavior.events.on_click.?.invoke();
    // Preserve the existing clipboard formatting, including every real field;
    // the compact header must never replace the copied parameter object.
    try std.testing.expectEqualStrings(
        "{\n  \"name\": \"部署检查与生产环境\",\n  \"initial_session_ref\": \"s1:0123456789abcdef0123456789abcdef:101:3\",\n  \"request_key\": \"exact-provider-request\"\n}",
        clipboard.copied.?,
    );
    try std.testing.expectEqualStrings(raw, record.arguments);
    try std.testing.expectEqualStrings(raw, record.command);
}

test "tool header projection keeps the real group reference type through query capture and provider name encoding" {
    const host = @import("ai/host_tools.zig");
    const identity = @import("host/identity.zig");
    const queries = @import("ai/host_queries.zig");
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 1 }, .binding_revision = 2, .grant_revision = 1 };
    const reference = try queries.groupRef(a, context, 1);
    defer a.free(reference);
    try std.testing.expectEqual(@as(u64, 1), try queries.groupReferenceId(context, reference));
    const raw = try std.json.Stringify.valueAlloc(a, .{ .group_ref = reference, .limit = @as(u32, 16) }, .{});
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const snapshot: queries.Snapshot = .{ .context = context, .initial_binding = .{ .session = 1 }, .execution_policy = .{ .execution_mode = .auto, .session_retention = .keep }, .permission_mode = .confirm, .observed_at = 10, .source_revision = 11, .cursor_key = @splat(7), .sessions = &.{}, .groups = &.{.{ .id = 1, .name = "实际空会话组", .membership_revision = 3, .members = &.{} }} };
    const invocation: host.Invocation = .{ .context = context, .authority = .conversation_context, .operation_id = 1, .turn_id = 4, .call_id = "empty-members", .tool_id = "host.list_group_members", .arguments = parsed.value, .arguments_json = raw, .arguments_hash = @splat(0), .canonical_arguments_hash = try @import("ai/canonical_arguments.zig").digest(a, parsed.value) };
    const result = try queries.execute(snapshot, invocation, a);
    var run = loop.Loop.init(a, .{ .owner = context.binding, .members = .{} }, 4, .{});
    defer run.deinit();
    var encoded: [64]u8 = undefined;
    const wire_name = try @import("ai/plugin_tools.zig").encodeName(&encoded, invocation.tool_id);
    run.records.append(run.arena.allocator(), .{ .key = .{ .owner = context.binding, .turn_id = 4, .call_id = invocation.call_id }, .name = wire_name, .arguments = raw, .arguments_hash = invocation.arguments_hash, .dispatched = true, .host_result = result }) catch |err| {
        var owned = result;
        owned.deinit(a);
        return err;
    };
    var store = facts.Store.init(a);
    defer store.deinit();
    try std.testing.expect(try store.capture(&run, &.{}));
    const record = store.records.items[0];
    try std.testing.expectEqualStrings(raw, record.command);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const view = try View.State.mount(cx, scope, record);
    cx.root = view.root;
    try std.testing.expectEqualStrings("列出组成员", find(view.root, "ai.tool.result.title").?.getText().?.content);
    try std.testing.expectEqualStrings("成功 · 会话组 #1", find(view.root, "ai.tool.result.status").?.getText().?.content);
}

test "tool header projection gives real broker approval targets friendly labels without changing the subject hash or copied detail" {
    const HostView = @import("ui/ai_host_approval_view.zig");
    const approval = @import("ai/host_approval.zig");
    const host = @import("ai/host_tools.zig");
    const identity = @import("host/identity.zig");
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 1 }, .binding_revision = 2, .grant_revision = 1 };
    const session = try @import("ai/host_queries.zig").sessionRef(a, context, .{ .session_id = @fromBackingInt(101), .generation = 3 });
    defer a.free(session);
    const group = try @import("ai/host_queries.zig").groupRef(a, context, 1);
    defer a.free(group);
    const run_raw = try std.json.Stringify.valueAlloc(a, .{ .session_ref = session, .command = "printf approved", .request_key = "exact-command" }, .{});
    defer a.free(run_raw);
    const rename_raw = try std.json.Stringify.valueAlloc(a, .{ .group_ref = group, .name = "生产检查会话组", .request_key = "exact-rename" }, .{});
    defer a.free(rename_raw);
    const close_raw = try std.json.Stringify.valueAlloc(a, .{ .session_ref = session, .request_key = "exact-close" }, .{});
    defer a.free(close_raw);
    const Case = struct { kind: approval.SubjectKind, tool: []const u8, raw: []const u8, target: []const u8, detail: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .kind = .terminal_command, .tool = "host.run_in_terminal", .raw = run_raw, .target = session, .detail = "printf approved", .expected = "会话 #101" },
        .{ .kind = .lifecycle, .tool = "host.rename_group", .raw = rename_raw, .target = "host.rename_group", .detail = rename_raw, .expected = "生产检查会话组" },
        .{ .kind = .lifecycle, .tool = "host.close_session", .raw = close_raw, .target = "host.close_session", .detail = close_raw, .expected = "会话 #101" },
    };
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    var clipboard: HeaderClipboard = .{};
    defer if (clipboard.copied) |value| a.free(value);
    var sdk = HeaderSdk.init(a, &clipboard, &HeaderClipboard.vtable, .{ .clipboard = true });
    defer sdk.deinit();
    cx.system_sdk = &sdk;
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const Callback = struct {
        fn decide(_: *anyopaque, _: u64, _: [32]u8, _: bool) !void {}
    };
    const view = try HostView.View.mount(cx, scope, .{ .context = cx, .on_decision = Callback.decide });
    cx.root = view.root;
    for (cases, 1..) |case, index| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, case.raw, .{});
        defer parsed.deinit();
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(case.raw, &hash, .{});
        const invocation: host.Invocation = .{ .context = context, .authority = if (case.kind == .lifecycle) .lifecycle else .execution_control, .operation_id = index, .turn_id = 4, .call_id = "exact-approval-call", .tool_id = case.tool, .arguments = parsed.value, .arguments_json = case.raw, .arguments_hash = hash, .canonical_arguments_hash = try @import("ai/canonical_arguments.zig").digest(a, parsed.value) };
        var broker: approval.Broker = .{};
        try broker.configure(context, 1);
        defer broker.stop();
        _ = try broker.beginSubject(invocation, .{ .kind = case.kind, .target = case.target, .detail = case.detail }, 1, a);
        const pending = broker.snapshot().?;
        try view.update(pending);
        try std.testing.expectEqualStrings(case.expected, view.target.getText().?.content);
        try std.testing.expectEqualStrings(case.target, pending.target.text());
        try std.testing.expectEqualStrings(case.detail, pending.detail.text());
        try std.testing.expectEqualSlices(u8, &hash, &view.arguments_hash);
        find(view.root, "ai.host_approval.copy").?.behavior.events.on_click.?.invoke();
        try std.testing.expectEqualStrings(case.detail, clipboard.copied.?);
        const still_pending = broker.snapshot().?;
        try std.testing.expectEqualStrings(case.target, still_pending.target.text());
        try std.testing.expectEqualSlices(u8, &hash, &still_pending.arguments_hash);
    }
}

test "tool result view formatting preserves raw inputs and handles incomplete JSON and binary output" {
    const F = @import("ui/formatted_output.zig");
    const raw = "{\"items\":[{\"ok\":true,\"n\":2}],\"empty\":null}";
    const pretty = try F.format(a, raw);
    defer a.free(pretty);
    try std.testing.expect(std.mem.indexOf(u8, pretty, "\n  \"items\": [\n") != null);
    try std.testing.expectEqualStrings("{\"items\":[{\"ok\":true,\"n\":2}],\"empty\":null}", raw);
    const incomplete = "{\"items\":[1,";
    const partial = try F.format(a, incomplete);
    defer a.free(partial);
    try std.testing.expectEqualStrings(incomplete, partial);
    const binary = try F.format(a, &.{ 0xff, 0x00 });
    defer a.free(binary);
    try std.testing.expectEqualStrings("base64: /wA=", binary);
}

test "tool result view observation timeout survives capture and distinguishes permission rejection" {
    const tools = @import("ai/plugin_tools.zig");
    for ([_]struct { code: []const u8, label: []const u8 }{
        .{ .code = "ObservationExpired", .label = "画面观察超时 · 未发送" },
        .{ .code = "ObservationInvalidated", .label = "画面观察已失效 · 未发送" },
        .{ .code = "FreshObservationRequired", .label = "需要重新截图 · 未发送" },
        .{ .code = "HumanInputActive", .label = "人工操作中 · 未发送" },
        .{ .code = "RemoteInputUnavailable", .label = "远程输入不可用 · 未发送" },
        .{ .code = "StaleAutomationAuthority", .label = "自动操作授权已失效 · 未发送" },
        .{ .code = "AutomationBudgetExceeded", .label = "自动操作额度已用尽 · 未发送" },
        .{ .code = "CoordinateOutOfBounds", .label = "画面坐标超出范围 · 未发送" },
        .{ .code = "ToolApprovalRejected", .label = "已拒绝" },
    }) |case| {
        var store = facts.Store.init(a);
        defer store.deinit();
        var run = loop.Loop.init(a, .{ .owner = .{ .session = 101 }, .members = .{} }, 8, .{});
        const blocks = try a.alloc(tools.ContentBlock, 1);
        blocks[0] = .{ .structured = try std.json.Stringify.valueAlloc(a, .{ .error_code = case.code, .dispatch = false }, .{}) };
        const results = try a.alloc(tools.ToolResult, 1);
        results[0] = .{ .status = .rejected, .blocks = blocks, .receipt = .{ .owner = .{ .session_id = @fromBackingInt(101), .generation = 4 }, .operation_id = 42 } };
        try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = .{ .session = 101 }, .turn_id = 8, .call_id = "observation-timeout" }, .name = "bmc_uikvm__keyboard", .arguments = "{\"session_ids\":[101]}", .arguments_hash = @splat(1), .dispatched = true, .generic_results = results });
        _ = try store.capture(&run, &.{});
        run.deinit();
        var cloned = try store.cloneTurns(&.{.{ .user = false, .text = @constCast(""), .turn = .{ .id = 8 } }});
        defer cloned.deinit();
        store.deinit();
        store = facts.Store.init(a);
        const record = cloned.records.items[0];
        try std.testing.expectEqualStrings(case.code, record.targets[0].result.error_code.?);
        for ([_]f32{ 572, 332 }) |width| {
            const cx = try ui.Cx.init(a, std.testing.io);
            defer cx.deinit();
            cx.setViewport(width, 480);
            const scope = try ui.Scope.init(a, null, cx.owner);
            defer scope.dispose();
            const state = try View.State.mount(cx, scope, record);
            cx.root = state.root;
            cx.root.?.setStyleInline(a, .{ .width = .{ .px = width } });
            cx.layout();
            _ = cx.render();
            const header = find(state.root, "ai.tool.result.status").?.getText().?.content;
            try std.testing.expect(std.mem.startsWith(u8, header, case.label));
            try std.testing.expect(std.mem.startsWith(u8, state.feedback.getText().?.content, case.label));
            const target = find(state.root, "ai.tool.result.target.101").?;
            try std.testing.expect(std.mem.indexOf(u8, target.behavior.interaction.a11y.?.label.?, case.label) != null);
            if (record.targets[0].feedback) |info| {
                const diagnostic = state.diagnostic.?.getText().?.content;
                try std.testing.expect(std.mem.indexOf(u8, diagnostic, info.message) != null);
                try std.testing.expect(std.mem.indexOf(u8, diagnostic, info.next_step) != null);
                const row = target.children.items[target.children.items.len - 1];
                const status = row.children.items[row.children.items.len - 1].globalRect();
                try std.testing.expect(status.x + status.w <= target.globalRect().x + target.globalRect().w + 0.1);
            }
            const summary = find(state.root, "ai.tool.result.status").?.globalRect();
            const elapsed = find(state.root, "ai.tool.result.elapsed").?.globalRect();
            try std.testing.expect(summary.w > 0 and summary.x + summary.w <= elapsed.x);
        }
    }
}

test "tool result view KVM receipts distinguish queued sent cancelled and unknown without claiming remote success" {
    const tools = @import("ai/plugin_tools.zig");
    for ([_]struct { state: []const u8, status: tools.Status, label: []const u8, remote_effect_unknown: ?bool = null, error_code: ?[]const u8 = null }{
        .{ .state = "queued", .status = .succeeded, .label = "输入已排队" },
        .{ .state = "sent", .status = .succeeded, .label = "输入已发送 · 效果待确认" },
        .{ .state = "cancelled_unsent", .status = .succeeded, .label = "输入已取消 · 未发送" },
        .{ .state = "partial_unknown", .status = .outcome_unknown, .label = "输入结果待核实" },
        .{ .state = "sent", .status = .outcome_unknown, .label = "输入结果待核实" },
        .{ .state = "sent", .status = .outcome_unknown, .remote_effect_unknown = false, .label = "输入结果待核实" },
        .{ .state = "rejected", .status = .outcome_unknown, .remote_effect_unknown = false, .error_code = "ObservationExpired", .label = "输入结果待核实" },
    }) |case| {
        var store = facts.Store.init(a);
        defer store.deinit();
        var run = loop.Loop.init(a, .{ .owner = .{ .session = 101 }, .members = .{} }, 8, .{});
        const blocks = try a.alloc(tools.ContentBlock, 1);
        blocks[0] = .{ .structured = try std.json.Stringify.valueAlloc(a, .{ .state = case.state, .error_code = case.error_code, .remote_effect_verified = false }, .{}) };
        const results = try a.alloc(tools.ToolResult, 1);
        results[0] = .{ .status = case.status, .blocks = blocks, .receipt = .{ .owner = .{ .session_id = @fromBackingInt(101), .generation = 4 }, .operation_id = 42, .remote_effect_unknown = case.remote_effect_unknown orelse (case.status == .outcome_unknown) } };
        try results[0].validate(results[0].receipt.owner, 42);
        try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = .{ .session = 101 }, .turn_id = 8, .call_id = "kvm-receipt" }, .name = "bmc_uikvm__operation_ustatus", .arguments = "{\"session_ids\":[101]}", .arguments_hash = @splat(1), .dispatched = true, .generic_results = results });
        _ = try store.capture(&run, &.{});
        run.deinit();
        const record = store.records.items[0];
        var buffer: [128]u8 = undefined;
        try std.testing.expectEqualStrings(case.label, record.summary(&buffer));
        for ([_]f32{ 572, 332 }) |width| {
            const cx = try ui.Cx.init(a, std.testing.io);
            defer cx.deinit();
            cx.setViewport(width, 480);
            cx.reduced_motion = true;
            const scope = try ui.Scope.init(a, null, cx.owner);
            defer scope.dispose();
            record.expanded = true;
            const state = try View.State.mount(cx, scope, record);
            cx.root = state.root;
            state.root.setStyleInline(a, .{ .width = .{ .px = width } });
            cx.layout();
            _ = cx.render();
            try std.testing.expect(std.mem.startsWith(u8, find(state.root, "ai.tool.result.status").?.getText().?.content, case.label));
            try std.testing.expectEqualStrings(case.label, state.feedback.getText().?.content);
            try std.testing.expect(std.mem.indexOf(u8, state.diagnostic.?.getText().?.content, "下一步：") != null);
            try std.testing.expect(state.body.globalRect().h <= 150);
        }
    }
}

test "tool result view generic image and structured receipts never invent terminal metadata" {
    const tools = @import("ai/plugin_tools.zig");
    const Image = @import("ai/image_attachments.zig");
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    var store = facts.Store.init(a);
    defer store.deinit();
    var run = loop.Loop.init(a, .{ .owner = .{ .session = 101 }, .members = .{} }, 8, .{});
    const blocks = try a.alloc(tools.ContentBlock, 2);
    blocks[0] = .{ .structured = try a.dupe(u8, "{\"pointer\":\"moved\"}") };
    blocks[1] = .{ .image_ref = try Image.ContentRef.create(a, "fixture-image", png, 0, .{}) };
    const results = try a.alloc(tools.ToolResult, 1);
    results[0] = .{ .status = .succeeded, .blocks = blocks, .receipt = .{ .owner = .{ .session_id = @fromBackingInt(101), .generation = 4 }, .operation_id = 42 } };
    try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = .{ .session = 101 }, .turn_id = 8, .call_id = "generic-image" }, .name = "fixture_uprobe__observe", .arguments = "{\"session_ids\":[101],\"path\":\"synthetic\"}", .arguments_hash = @splat(1), .dispatched = true, .generic_results = results });
    _ = try store.capture(&run, &.{});
    run.deinit();
    try std.testing.expectEqual(@as(?u64, 42), store.records.items[0].targets[0].operation_id);
    try std.testing.expectEqual(@as(usize, 1), store.records.items[0].images.len);
    try std.testing.expectEqualStrings(store.records.items[0].arguments, store.records.items[0].command);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .{ .px = 572 }, .height = .fill(), .direction = .column }, .{});
    store.records.items[0].expanded = true;
    try View.appendForOwner(cx, scope, cx.root.?, &store, .{ .session = 101 });
    try std.testing.expectEqualStrings("工具调用", find(cx.root.?, "ai.tool.result.title").?.getText().?.content);
    const identity = find(cx.root.?, "ai.tool.result.identity").?;
    try std.testing.expectEqual(.none, identity.style.display);
    try std.testing.expectEqualStrings("", identity.getText().?.content);
    try std.testing.expectEqualStrings("操作 #42 · 本地资源已释放", find(cx.root.?, "ai.tool.result.metadata").?.getText().?.content);
    try std.testing.expectEqualStrings("结果内容", find(cx.root.?, "ai.tool.result.output_label").?.getText().?.content);
    try std.testing.expect(std.mem.indexOf(u8, find(cx.root.?, "ai.tool.result.stdout").?.getText().?.content, "moved") != null);
    try std.testing.expectEqualStrings("已完成", find(cx.root.?, "ai.tool.result.feedback").?.getText().?.content);
    try std.testing.expect(find(cx.root.?, "ai.tool.result.image") != null);
    try std.testing.expectEqual(.none, find(cx.root.?, "ai.tool.result.copy_stderr").?.style.display);
    store.records.items[0].targets[0].result.cwd = "/srv/actual";
    store.records.items[0].targets[0].result.exit = 0;
    const actual = try View.State.mount(cx, scope, store.records.items[0]);
    try cx.root.?.appendChild(a, actual.root);
    try std.testing.expectEqual(.flex, actual.identity.style.display);
    try std.testing.expectEqualStrings("目录 /srv/actual", actual.identity.getText().?.content);
    try std.testing.expect(std.mem.startsWith(u8, actual.metadata.getText().?.content, "退出码 0"));
}

test "tool result view companion Markdown preserves code blank lines without changing paragraph gaps" {
    const input = "before\n\n```sh\necho a\n\necho b\n```\n\nafter";
    const displayed = try @import("ui/ai_message_view.zig").preserveCodeLines(a, input);
    defer a.free(displayed);
    try std.testing.expectEqualStrings("before\n\n```sh\necho a\n \necho b\n```\n\nafter", displayed);
}

test "tool result view fits short and empty results and scrolls long output in one vertical viewport" {
    var store = facts.Store.init(a);
    defer store.deinit();
    var run = loop.Loop.init(a, .{ .owner = .{ .session = 101 }, .members = .{} }, 4, .{});
    defer run.deinit();
    const long_output = try std.mem.join(a, "\n", &@as([30][]const u8, @splat("long output line")));
    defer a.free(long_output);
    const outcome = try loop.Outcome.copy(a, &.{
        .{ .session_id = 101, .status = .succeeded, .stdout = "ok" },
        .{ .session_id = 102, .status = .succeeded, .stdout = long_output },
        .{ .session_id = 103, .status = .succeeded },
    });
    try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = .{ .session = 101 }, .turn_id = 4, .call_id = "sizing" }, .name = "read_remote_file", .arguments = "{}", .arguments_hash = @splat(0), .dispatched = true, .outcome = outcome });
    _ = try store.capture(&run, &.{});
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 500);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .{ .px = 572 }, .height = .fill(), .direction = .column }, .{});
    const record = store.records.items[0];
    record.expanded = true;
    const state = try View.State.mount(cx, scope, record);
    try cx.root.?.appendChild(a, state.root);
    cx.layout();
    // A single selected target is displayed; target selectors still consume real space.
    try std.testing.expect(state.root.globalRect().h <= 216);
    try state.select(1);
    cx.layout();
    try std.testing.expectApproxEqAbs(@as(f32, 216), state.root.globalRect().h, 0.1);
    try std.testing.expect(state.stdout_viewport.?.globalRect().h > state.body.globalRect().h);
    try std.testing.expect(state.stdout.globalRect().h >= 30 * 16);
    try std.testing.expectApproxEqAbs(@as(f32, 0), state.stdout_scroll.content_height - state.stdout_scroll.viewport_height, 0.1);
    try state.select(2);
    cx.layout();
    try std.testing.expectEqual(.none, state.stdout_viewport.?.style.display);
    try std.testing.expectEqual(.none, state.copy_stdout_button.?.style.display);
    try std.testing.expectEqual(.none, state.copy_stderr_button.?.style.display);
    // Hide the extra target selectors to check the common single-target layout too.
    find(state.root, "ai.tool.result.target.102").?.setDisplay(.none);
    find(state.root, "ai.tool.result.target.103").?.setDisplay(.none);
    cx.layout();
    const empty_height = state.root.globalRect().h;
    try std.testing.expect(empty_height < 216);
    try state.select(0);
    cx.layout();
    try std.testing.expect(state.root.globalRect().h > empty_height);
    try std.testing.expect(state.root.globalRect().h < 216);
    find(state.root, "ai.tool.result.disclosure").?.parent.?.behavior.events.on_click.?.invoke();
    for (0..4) |_| {
        cx.frame_time_ms += 100;
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectApproxEqAbs(@as(f32, 32), state.root.globalRect().h, 0.1);
}

test "tool result headers preserve status title projection and elapsed across themes and sizes" {
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);
    inline for (.{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        for ([_]f32{ 572, 332 }) |width| {
            inline for (.{ .succeeded, .failed, .rejected, .cancelled, .timed_out, .unknown }) |status| {
                var target = [_]facts.Target{.{ .result = .{ .session_id = 101, .status = status, .stdout = "first line\nlast output line", .cwd = "/srv/long/target/directory" }, .label = "original@long-production-target.example.net:2222" }};
                var record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "header-status", .name = "host.run_in_terminal", .arguments = "{}", .command = "printf a-long-command-with-full-parameters", .arguments_hash = @splat(0), .targets = &target, .dispatched = true, .expanded = true };
                defer record.deinit();
                const cx = try ui.Cx.init(a, std.testing.io);
                defer cx.deinit();
                cx.setTheme(theme.widgetTheme(name));
                cx.setViewport(width, 480);
                const scope = try ui.Scope.init(a, null, cx.owner);
                defer scope.dispose();
                cx.root = try ui.box(cx, .{ .width = .{ .px = width }, .height = .fill(), .direction = .column }, .{});
                const state = try View.State.mount(cx, scope, &record);
                try cx.root.?.appendChild(a, state.root);
                for (0..4) |_| {
                    cx.layout();
                    _ = cx.render();
                }
                const title = find(state.root, "ai.tool.result.title").?.globalRect();
                const icon = find(state.root, "ai.tool.result.icon").?.globalRect();
                const projection = find(state.root, "ai.tool.result.status").?.globalRect();
                const elapsed = find(state.root, "ai.tool.result.elapsed").?.globalRect();
                try std.testing.expectEqualStrings("在终端中执行命令", find(state.root, "ai.tool.result.title").?.getText().?.content);
                try std.testing.expect(icon.x + icon.w <= title.x);
                try std.testing.expect(@abs(icon.y + icon.h / 2 - title.y - title.h / 2) < 1);
                try std.testing.expect(projection.w > 0 and projection.x >= title.x + title.w);
                try std.testing.expect(elapsed.x >= projection.x + projection.w and elapsed.x + elapsed.w <= width);
                try std.testing.expect(state.body.globalRect().h <= 150);
                try std.testing.expect(state.footer.globalRect().y >= state.body.globalRect().y + state.body.globalRect().h);
                try std.testing.expectEqual(ui.icons.terminal.icon_id.?, state.status_icon.?.getIcon().?.icon_id);
                try std.testing.expectEqual(@as(f32, 0), state.status_icon.?.getOpacity());
                try std.testing.expectEqual(@as(f32, 1), state.disclosure_icon.?.getOpacity());
                try std.testing.expectEqual(ui.icons.chevron_down.icon_id.?, state.disclosure_icon.?.getIcon().?.icon_id);
            }
        }
    }
}

test "tool result unknown cleanup keeps warning color and explicit feedback on its command icon" {
    var target = [_]facts.Target{.{ .result = .{ .session_id = 101, .status = .succeeded, .local_released = false } }};
    var record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "cleanup-unknown", .name = "run_command", .arguments = "{}", .command = "true", .arguments_hash = @splat(0), .targets = &target, .dispatched = true };
    defer record.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const state = try View.State.mount(cx, scope, &record);
    cx.root = state.root;
    try std.testing.expectEqual(ui.icons.get("code").?.icon_id.?, state.status_icon.?.getIcon().?.icon_id);
    try std.testing.expectEqual(@import("ui/app_theme.zig").current().warn_ink, state.status_icon.?.getIcon().?.tint);
    try std.testing.expectEqual(@import("ui/app_theme.zig").current().warn_ink, find(state.root, "ai.tool.result.status").?.getText().?.color);
    try std.testing.expectEqualStrings("清理待核实", state.feedback.getText().?.content);
}

test "tool step phases keep icon and title on one header line at narrow width" {
    const Step = @import("ui/ai_step_view.zig");
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);
    inline for (.{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        inline for (.{ .assembling, .running, .approval, .approved, .rejected, .succeeded, .failed, .cancelled }) |phase| {
            const cx = try ui.Cx.init(a, std.testing.io);
            defer cx.deinit();
            cx.setTheme(theme.widgetTheme(name));
            cx.setViewport(332, 480);
            const scope = try ui.Scope.init(a, null, cx.owner);
            defer scope.dispose();
            var expanded = false;
            cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
            const mounted = try Step.mount(cx, scope, .{ .title = "创建会话组", .tool_name = "host.create_group", .projection = "生产环境 · long-target.example.net", .detail = "完整执行详情", .phase = phase, .elapsed_ms = 42, .expanded = &expanded });
            try cx.root.?.appendChild(a, mounted);
            cx.root.?.setStyleInline(a, .{ .width = .{ .px = 332 } });
            for (0..4) |_| {
                cx.layout();
                _ = cx.render();
            }
            const title = find(cx.root.?, "ai.step.title").?.globalRect();
            const icon = (find(cx.root.?, "ai.step.status") orelse find(cx.root.?, "ai.step.spinner")).?.globalRect();
            const projection = find(cx.root.?, "ai.step.projection").?.globalRect();
            try std.testing.expect(icon.x + icon.w <= title.x);
            try std.testing.expect(@abs(icon.y + icon.h / 2 - title.y - title.h / 2) < 1);
            try std.testing.expect(projection.w > 0 and projection.x >= title.x + title.w);
            const separator = find(cx.root.?, "ai.step.separator").?.globalRect();
            try std.testing.expectApproxEqAbs(@as(f32, 6), separator.x - title.x - title.w, 0.1);
            try std.testing.expectApproxEqAbs(@as(f32, 6), projection.x - separator.x - separator.w, 0.1);
            try std.testing.expectEqual(@as(f32, 32), cx.root.?.globalRect().h);
        }
    }
}

test "tool step disclosure swaps activity icons on hover and keeps the left arrow while expanded" {
    const Step = @import("ui/ai_step_view.zig");
    for ([_]struct { name: ?[]const u8, icon: ui.SvgAsset }{
        .{ .name = null, .icon = ui.icons.get("brain").? },
        .{ .name = "host.run_command", .icon = ui.icons.get("code").? },
        .{ .name = "read_file", .icon = ui.icons.get("file-text").? },
        .{ .name = "host.run_in_terminal", .icon = ui.icons.terminal },
        .{ .name = "bmc_ikvm.screenshot", .icon = ui.icons.get("monitor").? },
    }) |kind| {
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setViewport(572, 480);
        cx.reduced_motion = true;
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        var expanded = false;
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
        const mounted = try Step.mount(cx, scope, .{ .title = "步骤", .tool_name = kind.name, .projection = "执行摘要", .detail = "完整内容", .phase = .succeeded, .elapsed_ms = 42, .expanded = &expanded });
        try cx.root.?.appendChild(a, mounted);
        cx.root.?.setStyleInline(a, .{ .width = .{ .px = 572 } });
        cx.layout();
        _ = cx.render();
        const header = find(cx.root.?, "ai.step.header").?;
        const activity = find(cx.root.?, "ai.step.status").?;
        const arrow = find(cx.root.?, "ai.step.disclosure").?;
        const title = find(cx.root.?, "ai.step.title").?.globalRect();
        try std.testing.expectEqual(kind.icon.icon_id.?, activity.getIcon().?.icon_id);
        try std.testing.expectEqual(@as(f32, 1), activity.getOpacity());
        try std.testing.expectEqual(@as(f32, 0), arrow.getOpacity());
        try std.testing.expectEqual(activity.globalRect(), arrow.globalRect());
        const rect = header.globalRect();
        cx.handleMouseMove(rect.x + rect.w / 2, rect.y + rect.h / 2);
        try std.testing.expectEqual(@as(f32, 0), activity.getOpacity());
        try std.testing.expectEqual(@as(f32, 1), arrow.getOpacity());
        try std.testing.expectEqual(ui.icons.chevron_right.icon_id.?, arrow.getIcon().?.icon_id);
        cx.handleClick(rect.x + 15, rect.y + rect.h / 2);
        cx.handleMouseMove(571, 479);
        try std.testing.expect(expanded);
        try std.testing.expectEqual(@as(f32, 1), arrow.getOpacity());
        try std.testing.expectEqual(ui.icons.chevron_down.icon_id.?, arrow.getIcon().?.icon_id);
        try std.testing.expect(header.behavior.interaction.a11y.?.expanded.?);
        cx.layout();
        try std.testing.expectEqual(title, find(cx.root.?, "ai.step.title").?.globalRect());
        cx.handleClick(rect.x + 15, rect.y + rect.h / 2);
        cx.handleMouseMove(571, 479);
        try std.testing.expect(!expanded);
        try std.testing.expectEqual(@as(f32, 1), activity.getOpacity());
        try std.testing.expectEqual(@as(f32, 0), arrow.getOpacity());
    }
}

test "tool step waiting approval shows a stable pending label without execution spinner" {
    const Step = @import("ui/ai_step_view.zig");
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(572, 480);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var expanded = false;
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
    const mounted = try Step.mount(cx, scope, .{ .title = "执行命令", .tool_name = "host.run_command", .projection = "{\"command\":\"printf state; false\"}", .detail = "等待你确认", .phase = .approval, .elapsed_ms = 28_400, .expanded = &expanded });
    try cx.root.?.appendChild(a, mounted);
    for (0..4) |_| {
        cx.frame_time_ms += 1000;
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expect(find(cx.root.?, "ai.step.spinner") == null);
    try std.testing.expectEqualStrings("待确认", find(cx.root.?, "ai.step.elapsed").?.getText().?.content);
    try std.testing.expectEqual(ui.icons.get("code").?.icon_id.?, find(cx.root.?, "ai.step.status").?.getIcon().?.icon_id);
    try std.testing.expectEqualStrings("待确认 · printf state; false", find(cx.root.?, "ai.step.projection").?.getText().?.content);
}

test "tool titles cover all registered host discovery lifecycle and execution actions" {
    const titles = @import("ui/ai_tool_titles.zig");
    for (@import("ai/host_queries.zig").contributions) |item| try std.testing.expect(titles.title(item.definition.id) != null);
    for (@import("ai/host_lifecycle.zig").contributions) |item| try std.testing.expect(titles.title(item.definition.id) != null);
    for (@import("ai/host_execution.zig").contributions) |item| try std.testing.expect(titles.title(item.definition.id) != null);
    try std.testing.expectEqualStrings("新建会话", titles.title("host.open_session").?);
    try std.testing.expectEqualStrings("停止命令执行", titles.title("host.stop_execution").?);
}

test "tool result multiline command remains reachable in the bounded details viewport" {
    var record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "multiline-command", .name = "run_command", .arguments = "{}", .command = "printf first-line\nprintf second-line\nprintf final-line", .arguments_hash = @splat(0), .targets = &.{}, .dispatched = false, .expanded = true };
    defer record.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const state = try View.State.mount(cx, scope, &record);
    cx.root = state.root;
    state.root.setStyleInline(a, .{ .width = .{ .px = 332 } });
    for (0..4) |_| {
        cx.layout();
        _ = cx.render();
    }
    const command = find(state.root, "ai.tool.result.command").?;
    try std.testing.expectEqualStrings(record.command, command.getText().?.content);
    try std.testing.expect(command.globalRect().h >= 48);
    try std.testing.expect(command.parent.?.parent.?.globalRect().h >= command.globalRect().h);
    try std.testing.expect(state.body.globalRect().h <= 150);
    try std.testing.expect(state.footer.globalRect().y >= state.body.globalRect().y + state.body.globalRect().h);
}

test "tool result undispatched cancellation rejection and unknown never show success or generic execution feedback" {
    inline for (.{ .rejected, .cancelled, .unknown }) |status| {
        var record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "no-dispatch", .name = "host.open_session", .arguments = "{}", .command = "request arguments", .arguments_hash = @splat(0), .targets = &.{}, .dispatched = false, .error_status = status };
        defer record.deinit();
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        const state = try View.State.mount(cx, scope, &record);
        cx.root = state.root;
        const label = switch (@as(loop.Status, status)) {
            .rejected => "已拒绝",
            .cancelled => "已取消",
            .unknown => "结果待核实",
            else => unreachable,
        };
        try std.testing.expectEqualStrings(label, state.feedback.getText().?.content);
        try std.testing.expectEqual(ui.icons.get("server").?.icon_id.?, state.status_icon.?.getIcon().?.icon_id);
    }
}

test "host notice keeps source icon and title together while long takeover text wraps across themes" {
    const Notice = @import("ui/ai_host_notice_view.zig");
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);
    inline for (.{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        for ([_]f32{ 572, 332 }) |width| {
            const cx = try ui.Cx.init(a, std.testing.io);
            defer cx.deinit();
            cx.setTheme(theme.widgetTheme(name));
            cx.setViewport(width, 480);
            const scope = try ui.Scope.init(a, null, cx.owner);
            defer scope.dispose();
            cx.root = try ui.box(cx, .{ .width = .{ .px = width }, .height = .fill(), .direction = .column }, .{});
            const text = "已接管 original@production-long-target.example.net:2222 · " ++ Notice.takeover_text;
            const root = try Notice.mount(cx, cx.root.?, text);
            for (0..4) |_| {
                cx.layout();
                _ = cx.render();
            }
            const title = find(root, "ai.host_notice.title").?.globalRect();
            const icon = find(root, "ai.host_notice.icon").?.globalRect();
            const body = find(root, "ai.host_notice.body").?;
            try std.testing.expectEqual(@as(f32, 16), icon.w);
            try std.testing.expect(@abs(icon.y + icon.h / 2 - title.y - title.h / 2) < 0.1);
            try std.testing.expect(icon.x + icon.w < title.x);
            try std.testing.expectEqualStrings(text, body.getText().?.content);
            try std.testing.expect(body.globalRect().h > 18);
            try std.testing.expect(body.globalRect().x >= title.x);
            try std.testing.expect(body.globalRect().x + body.globalRect().w <= width + 0.1);
            try std.testing.expect(body.globalRect().y + body.globalRect().h <= root.globalRect().y + root.globalRect().h);
            try std.testing.expectEqual(@as(u8, 0), root.getBackground().a);
            try std.testing.expectEqual(@as(f32, 0), root.style.border.width);
        }
    }
}

const ExecutionRecorder = struct {
    calls: usize = 0,
    action: ?@import("ui/ai_execution_result_view.zig").Action = null,
    target: ?facts.ExecutionActionTarget = null,
    fn perform(raw: *anyopaque, action: @import("ui/ai_execution_result_view.zig").Action, target: facts.ExecutionActionTarget) !void {
        const self: *ExecutionRecorder = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.action = action;
        self.target = target;
    }
};
fn executionFixture(state: @import("host/terminal_execution.zig").State, output: []const u8) facts.Record {
    const identity = @import("host/identity.zig");
    return .{ .arena = .init(a), .owner = .{ .group = 7 }, .turn_id = 1, .call_id = "execution-card", .name = "host.run_in_terminal", .arguments = "{}", .command = "{}", .arguments_hash = @splat(0), .targets = &.{}, .dispatched = true, .expanded = true, .execution = .{ .conversation_id = .generate(), .task_id = .generate(), .call_status = .succeeded, .execution_id = .generate(), .target = .{ .session_id = @fromBackingInt(101), .generation = 9 }, .target_label = "original@long-production-target.example.net:2222", .command = "printf ACTUAL_EXECUTION_COMMAND", .state = state, .recording_id = identity.RecordingId.generate(), .terminal_output = output, .output_available = true, .has_input_grant = state == .running, .elapsed_ms = 1234 } };
}
fn labelNode(node: *ui.Node, label: []const u8) ?*ui.Node {
    if (node.getText()) |text| if (std.mem.eql(u8, text.content, label)) return node;
    for (node.children.items) |child| if (labelNode(child, label)) |found| return found;
    return null;
}

fn appendInputProjectionFixture(run: *loop.Loop, receipt: @import("ai/host_tools.zig").Receipt, call_id: []const u8, name: []const u8, arguments: []const u8, content: []const u8, status: @import("ai/plugin_tools.zig").Status) !void {
    const blocks = try run.allocator.alloc(@import("ai/host_tools.zig").Block, 1);
    blocks[0] = .{ .structured = try run.allocator.dupe(u8, content) };
    try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = .{ .group = 7 }, .turn_id = 42, .call_id = call_id }, .name = name, .arguments = arguments, .arguments_hash = @splat(1), .dispatched = true, .host_result = .{ .status = status, .blocks = blocks, .receipt = receipt } });
}
fn expectNoInputSecret(node: *ui.Node) !void {
    if (node.getText()) |text| try std.testing.expect(std.mem.indexOf(u8, text.content, "PRIVATE_INPUT_SENTINEL") == null);
    for (node.children.items) |child| try expectNoInputSecret(child);
}

test "execution input Store to view keeps saved execution facts after later receipt without rewriting immutable calls" {
    const terminal = @import("host/terminal_execution.zig");
    const identity = @import("host/identity.zig");
    const receipt: @import("ai/host_tools.zig").Receipt = .{ .conversation_id = .generate(), .task_id = .generate(), .operation_id = 1, .binding_revision = 1 };
    const execution_id: identity.ExecutionId = .generate();
    const recording_id: identity.RecordingId = .generate();
    const target: identity.SessionHandle = .{ .session_id = @fromBackingInt(101), .generation = 9 };
    const reference = try std.fmt.allocPrint(a, "x1:{s}", .{std.fmt.bytesToHex(execution_id.bytes, .lower)});
    defer a.free(reference);
    var snapshot: terminal.Snapshot = .{ .owner = target, .execution_id = execution_id, .state = .running, .recording_id = std.fmt.bytesToHex(recording_id.bytes, .lower), .output_scope = .session_interval };
    const initial = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = reference, .snapshot = snapshot, .output = "INITIAL_OUTPUT", .output_available = true }, .{});
    defer a.free(initial);
    snapshot.state = .interval_recorded;
    snapshot.process = .{ .exit_code = 0, .foreground_finished = true, .background_jobs_unknown = true };
    snapshot.recording_settled = true;
    snapshot.interval_saved = true;
    snapshot.output_attribution_reason = "OutputProcessIdentityUnknown";
    const complete = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = reference, .snapshot = snapshot, .output = "RECORDED_EXECUTION_END\n", .output_available = true }, .{});
    defer a.free(complete);
    const input = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = reference, .input_receipt = terminal.InputReceipt{ .input_sequence = 5, .wait_sequence = 3, .kind = .host_secret, .stage = .consumed }, .host_secret_status = "secret_submitted" }, .{});
    defer a.free(input);
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);
    inline for (.{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        for ([_]f32{ 572, 332 }) |width| {
            var store = facts.Store.init(a);
            defer store.deinit();
            var run = loop.Loop.init(a, .{ .owner = .{ .group = 7 }, .members = .{} }, 42, .{});
            try appendInputProjectionFixture(&run, receipt, "input-original-run", "host.run_in_terminal", "{\"command\":\"printf original-command\"}", initial, .succeeded);
            try appendInputProjectionFixture(&run, receipt, "input-finished", "host.get_execution", "{}", complete, .succeeded);
            try appendInputProjectionFixture(&run, receipt, "input-same-key", "host__send_uexecution_uinput", "{\"text\":\"PRIVATE_INPUT_SENTINEL\"}", input, .succeeded);
            _ = try store.capture(&run, &.{.{ .owner = target, .label = "本机 · zsh" }});
            run.deinit();
            // A later receipt for a different task/execution must remain separate.
            var alien = receipt;
            alien.task_id = .generate();
            var later = loop.Loop.init(a, .{ .owner = .{ .group = 7 }, .members = .{} }, 42, .{});
            try appendInputProjectionFixture(&later, alien, "input-other-task", "host.get_execution", "{}", initial, .succeeded);
            _ = try store.capture(&later, &.{});
            later.deinit();
            store.records.items[2].expanded = true;
            const cx = try ui.Cx.init(a, std.testing.io);
            defer cx.deinit();
            cx.setTheme(theme.widgetTheme(name));
            cx.reduced_motion = true;
            cx.setViewport(width, 800);
            const scope = try ui.Scope.init(a, null, cx.owner);
            defer scope.dispose();
            cx.root = try ui.box(cx, .{ .width = .{ .px = width }, .height = .fill(), .direction = .column }, .{});
            try View.appendForOwner(cx, scope, cx.root.?, &store, .{ .group = 7 });
            settleCard(cx);
            const original = find(cx.root.?, store.records.items[0].testId()).?;
            try std.testing.expectEqualStrings("命令已结束", find(original, "ai.execution.result.summary").?.getText().?.content);
            try std.testing.expectEqualStrings("退出码 0", find(original, "ai.execution.result.process").?.getText().?.content);
            try std.testing.expectEqualStrings("RECORDED_EXECUTION_END\n", find(original, "ai.execution.result.terminal_output").?.getText().?.content);
            try std.testing.expectEqualStrings("本次终端输出 · 已保存", find(original, "ai.execution.result.output_scope").?.getText().?.content);
            try std.testing.expectEqualStrings("printf original-command", find(original, "ai.execution.result.command").?.getText().?.content);
            try std.testing.expectEqualStrings(initial, store.records.items[0].host.?.content);
            try std.testing.expectEqualStrings(complete, store.records.items[1].host.?.content);
            try std.testing.expectEqualStrings("INITIAL_OUTPUT", store.records.items[0].execution.?.terminal_output);
            const input_card = find(cx.root.?, store.records.items[2].testId()).?;
            try std.testing.expectEqualStrings("输入结果 · 输入已消费", find(input_card, "ai.execution.result.summary").?.getText().?.content);
            try std.testing.expectEqualStrings("输入类型 · 安全输入", find(input_card, "ai.execution.result.input_type").?.getText().?.content);
            try std.testing.expect(find(input_card, "ai.execution.result.input_sequence") == null);
            inline for (.{ "process", "terminal_output", "output_label", "copy_output", "copy_command", "stop", "takeover", "view_terminal" }) |suffix| try std.testing.expect(find(input_card, "ai.execution.result." ++ suffix) == null);
            const title = find(input_card, "ai.execution.result.title").?.globalRect();
            const icon = find(input_card, "ai.execution.result.icon").?.globalRect();
            try std.testing.expect(@abs(icon.y + icon.h / 2 - title.y - title.h / 2) < 0.1 and icon.x + icon.w < title.x);
            try std.testing.expectEqual(@as(f32, 0), input_card.style.border.width);
            try std.testing.expectEqual(@as(u8, 255), find(input_card, "ai.execution.result.summary").?.getText().?.color.a);
            try expectNoInputSecret(cx.root.?);
            store.records.items[0].execution_details_expanded = true;
            var clone = try store.cloneTurns(&.{.{ .user = false, .text = @constCast(""), .turn = .{ .id = 42 } }});
            defer clone.deinit();
            try std.testing.expect(clone.records.items[0].execution_details_expanded);
            try std.testing.expect(clone.executionProjection(clone.records.items[0]).?.intervalRecorded());
            try std.testing.expectEqualStrings("输入已消费", clone.executionProjection(clone.records.items[2]).?.statusLabel());
        }
    }
}

test "execution input Store to view preserves queued pending cancelled failed and unknown outcomes" {
    const terminal = @import("host/terminal_execution.zig");
    const Stage = @FieldType(terminal.InputReceipt, "stage");
    const Status = @import("ai/plugin_tools.zig").Status;
    for ([_]struct { stage: ?Stage, kind: terminal.InputKind = .host_secret, status: Status = .succeeded, label: []const u8, failure: bool = false }{
        .{ .stage = .written, .kind = .text, .label = "输入结果 · 输入已写入终端" },
        .{ .stage = .queued, .label = "输入结果 · 输入已排队" },
        .{ .stage = .awaiting_host_secret, .label = "输入结果 · 等待安全输入" },
        .{ .stage = .cancelled_unsent, .label = "输入结果 · 输入未提交 · 已取消" },
        .{ .stage = .outcome_unknown, .label = "输入结果 · 输入结果待核实", .failure = true },
        .{ .stage = .consumed, .status = .outcome_unknown, .label = "输入结果 · 输入结果待核实", .failure = true },
        .{ .stage = null, .status = .failed, .label = "输入结果 · 输入提交失败", .failure = true },
    }) |case| {
        var store = facts.Store.init(a);
        defer store.deinit();
        const input = try std.json.Stringify.valueAlloc(a, .{ .execution_ref = "x1:0123456789abcdef0123456789abcdef", .input_receipt = if (case.stage) |stage| terminal.InputReceipt{ .input_sequence = 5, .wait_sequence = if (case.kind == .text) terminal.stream_wait_sequence else 3, .kind = case.kind, .stage = stage } else null, .error_code = if (case.failure) @as(?[]const u8, "InputAcknowledgementUnknown") else null, .text = "PRIVATE_INPUT_SENTINEL", .output = "PRIVATE_INPUT_SENTINEL" }, .{});
        defer a.free(input);
        const receipt: @import("ai/host_tools.zig").Receipt = .{ .conversation_id = .generate(), .task_id = .generate(), .operation_id = 1, .binding_revision = 1 };
        var run = loop.Loop.init(a, .{ .owner = .{ .group = 7 }, .members = .{} }, 42, .{});
        try appendInputProjectionFixture(&run, receipt, "input-outcome", "host.send_execution_input", "{\"text\":\"PRIVATE_INPUT_SENTINEL\"}", input, case.status);
        _ = try store.capture(&run, &.{});
        run.deinit();
        store.records.items[0].expanded = true;
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        cx.root = try @import("ui/ai_execution_result_view.zig").mount(cx, scope, &store, store.records.items[0], null, null);
        try std.testing.expectEqualStrings(case.label, find(cx.root.?, "ai.execution.result.summary").?.getText().?.content);
        try std.testing.expect(find(cx.root.?, "ai.execution.result.input_sequence") == null);
        try std.testing.expectEqual(case.failure, find(cx.root.?, "ai.execution.result.failure") != null);
        if (case.failure) try std.testing.expectEqualStrings("InputAcknowledgementUnknown", store.records.items[0].execution.?.failure.?);
        try std.testing.expect(find(cx.root.?, "ai.execution.result.output_label") == null);
        try expectNoInputSecret(cx.root.?);
    }
}

test "execution result native card preserves real target recording output and reachable actions across themes and sizes" {
    const Execution = @import("ui/ai_execution_result_view.zig");
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);
    const long_output = try std.mem.join(a, "\n", &@as([30][]const u8, @splat("ACTUAL_LONG_TERMINAL_OUTPUT with original spacing and a very long line for horizontal scrolling")));
    defer a.free(long_output);
    inline for (.{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        for ([_]f32{ 572, 332 }) |width| {
            var record = executionFixture(.running, long_output);
            record.expanded = false;
            defer record.deinit();
            var store = facts.Store.init(a);
            defer store.records.deinit(a);
            try store.records.append(a, &record);
            var recorder: ExecutionRecorder = .{};
            const cx = try ui.Cx.init(a, std.testing.io);
            defer cx.deinit();
            cx.setTheme(theme.widgetTheme(name));
            cx.reduced_motion = true;
            cx.setViewport(width, 480);
            const scope = try ui.Scope.init(a, null, cx.owner);
            defer scope.dispose();
            cx.root = try ui.box(cx, .{ .width = .{ .px = width }, .height = .fill(), .direction = .column }, .{});
            const root = try Execution.mount(cx, scope, &store, &record, .{ .context = &recorder, .perform = ExecutionRecorder.perform }, null);
            try cx.root.?.appendChild(a, root);
            for (0..4) |_| {
                cx.layout();
                _ = cx.render();
            }
            try std.testing.expect(!record.expanded);
            try std.testing.expectEqual(@as(f32, 32), root.globalRect().h);
            try std.testing.expect(find(root, "ai.execution.result.elapsed").?.style.display == .none);
            find(root, "ai.execution.result.header").?.behavior.events.on_click.?.invoke();
            settleCard(cx);
            try std.testing.expect(record.expanded);
            try std.testing.expect(root.globalRect().h > 32);
            try std.testing.expect(find(root, "ai.execution.result.elapsed").?.style.display == .flex);
            const title = find(root, "ai.execution.result.title").?.globalRect();
            const icon = find(root, "ai.execution.result.icon").?.globalRect();
            const separator = find(root, "ai.execution.result.separator").?.globalRect();
            const summary = find(root, "ai.execution.result.summary").?.globalRect();
            const elapsed = find(root, "ai.execution.result.elapsed").?;
            try std.testing.expectEqual(ui.TextAlign.end, elapsed.getText().?.text_align);
            try std.testing.expectApproxEqAbs(@as(f32, 6), separator.x - title.x - title.w, 0.1);
            try std.testing.expectApproxEqAbs(@as(f32, 6), summary.x - separator.x - separator.w, 0.1);
            try std.testing.expectApproxEqAbs(width - 12, elapsed.globalRect().x + elapsed.globalRect().w, 0.1);
            const body = find(root, "ai.execution.result.details").?.globalRect();
            const footer = find(root, "ai.execution.result.footer").?.globalRect();
            try std.testing.expect(@abs(icon.y + icon.h / 2 - title.y - title.h / 2) < 0.1);
            try std.testing.expect(icon.x + icon.w < title.x);
            try std.testing.expectEqual(@as(f32, 150), body.h);
            try std.testing.expect(footer.y >= body.y + body.h and footer.y + footer.h <= 480);
            try std.testing.expectEqualStrings("运行中", find(root, "ai.execution.result.summary").?.getText().?.content);
            try std.testing.expect(std.mem.indexOf(u8, find(root, "ai.execution.result.target").?.getText().?.content, record.execution.?.target_label) != null);
            try std.testing.expectEqualStrings(long_output, find(root, "ai.execution.result.terminal_output").?.getText().?.content);
            try std.testing.expect(find(root, "ai.execution.result.process") == null);
            inline for (.{ .{ "ai.execution.result.view_terminal", "查看终端" }, .{ "ai.execution.result.stop", "停止执行" }, .{ "ai.execution.result.takeover", "接管输入" } }) |action| {
                const button = find(root, action[0]).?;
                const rect = button.globalRect();
                try std.testing.expect(rect.x >= footer.x and rect.x + rect.w <= footer.x + footer.w + 0.1);
                if (std.mem.eql(u8, action[0], "ai.execution.result.view_terminal")) {
                    try std.testing.expectEqualStrings(action[1], button.behavior.interaction.a11y.?.label.?);
                    try std.testing.expectEqual(@as(f32, 24), rect.w);
                } else {
                    const label = labelNode(button, action[1]).?.globalRect();
                    try std.testing.expect(label.x >= rect.x and label.x + label.w <= rect.x + rect.w + 0.1);
                }
            }
            const output_before = find(root, "ai.execution.result.terminal_output").?.globalRect();
            cx.handleScroll(.{ .x = body.x + body.w / 2, .y = body.y + body.h / 2, .dy = -100000, .dx = 0 });
            cx.layout();
            try std.testing.expect(find(root, "ai.execution.result.terminal_output").?.globalRect().y < output_before.y);
            try std.testing.expectEqual(footer, find(root, "ai.execution.result.footer").?.globalRect());
            const collection = find(root, "ai.execution.result.collection_details").?;
            try std.testing.expect(collection.style.display == .none);
            find(root, "ai.execution.result.details_toggle").?.behavior.events.on_click.?.invoke();
            cx.layout();
            try std.testing.expect(record.execution_details_expanded);
            try std.testing.expect(collection.style.display == .flex);
            const metadata = collection.globalRect();
            cx.handleScroll(.{ .x = metadata.x + 10, .y = metadata.y + metadata.h / 2, .dy = -100000, .dx = 0 });
            cx.layout();
            const recording = find(root, "ai.execution.result.recording_id").?.globalRect();
            try std.testing.expect(recording.y >= metadata.y and recording.y + recording.h <= metadata.y + metadata.h + 0.1);
            find(root, "ai.execution.result.details_toggle").?.behavior.events.on_click.?.invoke();
            cx.layout();
            try std.testing.expect(!record.execution_details_expanded);
            find(root, "ai.execution.result.view_terminal").?.behavior.events.on_click.?.invoke();
            try std.testing.expectEqual(@as(usize, 1), recorder.calls);
            try std.testing.expect(recorder.target.?.session.eql(record.execution.?.target.?));
            try std.testing.expect(recorder.target.?.execution_id.eql(record.execution.?.execution_id.?));
            try std.testing.expect(recorder.target.?.conversation_id.eql(record.execution.?.conversation_id));
            try std.testing.expect(recorder.target.?.task_id.eql(record.execution.?.task_id));
        }
    }
}

test "execution result queued controls recheck same execution latest receipt and never stop a completed or handed off command" {
    const Execution = @import("ui/ai_execution_result_view.zig");
    var record = executionFixture(.running, "partial output");
    defer record.deinit();
    var store = facts.Store.init(a);
    defer store.records.deinit(a);
    try store.records.append(a, &record);
    var recorder: ExecutionRecorder = .{};
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
    const mounted = try Execution.mount(cx, scope, &store, &record, .{ .context = &recorder, .perform = ExecutionRecorder.perform }, null);
    try cx.root.?.appendChild(a, mounted);
    const old_stop = find(cx.root.?, "ai.execution.result.stop").?;
    const old_takeover = find(cx.root.?, "ai.execution.result.takeover").?;
    var latest = record;
    latest.execution.?.input_handed_off = true;
    latest.execution.?.has_input_grant = false;
    latest.execution.?.terminal_output = "continued after takeover";
    try store.records.append(a, &latest);
    old_stop.behavior.events.on_click.?.invoke();
    old_takeover.behavior.events.on_click.?.invoke();
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    latest.execution.?.state = .sealed;
    latest.execution.?.process = .{ .exit_code = 3, .foreground_finished = true };
    latest.execution.?.recording_settled = true;
    old_stop.behavior.events.on_click.?.invoke();
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    const completed = try Execution.mount(cx, scope, &store, &record, .{ .context = &recorder, .perform = ExecutionRecorder.perform }, null);
    try cx.root.?.appendChild(a, completed);
    try std.testing.expectEqualStrings("退出码 3", find(completed, "ai.execution.result.process").?.getText().?.content);
    try std.testing.expectEqualStrings("continued after takeover", find(completed, "ai.execution.result.terminal_output").?.getText().?.content);
    try std.testing.expect(find(completed, "ai.execution.result.stop") == null and find(completed, "ai.execution.result.takeover") == null);
}

test "execution result active stop and takeover callbacks receive original full authority without claiming success" {
    const Execution = @import("ui/ai_execution_result_view.zig");
    inline for (.{ .{ "ai.execution.result.stop", Execution.Action.stop }, .{ "ai.execution.result.takeover", Execution.Action.takeover } }) |action| {
        var record = executionFixture(.running, "actual output");
        defer record.deinit();
        var store = facts.Store.init(a);
        defer store.records.deinit(a);
        try store.records.append(a, &record);
        var recorder: ExecutionRecorder = .{};
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
        const mounted = try Execution.mount(cx, scope, &store, &record, .{ .context = &recorder, .perform = ExecutionRecorder.perform }, null);
        try cx.root.?.appendChild(a, mounted);
        find(cx.root.?, action[0]).?.behavior.events.on_click.?.invoke();
        try std.testing.expectEqual(@as(usize, 1), recorder.calls);
        try std.testing.expectEqual(action[1], recorder.action.?);
        try std.testing.expect(recorder.target.?.session.eql(record.execution.?.target.?));
        try std.testing.expect(recorder.target.?.execution_id.eql(record.execution.?.execution_id.?));
        try std.testing.expectEqual(.running, record.execution.?.state.?);
        try std.testing.expectEqual(.none, find(cx.root.?, "ai.execution.result.action_feedback").?.style.display);
        find(cx.root.?, action[0]).?.behavior.events.on_click.?.invoke();
        try std.testing.expectEqual(@as(usize, 1), recorder.calls);
    }
}

test "execution result preflight refusal shows user readable reason without raw host metadata or fabricated execution" {
    try expectExecutionPreflightRefusal(
        "{\"error_code\":\"IntegrationUnavailable\",\"side_effect_started\":false,\"local_released\":true,\"remote_effect_unknown\":false}",
        "当前终端的执行能力不可用。",
        "未取得输出，无法确认命令是否产生了输出。",
    );
    try expectExecutionPreflightRefusal(
        "{\"error_code\":\"ShellContextRequired\",\"state\":\"cancelled_unsent\",\"side_effect_started\":false,\"local_released\":true,\"remote_effect_unknown\":false}",
        "命令未发送。请让 AI 重新读取同一终端，确认仍是原目标内层 Shell，再使用读到的 Shell 标识与版本提交。",
        "命令未派发，没有执行输出。",
    );
}

fn expectExecutionPreflightRefusal(body: []const u8, reason: []const u8, output: []const u8) !void {
    const Execution = @import("ui/ai_execution_result_view.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const receipt: @import("ai/host_tools.zig").Receipt = .{ .conversation_id = .generate(), .task_id = .generate(), .operation_id = 42, .binding_revision = 2 };
    var record = executionFixture(.running, "");
    defer record.deinit();
    record.execution = try facts.execution_projection.parse(arena.allocator(), "host.run_in_terminal", "{\"command\":\"not-sent\"}", .rejected, receipt, body);
    var store = facts.Store.init(a);
    defer store.records.deinit(a);
    try store.records.append(a, &record);
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(332, 358);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
    const mounted = try Execution.mount(cx, scope, &store, &record, null, null);
    try cx.root.?.appendChild(a, mounted);
    cx.root.?.setStyleInline(a, .{ .width = .{ .px = 332 } });
    for (0..4) |_| {
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqualStrings("未执行 · 已拒绝", find(cx.root.?, "ai.execution.result.summary").?.getText().?.content);
    try std.testing.expectEqualStrings(reason, find(cx.root.?, "ai.execution.result.failure").?.getText().?.content);
    try std.testing.expectEqualStrings(output, find(cx.root.?, "ai.execution.result.output_label").?.getText().?.content);
    try std.testing.expect(find(cx.root.?, "ai.execution.result.target").?.globalRect().w > 0);
    try std.testing.expect(find(cx.root.?, "ai.execution.result.execution_id") == null);
    try std.testing.expect(find(cx.root.?, "ai.execution.result.process") == null);
    try std.testing.expect(find(cx.root.?, "ai.execution.result.view_terminal") == null);
    try std.testing.expect(find(cx.root.?, "ai.execution.result.stop") == null);
    try std.testing.expect(find(cx.root.?, "ai.execution.result.takeover") == null);
}

test "execution interval native result separates saved observation foreground failure attribution and handed off running state" {
    const Execution = @import("ui/ai_execution_result_view.zig");
    const terminal = @import("host/terminal_execution.zig");
    const Case = struct { source: terminal.CompletionSource = .private_protocol, state: terminal.State = .interval_recorded, attribution: terminal.OutputAttribution, exit: ?u8 = 0, saved: bool = true, failed: bool = false, handed_off: bool = false };
    for ([_]Case{
        .{ .source = .shell_reported, .attribution = .unverified },
        .{ .source = .shell_reported, .attribution = .unverified, .exit = 7 },
        .{ .attribution = .unverified },
        .{ .attribution = .no_concurrent_owner_observed },
        .{ .attribution = .concurrent_observed },
        .{ .attribution = .unverified, .exit = 7 },
        .{ .state = .recording_degraded, .attribution = .unverified, .exit = 7, .saved = false, .failed = true },
        .{ .state = .running, .attribution = .unverified, .exit = null, .saved = false, .handed_off = true },
    }) |case| {
        var record = executionFixture(case.state, "ACTUAL_OBSERVED_BYTES\n");
        defer record.deinit();
        const projection = &record.execution.?;
        projection.completion_source = case.source;
        projection.output_scope = .session_interval;
        projection.output_attribution = case.attribution;
        projection.output_attribution_reason = if (case.attribution == .concurrent_observed) "BackgroundJobsObserved" else null;
        projection.interval_saved = case.saved;
        projection.recording_settled = case.saved;
        projection.recording_failed = case.failed;
        projection.input_handed_off = case.handed_off;
        projection.process = if (case.exit) |code| .{ .foreground_finished = true, .exit_code = code } else null;
        var store = facts.Store.init(a);
        defer store.records.deinit(a);
        try store.records.append(a, &record);
        var recorder: ExecutionRecorder = .{};
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setViewport(332, 358);
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
        const root = try Execution.mount(cx, scope, &store, &record, .{ .context = &recorder, .perform = ExecutionRecorder.perform }, null);
        try cx.root.?.appendChild(a, root);
        root.setStyleInline(a, .{ .width = .{ .px = 332 } });
        for (0..4) |_| {
            cx.layout();
            _ = cx.render();
        }
        try std.testing.expect(find(root, "ai.execution.result.collection_details").?.style.display == .none);
        try std.testing.expectEqual(case.attribution == .concurrent_observed, find(root, "ai.execution.result.uncertainty") != null);
        try std.testing.expectEqualStrings("终端输出", find(root, "ai.execution.result.output_label").?.getText().?.content);
        try std.testing.expectEqualStrings(projection.attributionLabel(), find(root, "ai.execution.result.output_attribution").?.getText().?.content);
        try std.testing.expectEqualStrings(if (case.saved) "本次终端输出 · 已保存" else if (case.failed) "本次终端输出 · 保存失败" else "本次终端输出 · 保存待确认", find(root, "ai.execution.result.output_scope").?.getText().?.content);
        try std.testing.expect(std.mem.indexOf(u8, find(root, "ai.execution.result.output_limit").?.getText().?.content, "后台任务可能继续输出") != null);
        try std.testing.expect(std.mem.indexOf(u8, find(root, "ai.execution.result.summary").?.getText().?.content, "封存") == null);
        if (case.exit) |code| {
            const expected = try std.fmt.allocPrint(a, "退出码 {d}", .{code});
            defer a.free(expected);
            try std.testing.expectEqualStrings(expected, find(root, "ai.execution.result.process").?.getText().?.content);
            if (code != 0 and !case.failed) try std.testing.expect(std.mem.indexOf(u8, find(root, "ai.execution.result.summary").?.getText().?.content, "执行失败") != null);
        } else {
            try std.testing.expect(find(root, "ai.execution.result.process") == null);
            try std.testing.expectEqualStrings("用户已接管 · 命令继续运行", find(root, "ai.execution.result.summary").?.getText().?.content);
        }
        try std.testing.expect(find(root, "ai.execution.result.stop") == null and find(root, "ai.execution.result.takeover") == null);
        find(root, "ai.execution.result.view_terminal").?.behavior.events.on_click.?.invoke();
        try std.testing.expectEqual(@as(usize, 1), recorder.calls);
        try std.testing.expect(recorder.target.?.session.eql(projection.target.?));
        try std.testing.expect(recorder.target.?.conversation_id.eql(projection.conversation_id) and recorder.target.?.task_id.eql(projection.task_id));
        try std.testing.expect(recorder.target.?.execution_id.eql(projection.execution_id.?));
        try std.testing.expect(find(root, "ai.execution.result.details").?.globalRect().h <= 150);
        const title = find(root, "ai.execution.result.title").?.globalRect();
        const icon = find(root, "ai.execution.result.icon").?.globalRect();
        try std.testing.expect(@abs(icon.y + icon.h / 2 - title.y - title.h / 2) < 0.1);
    }
}

test "execution effect state warning renders separately from process completion" {
    const Execution = @import("ui/ai_execution_result_view.zig");
    const terminal = @import("host/terminal_execution.zig");
    var record = executionFixture(.interval_recorded, "ACTUAL_OBSERVED_BYTES\n");
    defer record.deinit();
    const projection = &record.execution.?;
    projection.process = .{ .foreground_finished = true, .exit_code = 130 };
    projection.stop_requested = true;
    projection.effect_state = .partial_possible;
    try std.testing.expectEqual(terminal.EffectState.partial_possible, projection.effect_state);
    var store = facts.Store.init(a);
    defer store.records.deinit(a);
    try store.records.append(a, &record);
    var recorder: ExecutionRecorder = .{};
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(332, 358);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
    const root = try Execution.mount(cx, scope, &store, &record, .{ .context = &recorder, .perform = ExecutionRecorder.perform }, null);
    try cx.root.?.appendChild(a, root);
    root.setStyleInline(a, .{ .width = .{ .px = 332 } });
    for (0..4) |_| {
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqualStrings("命令已中断", find(root, "ai.execution.result.summary").?.getText().?.content);
    try std.testing.expectEqualStrings("副作用 · 可能已部分生效，请先只读核对目标状态", find(root, "ai.execution.result.effect_state").?.getText().?.content);
}

fn settleCard(cx: *ui.Cx) void {
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
}
fn cardScrollState(node: *ui.Node) *ui.widgets.scroll_area.ScrollState {
    const context: *ui.widgets.scroll_area.ScrollEventCtx = @ptrCast(@alignCast(node.behavior.events.event_context.?));
    return context.state;
}

test "PATCH card scroll restores tool and execution positions after input and safely outlives record removal" {
    const long_line = "READING_POSITION_0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    const output = try std.mem.join(a, "\n", &@as([30][]const u8, @splat(long_line)));
    defer a.free(output);
    inline for (.{ false, true }) |execution| {
        var record = executionFixture(.running, output);
        var record_alive = true;
        defer if (record_alive) record.deinit();
        record.command = long_line;
        if (!execution) {
            record.execution = null;
            record.name = "host.get_current_context";
            record.host = .{ .status = .succeeded, .content = output, .receipt = .{ .conversation_id = .generate(), .task_id = .generate(), .operation_id = 42, .binding_revision = 1 } };
        }
        var store = facts.Store.init(a);
        defer store.records.deinit(a);
        try store.records.append(a, &record);
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.reduced_motion = true;
        cx.setViewport(400, 400);
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .column }, .{});
        const parent = try ui.Scope.init(a, null, cx.owner);
        defer parent.dispose();
        var scope = try parent.childScope();
        var card = if (execution) try @import("ui/ai_execution_result_view.zig").mount(cx, scope, &store, &record, null, null) else (try View.State.mount(cx, scope, &record)).root;
        try cx.root.?.appendChild(a, card);
        settleCard(cx);
        const body_id = if (execution) "ai.execution.result.details" else "ai.tool.result.details";
        const output_id = if (execution) "ai.execution.result.terminal_output" else "ai.tool.result.stdout";
        var body = find(card, body_id).?;
        const viewport = body.globalRect();
        cx.handleScroll(.{ .x = viewport.x + 30, .y = viewport.y + viewport.h / 2, .dx = 0, .dy = -40 });
        settleCard(cx);
        var text = find(card, output_id).?;
        const text_rect = text.globalRect();
        cx.handleScroll(.{ .x = viewport.x + 40, .y = @min(viewport.y + viewport.h - 5, @max(viewport.y + 5, text_rect.y + 10)), .dx = -55, .dy = 0 });
        settleCard(cx);
        const horizontal = text.parent.?.parent.?;
        try std.testing.expect(cardScrollState(horizontal).scroll_x > 0);
        // Dispose immediately after vertical input, before the next layout hook.
        cx.handleScroll(.{ .x = viewport.x + 30, .y = viewport.y + viewport.h / 2, .dx = 0, .dy = -20 });
        const saved_y = cardScrollState(body).scroll_y;
        const saved_x = cardScrollState(horizontal).scroll_x;
        try std.testing.expect(saved_y >= 60 and saved_x > 0);
        scope.dispose();
        cx.detachChild(cx.root.?, card);
        cx.destroyDetached(card);
        scope = try parent.childScope();
        card = if (execution) try @import("ui/ai_execution_result_view.zig").mount(cx, scope, &store, &record, null, null) else (try View.State.mount(cx, scope, &record)).root;
        try cx.root.?.appendChild(a, card);
        settleCard(cx);
        body = find(card, body_id).?;
        text = find(card, output_id).?;
        try std.testing.expectApproxEqAbs(saved_y, cardScrollState(body).scroll_y, 0.1);
        try std.testing.expectApproxEqAbs(saved_x, cardScrollState(text.parent.?.parent.?).scroll_x, 0.1);
        // Rollback can release the record before the old UI scope is disposed.
        record.deinit();
        record_alive = false;
        scope.dispose();
    }
}

test "PATCH card scroll resets output positions when selecting another original target" {
    const long_line = "SCOPED_OUTPUT_000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    const output = try std.mem.join(a, "\n", &@as([20][]const u8, @splat(long_line)));
    defer a.free(output);
    var targets = [_]facts.Target{
        .{ .result = .{ .session_id = 101, .status = .succeeded, .stdout = output }, .label = "first" },
        .{ .result = .{ .session_id = 102, .status = .succeeded, .stdout = output }, .label = "second" },
    };
    var record: facts.Record = .{ .arena = .init(a), .owner = .{ .group = 7 }, .turn_id = 1, .call_id = "target-scroll", .name = "run_command", .arguments = "{}", .command = long_line, .arguments_hash = @splat(0), .targets = &targets, .dispatched = true, .expanded = true };
    defer record.deinit();
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.reduced_motion = true;
    cx.setViewport(400, 400);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const view = try View.State.mount(cx, scope, &record);
    cx.root = view.root;
    view.root.setStyleInline(a, .{ .width = .{ .px = 400 } });
    settleCard(cx);
    const body = view.body.globalRect();
    cx.handleScroll(.{ .x = body.x + 20, .y = body.y + body.h / 2, .dx = 0, .dy = -100 });
    settleCard(cx);
    try std.testing.expect(cardScrollState(view.body).scroll_y > 0);
    try view.select(1);
    settleCard(cx);
    try std.testing.expectEqual(@as(usize, 1), record.selected);
    try std.testing.expectEqual(@as(f32, 0), cardScrollState(view.body).scroll_y);
    try std.testing.expectEqual(@as(f32, 0), view.stdout_scroll.scroll_x);
    try std.testing.expectEqual(@as(f32, 0), view.stderr_scroll.scroll_x);
}

test "tool step undispatched request does not invent an execution duration" {
    const Step = @import("ui/ai_step_view.zig");
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    var expanded = false;
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});
    const mounted = try Step.mount(cx, scope, .{ .title = "工具请求", .projection = "已拒绝 · 未执行", .detail = "用户拒绝本次命令。", .phase = .rejected, .elapsed_ms = 0, .show_elapsed = false, .expanded = &expanded });
    try cx.root.?.appendChild(a, mounted);
    cx.layout();
    try std.testing.expect(find(cx.root.?, "ai.step.elapsed").?.style.display == .none);
    try std.testing.expectEqualStrings("工具请求", find(cx.root.?, "ai.step.title").?.getText().?.content);
}

test "tool action live and result cards share parameter labels while identifiers stay in disclosure" {
    const Step = @import("ui/ai_step_view.zig");
    const raw = "{\"session_ids\":[101],\"observation_id\":1,\"action\":\"click\",\"count\":2,\"x\":20,\"y\":30}";
    var encoded: [64]u8 = undefined;
    const name = try @import("ai/plugin_tools.zig").encodeName(&encoded, "bmc_ikvm.pointer");
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 700);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const root = try ui.box(cx, .{ .width = .{ .px = 520 }, .height = .fill(), .direction = .column }, .{});
    cx.root = root;
    var expanded = false;
    const live = try Step.mount(cx, scope, .{ .title = "工具调用", .tool_name = name, .tool_arguments = raw, .projection = "请求失败 · 未执行", .projection_is_status = true, .detail = "完整调用详情", .phase = .failed, .elapsed_ms = 0, .expanded = &expanded });
    try root.appendChild(a, live);
    var record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "action-card", .name = name, .arguments = raw, .command = raw, .arguments_hash = @splat(7), .targets = &.{}, .dispatched = false };
    defer record.deinit();
    const result = try View.State.mount(cx, scope, &record);
    try root.appendChild(a, result.root);
    for (0..4) |_| {
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqualStrings("双击远程画面", find(live, "ai.step.title").?.getText().?.content);
    try std.testing.expectEqualStrings("双击远程画面", find(result.root, "ai.tool.result.title").?.getText().?.content);
    try std.testing.expectEqualStrings("工具：bmc_ikvm.pointer", find(live, "ai.step.tool_id").?.getText().?.content);
    try std.testing.expectEqualStrings("工具：bmc_ikvm.pointer", find(result.root, "ai.tool.result.tool").?.getText().?.content);
    try std.testing.expectEqual(@as(f32, 32), live.globalRect().h);
    try std.testing.expectEqual(@as(f32, 32), result.root.globalRect().h);
    try std.testing.expectEqualStrings(raw, find(result.root, "ai.tool.result.command").?.getText().?.content);
    try std.testing.expectEqualStrings(raw, record.arguments);
    find(live, "ai.step.header").?.behavior.events.on_click.?.invoke();
    find(result.root, "ai.tool.result.header").?.behavior.events.on_click.?.invoke();
    for (0..16) |_| {
        cx.frame_time_ms += 20;
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expect(live.globalRect().h > 32);
    try std.testing.expect(result.root.globalRect().h > 32);
}

test "readonly verification card captures original call target and preserves evidence across retained turns" {
    const VerificationView = @import("ui/ai_verification_view.zig");
    const V = facts.Verification;
    const owner: @import("host/identity.zig").SessionHandle = .{ .session_id = @fromBackingInt(101), .generation = 3 };
    const scope_value: @import("ai/tool_scope.zig").Scope = .{ .owner = .{ .session = 101 }, .members = .{ .ids = .{101} ++ @as([15]u64, @splat(0)), .len = 1 } };
    var run = loop.Loop.init(a, scope_value, 77, .{});
    defer run.deinit();
    const arguments = "{\"session_ids\":[101],\"command\":\"df -h\"}";
    const anchor: V.Anchor = .{ .owner = owner, .operation_key = .{ .owner = .{ .session = owner }, .operation_id = 9 }, .service = .{ .resource_owner = .{ .session = owner }, .origin_session = owner, .kind = .exec, .binding_id = 7, .binding_generation = 2 }, .turn_id = 77, .call_hash = V.digest("original"), .arguments_hash = V.digest(arguments) };
    var outcome = try loop.Outcome.copy(a, &.{.{ .session_id = 101, .status = .unknown, .transport = .ssh, .stdout = "original partial output", .remote_effect_unknown = true, .local_released = false }});
    outcome.verification = anchor;
    try run.records.append(run.arena.allocator(), .{ .key = .{ .owner = scope_value.owner, .turn_id = 77, .call_id = "original" }, .name = "run_command", .arguments = arguments, .arguments_hash = V.digest(arguments), .dispatched = true, .outcome = outcome });
    var store = facts.Store.init(a);
    defer store.deinit();
    try std.testing.expect(try store.capture(&run, &.{.{ .owner = owner, .label = "original-server" }}));
    const record = store.records.items[0];
    const Probe = struct {
        count: usize = 0,
        ticket: ?VerificationView.Ticket = null,
        fn open(_: *@This()) void {}
        fn enqueue(raw: *anyopaque, ticket: VerificationView.Ticket) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            self.ticket = ticket;
        }
    };
    var probe: Probe = .{};
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(360, 400);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    try VerificationView.mount(cx, scope, cx.root.?, record, .{ .context = &probe, .enqueue = Probe.enqueue });
    cx.layout();
    const button = find(cx.root.?, "ai.verification.check").?;
    const rect = button.globalRect();
    cx.handleClick(rect.x + rect.w / 2, rect.y + rect.h / 2);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expectEqual(@as(u64, 77), probe.ticket.?.turn_id);
    try std.testing.expectEqual(@as(?usize, 0), probe.ticket.?.target_index);
    try std.testing.expectEqualSlices(u8, &V.digest("original"), &probe.ticket.?.call_hash);
    try std.testing.expect(std.meta.eql(anchor, probe.ticket.?.resolve(record).?));
    var queued = probe.ticket.?;
    queued.anchor.?.owner.generation += 1;
    try std.testing.expect(queued.resolve(record) == null);
    queued = probe.ticket.?;
    queued.target_index = 1;
    try std.testing.expect(queued.resolve(record) == null);
    queued = probe.ticket.?;
    queued.anchor = null;
    try std.testing.expect(queued.resolve(record) == null);
    record.targets[0].verification.?.service.binding_generation += 1;
    try std.testing.expect(probe.ticket.?.resolve(record) == null);
    record.targets[0].verification = anchor;
    record.targets[0].source.?.generation += 1;
    try std.testing.expect(probe.ticket.?.resolve(record) == null);
    record.targets[0].source = owner;
    // Host observations cannot borrow another conversation's retained anchor.
    var host_record = record.*;
    host_record.targets = &.{};
    host_record.error_status = .unknown;
    var host_anchor = anchor;
    host_anchor.service.kind = .terminal;
    host_anchor.operation_key = null;
    host_anchor.execution_id = @import("host/identity.zig").ExecutionId.generate();
    host_anchor.context = .{ .conversation_id = .generate(), .task_id = .generate(), .binding = scope_value.owner, .binding_revision = 1, .grant_revision = 1 };
    host_record.verification = host_anchor;
    host_record.conversation_id = host_anchor.context.?.conversation_id;
    var host_ticket = probe.ticket.?;
    host_ticket.target_index = null;
    host_ticket.anchor = host_anchor;
    host_ticket.conversation_id = host_record.conversation_id;
    try std.testing.expect(host_ticket.resolve(&host_record) != null);
    host_record.conversation_id = @import("host/identity.zig").ConversationId.generate();
    host_ticket.conversation_id = host_record.conversation_id;
    try std.testing.expect(host_ticket.resolve(&host_record) == null);
    try record.targets[0].checks.append(record.arena.allocator(), .{ .anchor = anchor, .observed_at_ms = 1000, .exit_code = 0, .local_released = true });
    var copy = try store.cloneTurns(&.{.{ .user = false, .text = @constCast(""), .turn = .{ .id = 77 } }});
    defer copy.deinit();
    const kept = copy.records.items[0].targets[0];
    try std.testing.expect(std.meta.eql(anchor, kept.verification.?));
    try std.testing.expectEqual(@as(usize, 1), kept.checks.items.items.len);
    try std.testing.expectEqual(loop.Status.unknown, kept.result.status);
    try std.testing.expect(kept.result.remote_effect_unknown and !kept.result.local_released);
    try std.testing.expectEqualStrings("original partial output", kept.result.stdout);
    try std.testing.expect(copy.records.items[0].hasUnknown());
    // Retained unknowns still block a new plan when no live Loop is available.
    try std.testing.expect(copy.hasUnknownFor(scope_value.owner, 77));
    try std.testing.expect(copy.hasUnknownFor(null, 77));
    try std.testing.expect(!copy.hasUnknownFor(scope_value.owner, 78));
    try std.testing.expect(!copy.hasUnknownFor(.{ .group = 101 }, 77));
    const strip = @import("ui/ai_strip_styles.zig");
    try std.testing.expectEqual(strip.State.unknown, strip.project(.{ .pending = false, .busy = false, .failed = false, .unknown = copy.records.items[0].hasUnknown(), .has_answer = true }));
    const indicator = try @import("ui/ai_strip_view.zig").View.mount(cx, scope, cx.on(Probe, &probe, Probe.open));
    try cx.root.?.appendChild(a, indicator.root);
    indicator.update(.{ .x = 0, .y = 0, .w = 360, .h = 40 }, true, .unknown, 0, false);
    try std.testing.expectEqualStrings("打开 AI 助手，执行结果仍待核实", indicator.root.behavior.interaction.a11y.?.label.?);
    try std.testing.expect(ui.Color.eql(strip.color(.unknown, 0, 0), indicator.dots[0].getBackground()));
    indicator.update(.{ .x = 0, .y = 0, .w = 360, .h = 40 }, true, .unknown, 9, false);
    try std.testing.expect(ui.Color.eql(strip.color(.unknown, 0, 0), indicator.dots[0].getBackground()));
}

test "execution and tool step headers apply semantic danger warning and ok colors across themes" {
    const Execution = @import("ui/ai_execution_result_view.zig");
    const ExecStyles = @import("ui/ai_execution_result_styles.zig");
    const Step = @import("ui/ai_step_view.zig");
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);

    inline for (.{ .dark, .light, .sauber }) |name| {
        theme.select(name);
        const c = theme.current();
        const cx = try ui.Cx.init(a, std.testing.io);
        defer cx.deinit();
        cx.setTheme(theme.widgetTheme(name));
        cx.setViewport(420, 600);
        const scope = try ui.Scope.init(a, null, cx.owner);
        defer scope.dispose();
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column }, .{});

        // 1. Execution card: non-zero exit -> danger red icon & summary text.
        {
            var record = executionFixture(.interval_recorded, "err\n");
            defer record.deinit();
            record.expanded = false;
            record.execution.?.process = .{ .foreground_finished = true, .exit_code = 1 };
            var store = facts.Store.init(a);
            defer store.records.deinit(a);
            try store.records.append(a, &record);
            const node = try Execution.mount(cx, scope, &store, &record, null, null);
            try cx.root.?.appendChild(a, node);
            try std.testing.expectEqualStrings("命令执行失败", find(node, "ai.execution.result.summary").?.getText().?.content);
            try std.testing.expectEqual(c.danger_ink, find(node, "ai.execution.result.icon").?.getIcon().?.tint);
            try std.testing.expectEqual(ExecStyles.summaryDanger(cx.tokens).color, find(node, "ai.execution.result.summary").?.getText().?.color);
        }
        // 2. Execution card: rejected / uncertain / interrupted / output warning -> warning yellow icon & summary text.
        {
            var rejected = executionFixture(.cancelled_unsent, "");
            defer rejected.deinit();
            rejected.expanded = false;
            rejected.execution.?.call_status = .rejected;
            var store = facts.Store.init(a);
            defer store.records.deinit(a);
            try store.records.append(a, &rejected);
            const node = try Execution.mount(cx, scope, &store, &rejected, null, null);
            try cx.root.?.appendChild(a, node);
            try std.testing.expectEqual(c.warn_ink, find(node, "ai.execution.result.icon").?.getIcon().?.tint);
            try std.testing.expectEqual(ExecStyles.summaryWarning(cx.tokens).color, find(node, "ai.execution.result.summary").?.getText().?.color);
        }
        {
            var interrupted = executionFixture(.interval_recorded, "");
            defer interrupted.deinit();
            interrupted.expanded = false;
            interrupted.execution.?.stop_requested = true;
            interrupted.execution.?.effect_state = .partial_possible;
            interrupted.execution.?.process = .{ .foreground_finished = true, .exit_code = 130 };
            var store = facts.Store.init(a);
            defer store.records.deinit(a);
            try store.records.append(a, &interrupted);
            const node = try Execution.mount(cx, scope, &store, &interrupted, null, null);
            try cx.root.?.appendChild(a, node);
            try std.testing.expectEqualStrings("命令已中断", find(node, "ai.execution.result.summary").?.getText().?.content);
            try std.testing.expectEqual(c.warn_ink, find(node, "ai.execution.result.icon").?.getIcon().?.tint);
            try std.testing.expectEqual(ExecStyles.summaryWarning(cx.tokens).color, find(node, "ai.execution.result.summary").?.getText().?.color);
        }
        // 3. Execution card: clean exit 0 -> ok green icon, neutral summary text.
        {
            var ok_rec = executionFixture(.interval_recorded, "ok\n");
            defer ok_rec.deinit();
            ok_rec.expanded = false;
            ok_rec.execution.?.process = .{ .foreground_finished = true, .exit_code = 0 };
            var store = facts.Store.init(a);
            defer store.records.deinit(a);
            try store.records.append(a, &ok_rec);
            const node = try Execution.mount(cx, scope, &store, &ok_rec, null, null);
            try cx.root.?.appendChild(a, node);
            try std.testing.expectEqual(c.ok_ink, find(node, "ai.execution.result.icon").?.getIcon().?.tint);
            try std.testing.expectEqual(ExecStyles.summary(cx.tokens).color, find(node, "ai.execution.result.summary").?.getText().?.color);
        }
        // 4. Execution card: running -> neutral icon & neutral summary text.
        {
            var running = executionFixture(.running, "");
            defer running.deinit();
            running.expanded = false;
            var store = facts.Store.init(a);
            defer store.records.deinit(a);
            try store.records.append(a, &running);
            const node = try Execution.mount(cx, scope, &store, &running, null, null);
            try cx.root.?.appendChild(a, node);
            try std.testing.expectEqual(c.fg_2, find(node, "ai.execution.result.icon").?.getIcon().?.tint);
            try std.testing.expectEqual(ExecStyles.summary(cx.tokens).color, find(node, "ai.execution.result.summary").?.getText().?.color);
        }
        // 5. Legacy/generic tool result card distinguishes failure (red) vs rejected (yellow) vs ok (green icon / neutral text).
        {
            var failed_target = [_]facts.Target{.{ .result = .{ .session_id = 101, .status = .failed, .exit = 1 } }};
            var failed_record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "fail", .name = "run_command", .arguments = "{}", .command = "false", .arguments_hash = @splat(0), .targets = &failed_target, .dispatched = true };
            defer failed_record.deinit();
            const failed_view = try View.State.mount(cx, scope, &failed_record);
            try cx.root.?.appendChild(a, failed_view.root);
            try std.testing.expectEqual(c.danger_ink, failed_view.status_icon.?.getIcon().?.tint);
            try std.testing.expectEqual(c.danger_ink, find(failed_view.root, "ai.tool.result.status").?.getText().?.color);

            var rejected_target = [_]facts.Target{.{ .result = .{ .session_id = 101, .status = .rejected } }};
            var rejected_record: facts.Record = .{ .arena = .init(a), .owner = .{ .session = 101 }, .turn_id = 1, .call_id = "rej", .name = "run_command", .arguments = "{}", .command = "rm", .arguments_hash = @splat(0), .targets = &rejected_target, .dispatched = true };
            defer rejected_record.deinit();
            const rejected_view = try View.State.mount(cx, scope, &rejected_record);
            try cx.root.?.appendChild(a, rejected_view.root);
            try std.testing.expectEqual(c.warn_ink, rejected_view.status_icon.?.getIcon().?.tint);
            try std.testing.expectEqual(c.warn_ink, find(rejected_view.root, "ai.tool.result.status").?.getText().?.color);
        }
        // 6. Step view distinguishes failed (red), rejected/warning (yellow), succeeded (green icon / neutral text).
        {
            var expanded = false;
            const failed_step = try Step.mount(cx, scope, .{ .title = "工具调用", .tool_name = "host.run_in_terminal", .projection = "命令执行失败", .projection_is_status = true, .detail = "", .phase = .failed, .elapsed_ms = 10, .expanded = &expanded });
            try cx.root.?.appendChild(a, failed_step);
            try std.testing.expectEqual(c.danger_ink, find(failed_step, "ai.step.status").?.getIcon().?.tint);
            try std.testing.expectEqual(c.danger_ink, find(failed_step, "ai.step.projection").?.getText().?.color);

            const rejected_step = try Step.mount(cx, scope, .{ .title = "工具调用", .tool_name = "host.run_in_terminal", .projection = "未执行 · 已拒绝", .projection_is_status = true, .detail = "", .phase = .rejected, .elapsed_ms = 10, .expanded = &expanded });
            try cx.root.?.appendChild(a, rejected_step);
            try std.testing.expectEqual(c.warn_ink, find(rejected_step, "ai.step.status").?.getIcon().?.tint);
            try std.testing.expectEqual(c.warn_ink, find(rejected_step, "ai.step.projection").?.getText().?.color);

            const warning_step = try Step.mount(cx, scope, .{ .title = "工具调用", .tool_name = "host.run_in_terminal", .projection = "执行状态待核实", .projection_is_status = true, .detail = "", .phase = .failed, .tone = .warning, .elapsed_ms = 10, .expanded = &expanded });
            try cx.root.?.appendChild(a, warning_step);
            try std.testing.expectEqual(c.warn_ink, find(warning_step, "ai.step.status").?.getIcon().?.tint);
            try std.testing.expectEqual(c.warn_ink, find(warning_step, "ai.step.projection").?.getText().?.color);
        }
    }
}
