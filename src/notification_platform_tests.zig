const std = @import("std");
const platform = @import("platform/notifications.zig");
const notifications = @import("host/notification_coordinator.zig");
const a = std.testing.allocator;
const target: notifications.Target = .{
    .owner = .{ .session = .{ .session_id = @fromBackingInt(9_007_199_254_740_993), .generation = 17 } },
    .kind = .ai_ready,
    .operation_id = 9_007_199_254_740_995,
    .attempt_or_turn_id = 19,
};
const authorized: platform.RawSettings = .{ .authorization = 3, .alert_setting = 2, .center_setting = 2, .sound_setting = 1 };
const day: notifications.Clock = .{ .local_minute = 12 * 60, .monotonic_ms = 0 };

const Fake = struct {
    var active: ?*Fake = null;
    capabilities: platform.RawCapabilities = .{ .system_notifications = 1, .authorization_request = 1, .activation = 1, .bell = 1 },
    creates: usize = 0,
    destroys: usize = 0,
    queries: usize = 0,
    requests: usize = 0,
    sends: usize = 0,
    rings: usize = 0,
    polls: usize = 0,
    poll_status: c_int = 0,
    send_status: c_int = 0,
    last_query: u64 = 0,
    last_permission: u64 = 0,
    last_send: u64 = 0,
    last_event: u64 = 0,
    last_target: platform.RawTarget = .{},
    last_body: [512]u8 = @splat(0),
    last_body_len: usize = 0,
    events: [32]platform.RawEvent = undefined,
    written: usize = 0,
    read: usize = 0,

    fn api(self: *Fake) platform.Api {
        active = self;
        return .{ .create = create, .destroy = destroy, .capabilities = capabilitiesFn, .query_settings = query, .request_authorization = request, .send = send, .poll = poll, .ring = ring };
    }
    fn get(handle: *platform.Handle) *Fake {
        return @ptrCast(@alignCast(handle));
    }
    fn create(status: *c_int) callconv(.c) ?*platform.Handle {
        const self = active.?;
        self.creates += 1;
        status.* = 0;
        return @ptrCast(self);
    }
    fn destroy(handle: *platform.Handle) callconv(.c) void {
        get(handle).destroys += 1;
    }
    fn capabilitiesFn(handle: *platform.Handle, out: *platform.RawCapabilities) callconv(.c) c_int {
        out.* = get(handle).capabilities;
        return 0;
    }
    fn query(handle: *platform.Handle, request_id: u64) callconv(.c) c_int {
        const self = get(handle);
        self.queries += 1;
        self.last_query = request_id;
        return 0;
    }
    fn request(handle: *platform.Handle, request_id: u64, explicit: u32) callconv(.c) c_int {
        const self = get(handle);
        if (explicit != 1) return 2;
        self.requests += 1;
        self.last_permission = request_id;
        return 0;
    }
    fn send(handle: *platform.Handle, request_id: u64, event_id: u64, raw_target: *const platform.RawTarget, body: [*]const u8, len: usize) callconv(.c) c_int {
        const self = get(handle);
        self.sends += 1;
        self.last_send = request_id;
        self.last_event = event_id;
        self.last_target = raw_target.*;
        self.last_body_len = @min(len, self.last_body.len);
        @memcpy(self.last_body[0..self.last_body_len], body[0..self.last_body_len]);
        return self.send_status;
    }
    fn poll(handle: *platform.Handle, out: *platform.RawEvent) callconv(.c) c_int {
        const self = get(handle);
        self.polls += 1;
        if (self.poll_status != 0) return self.poll_status;
        if (self.read == self.written) return 0;
        out.* = self.events[self.read];
        self.read += 1;
        return 1;
    }
    fn ring(handle: *platform.Handle) callconv(.c) c_int {
        get(handle).rings += 1;
        return 0;
    }
    fn push(self: *Fake, value: platform.RawEvent) void {
        self.events[self.written] = value;
        self.written += 1;
    }
    fn reportAuthorization(self: *Fake, driver: *platform.Driver, settings: platform.RawSettings) !void {
        self.push(.{ .kind = 1, .result = 1, .request_id = self.last_query, .settings = settings });
        _ = (try driver.poll()).?.settings;
    }
    fn reportSend(self: *Fake, result: u32) void {
        self.push(.{ .kind = 3, .result = result, .request_id = self.last_send, .event_id = self.last_event, .target = self.last_target, .settings = authorized });
    }
};

fn event(id: u64) notifications.Event {
    return .{ .event_id = id, .kind = target.kind, .owner = target.owner, .operation_id = target.operation_id, .attempt_or_turn_id = target.attempt_or_turn_id, .result = .succeeded, .summary = "回答已完成", .terminal_confirmed = true, .resources_released = true, .final_answer = true };
}

test "notification native adapter queries without prompt and only explicit action requests actual permission" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.queries);
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
    try std.testing.expectEqual(@as(usize, 0), fake.rings);
    try std.testing.expect(driver.settings == null);
    try std.testing.expectError(error.AuthorizationQueryPending, driver.refreshAuthorization());
    try fake.reportAuthorization(&driver, .{ .authorization = 1, .alert_setting = 1, .center_setting = 1, .sound_setting = 1 });
    try std.testing.expectEqual(.not_determined, driver.settings.?.authorization);
    var coordinator = try notifications.Coordinator.init(a, .{ .transfer_done = true, .ai_ready = true }, driver.sink());
    defer coordinator.deinit();
    _ = try coordinator.updatePolicy(.{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00", .bell = true });
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
    const permission = try driver.requestAuthorization(.enable_system_notifications);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expectError(error.AuthorizationRequestPending, driver.requestAuthorization(.enable_system_notifications));
    fake.push(.{ .kind = 2, .result = 1, .request_id = permission, .granted = 0, .settings = .{ .authorization = 2, .alert_setting = 1, .center_setting = 1, .sound_setting = 1 } });
    const denied = (try driver.poll()).?.settings;
    try std.testing.expect(denied.explicit_request and !denied.granted and denied.failure == null);
    try std.testing.expectEqual(.denied, denied.value.authorization);
    try std.testing.expectEqual(.denied, driver.settings.?.authorization);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
}

test "notification native adapter and coordinator retain pending until matching async scheduled receipt" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    try fake.reportAuthorization(&driver, authorized);
    var coordinator = try notifications.Coordinator.init(a, .{ .transfer_done = true, .ai_ready = true }, driver.sink());
    defer coordinator.deinit();
    const published = try coordinator.publish(event(41), day);
    try std.testing.expectEqual(.pending, coordinator.records.items[published.record_index].system.disposition);
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try std.testing.expect(try driver.poll() == null);
    try std.testing.expectEqual(.pending, coordinator.records.items[published.record_index].system.disposition);
    fake.reportSend(2);
    const receipt = (try driver.poll()).?.system;
    try std.testing.expectEqual(.scheduled, receipt.result);
    try std.testing.expect(std.meta.eql(target, receipt.target));
    try std.testing.expect(try coordinator.reportSystemResult(receipt.event_id, receipt.target, .scheduled));
    try std.testing.expectEqual(.scheduled, coordinator.records.items[published.record_index].system.disposition);
    try std.testing.expect(!try coordinator.reportSystemResult(receipt.event_id, receipt.target, .scheduled));
    try std.testing.expectError(error.SystemResultConflict, coordinator.reportSystemResult(receipt.event_id, receipt.target, .{ .failed = error.NativeNotificationFailed }));
    try std.testing.expect((try coordinator.publish(event(41), day)).duplicate);
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
}

test "notification native failure preserves terminal fact original owner error and no automatic replay" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    try fake.reportAuthorization(&driver, authorized);
    var coordinator = try notifications.Coordinator.init(a, .{ .transfer_done = true, .ai_ready = true }, driver.sink());
    defer coordinator.deinit();
    const published = try coordinator.publish(event(42), day);
    var failed: platform.RawEvent = .{ .kind = 3, .result = 3, .request_id = fake.last_send, .event_id = fake.last_event, .target = fake.last_target, .settings = .{ .authorization = 2 }, .error_code = 17 };
    @memcpy(failed.error_domain[0..13], "UNErrorDomain");
    @memcpy(failed.error_detail[0..15], "Permission lost");
    fake.push(failed);
    const receipt = (try driver.poll()).?.system;
    try std.testing.expectEqual(.failed, receipt.result);
    var issue = receipt.failure.?;
    try std.testing.expectEqual(@as(i64, 17), issue.code);
    try std.testing.expectEqualStrings("UNErrorDomain", issue.domainText());
    try std.testing.expectEqualStrings("Permission lost", issue.detailText());
    try std.testing.expectEqual(.denied, driver.settings.?.authorization);
    try std.testing.expect(try coordinator.reportSystemResult(receipt.event_id, receipt.target, .{ .failed = error.NativeNotificationFailed }));
    try std.testing.expectEqual(.failed, coordinator.records.items[published.record_index].system.disposition);
    try std.testing.expectEqual(.succeeded, coordinator.records.items[published.record_index].event.result);
    coordinator.reportAuthorization(.authorized);
    _ = try coordinator.updatePolicy(.{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" });
    try std.testing.expect((try coordinator.publish(event(42), day)).duplicate);
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
}

test "notification native payload copies borrowed text and roundtrips exact wide identities and owner kinds" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    var body = [_]u8{ 'd', 'o', 'n', 'e' };
    _ = try driver.send(.{ .event_id = 51, .summary = &body, .target = target });
    @memset(&body, 'x');
    try std.testing.expectEqualStrings("done", fake.last_body[0..fake.last_body_len]);
    try std.testing.expectEqual(@as(u64, 9_007_199_254_740_993), fake.last_target.owner_id);
    try std.testing.expectEqual(@as(u64, 9_007_199_254_740_995), fake.last_target.operation_id);
    try std.testing.expect(std.meta.eql(target, try platform.decodeTarget(fake.last_target)));
    try std.testing.expectError(error.DuplicateNotificationEvent, driver.send(.{ .event_id = 51, .summary = "done", .target = target }));
    for ([_]notifications.Owner{
        .{ .group = .{ .id = @fromBackingInt(std.math.maxInt(u64)), .revision = std.math.maxInt(u64) } },
        .{ .history = @fromBackingInt(std.math.maxInt(u64)) },
    }) |owner| {
        var value = target;
        value.owner = owner;
        value.attempt_or_turn_id = null;
        try std.testing.expect(std.meta.eql(value, try platform.decodeTarget(try platform.encodeTarget(value))));
    }
    var invalid = try platform.encodeTarget(target);
    invalid.owner_revision = 0;
    try std.testing.expectError(error.InvalidNotificationIdentity, platform.decodeTarget(invalid));
}

test "notification native activation cannot bind original owner to another generation or foreign launch" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    _ = try driver.send(.{ .event_id = 61, .summary = "done", .target = target });
    var click: platform.RawEvent = .{ .kind = 4, .result = 1, .event_id = 61, .target = try platform.encodeTarget(target), .current_instance = 1 };
    click.target.owner_revision += 1;
    fake.push(click);
    try std.testing.expectError(error.NotificationIdentityConflict, driver.poll());
    click.target.owner_revision -= 1;
    fake.push(click);
    const own = (try driver.poll()).?.activation;
    try std.testing.expect(own.current_instance and std.meta.eql(own.target, target));
    click.event_id = 999;
    fake.push(click);
    try std.testing.expectError(error.UnknownNotificationActivation, driver.poll());
    click.current_instance = 0;
    fake.push(click);
    const old_launch = (try driver.poll()).?.activation;
    try std.testing.expect(!old_launch.current_instance);
    try std.testing.expect(std.meta.eql(target, old_launch.target));
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
}

test "notification native completion rejects stale wrong-owner or duplicate reports before altering state" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    const request_id = try driver.send(.{ .event_id = 71, .summary = "done", .target = target });
    var completion: platform.RawEvent = .{ .kind = 3, .result = 2, .request_id = request_id, .event_id = 71, .target = fake.last_target, .settings = authorized };
    completion.target.owner_revision += 1;
    fake.push(completion);
    try std.testing.expectError(error.NotificationIdentityConflict, driver.poll());
    try std.testing.expect(driver.settings == null);
    completion.target.owner_revision -= 1;
    fake.push(completion);
    _ = (try driver.poll()).?.system;
    fake.push(completion);
    try std.testing.expectError(error.DuplicateNativeNotificationCompletion, driver.poll());
    completion.request_id = 9999;
    fake.push(completion);
    try std.testing.expectError(error.UnknownNotificationRequest, driver.poll());
    fake.push(.{ .kind = 5, .result = 3, .dropped_events = 2 });
    try std.testing.expectEqual(@as(u64, 2), (try driver.poll()).?.queue_failure.dropped_events);
}

test "notification native bare-executable capability is honest and Bell is independent of alert permission" {
    var fake: Fake = .{ .capabilities = .{ .bell = 1, .unavailable_reason = 1 } };
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    try std.testing.expectEqual(.no_app_bundle, driver.capabilities.unavailable_reason);
    try std.testing.expectEqual(@as(usize, 0), fake.queries);
    try std.testing.expectError(error.NotificationUnavailable, driver.requestAuthorization(.enable_system_notifications));
    var coordinator = try notifications.Coordinator.init(a, .{ .ai_ready = true, .bell = true }, driver.sink());
    defer coordinator.deinit();
    const published = try coordinator.publish(event(81), day);
    try std.testing.expectEqual(.unsupported, coordinator.records.items[published.record_index].system.disposition);
    const bell = try coordinator.observeBell(target.owner, 1, day);
    try std.testing.expectEqual(.delivered, bell.sound.disposition);
    try std.testing.expectEqual(@as(usize, 1), fake.rings);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
}

test "notification native closed adapter owns no callback target and never polls or sends after release" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    _ = try driver.requestAuthorization(.enable_system_notifications);
    _ = try driver.send(.{ .event_id = 91, .summary = "done", .target = target });
    driver.deinit();
    fake.reportSend(2); // A late native value has no pointer into the destroyed Zig state.
    try std.testing.expectError(error.NotificationDriverClosed, driver.poll());
    try std.testing.expectError(error.NotificationDriverClosed, driver.requestAuthorization(.enable_system_notifications));
    try std.testing.expectError(error.NotificationDriverClosed, driver.send(.{ .event_id = 92, .summary = "done", .target = target }));
    try std.testing.expectError(error.NotificationDriverClosed, driver.ring());
    try std.testing.expectEqual(@as(usize, 0), fake.polls);
    try std.testing.expectEqual(@as(usize, 1), fake.destroys);
    driver.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.destroys);
}

test "notification native old settings query and send cannot overwrite explicit authorization result" {
    var fake: Fake = .{};
    var driver = try platform.Driver.initWithApi(a, fake.api());
    defer driver.deinit();
    const initial_query = fake.last_query;
    const permission = try driver.requestAuthorization(.enable_system_notifications);
    const send_id = try driver.send(.{ .event_id = 101, .summary = "done", .target = target });
    fake.push(.{ .kind = 2, .result = 1, .request_id = permission, .granted = 1, .settings = authorized });
    try std.testing.expect((try driver.poll()).?.settings.current_settings);
    fake.push(.{ .kind = 1, .result = 1, .request_id = initial_query, .settings = .{ .authorization = 1 } });
    try std.testing.expect(!(try driver.poll()).?.settings.current_settings);
    try std.testing.expectEqual(.authorized, driver.settings.?.authorization);
    fake.push(.{ .kind = 3, .result = 3, .request_id = send_id, .event_id = 101, .target = fake.last_target, .settings = .{ .authorization = 1 } });
    const old_send = (try driver.poll()).?.system;
    try std.testing.expectEqual(.failed, old_send.result);
    try std.testing.expect(!old_send.current_settings);
    try std.testing.expectEqual(.authorized, driver.settings.?.authorization);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var fake: Fake = .{};
    var driver = platform.Driver.initWithApi(allocator, fake.api()) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), fake.queries);
        try std.testing.expectEqual(@as(usize, 1), fake.destroys);
        return err;
    };
    defer driver.deinit();
    for (0..9) |at| {
        _ = driver.send(.{ .event_id = at + 1, .summary = "done", .target = target }) catch |err| {
            try std.testing.expectEqual(at, fake.sends);
            return err;
        };
        try std.testing.expectEqual(at + 1, fake.sends);
    }
}

test "notification native allocation failure precedes external query or send and releases native ownership" {
    try std.testing.checkAllAllocationFailures(a, allocationCase, .{});
}

const notification_host = @import("host/notification_host.zig");
const WindowProbe = struct {
    activates: usize = 0,
    messages: usize = 0,
    owner: notifications.Owner = target.owner,
    conversation: ?@import("host/identity.zig").ConversationId = null,
    selected: ?@import("host/identity.zig").ConversationId = null,
    conversation_activates: usize = 0,
    maintenance_calls: usize = 0,
    settings_changes: usize = 0,
    fn callbacks(self: *WindowProbe) notification_host.Window {
        return .{ .context = self, .owns = owns, .activate = activate, .activate_ai = activateAi, .feedback = feedback, .maintenance = maintain };
    }
    fn maintain(raw: *anyopaque, settings_changed: bool) void {
        const self: *WindowProbe = @ptrCast(@alignCast(raw));
        self.maintenance_calls += 1;
        self.settings_changes += @intFromBool(settings_changed);
    }
    fn owns(raw: *anyopaque, value: notifications.Target) bool {
        const self: *WindowProbe = @ptrCast(@alignCast(raw));
        return self.owner.eql(value.owner);
    }
    fn activate(raw: *anyopaque, value: notifications.Target) bool {
        const self: *WindowProbe = @ptrCast(@alignCast(raw));
        if (!owns(raw, value)) return false;
        self.activates += 1;
        return true;
    }
    fn feedback(raw: *anyopaque, _: []const u8) void {
        const self: *WindowProbe = @ptrCast(@alignCast(raw));
        self.messages += 1;
    }
    fn activateAi(raw: *anyopaque, conversation: @import("host/identity.zig").ConversationId) bool {
        const self: *WindowProbe = @ptrCast(@alignCast(raw));
        const available = self.conversation orelse return false;
        if (!available.eql(conversation)) return false;
        self.selected = conversation;
        self.conversation_activates += 1;
        return true;
    }
};

test "notification maintenance drains receipts without frames and fans settings out to live windows" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    var first: WindowProbe = .{};
    var second: WindowProbe = .{};
    const first_id = try host.registerWindow(first.callbacks());
    _ = try host.registerWindow(second.callbacks());
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    try std.testing.expect(try host.maintain(1000));
    try std.testing.expectEqual(@as(usize, 1), first.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 1), second.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 1), first.settings_changes);
    try std.testing.expectEqual(@as(usize, 1), second.settings_changes);
    const polls = fake.polls;
    try std.testing.expect(!try host.maintain(1249));
    try std.testing.expectEqual(polls, fake.polls);
    try std.testing.expectEqual(@as(usize, 1), first.maintenance_calls);
    try std.testing.expect(try host.maintain(1250));
    try std.testing.expectEqual(@as(usize, 2), first.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 1), first.settings_changes);
    host.removeWindow(first_id);
    try std.testing.expect(try host.maintain(1500));
    try std.testing.expectEqual(@as(usize, 2), first.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 3), second.maintenance_calls);
}

test "notification maintenance observes windows despite receipt failure and recovers on next deadline" {
    var fake: Fake = .{ .poll_status = -5 };
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    var first: WindowProbe = .{};
    var second: WindowProbe = .{};
    _ = try host.registerWindow(first.callbacks());
    _ = try host.registerWindow(second.callbacks());
    try std.testing.expectError(error.NativeNotificationFailed, host.maintain(1000));
    try std.testing.expectEqual(@as(usize, 1), first.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 1), second.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 0), first.settings_changes);
    const polls = fake.polls;
    try std.testing.expect(!try host.maintain(1249));
    try std.testing.expectEqual(polls, fake.polls);
    try std.testing.expectError(error.NativeNotificationFailed, host.maintain(1250));
    try std.testing.expectEqual(@as(usize, 2), first.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 2), second.maintenance_calls);
    fake.poll_status = 0;
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    try std.testing.expect(try host.maintain(1500));
    try std.testing.expectEqual(@as(usize, 3), first.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 3), second.maintenance_calls);
    try std.testing.expectEqual(@as(usize, 1), first.settings_changes);
    try std.testing.expectEqual(@as(usize, 1), second.settings_changes);
}

test "AI reminder selects its exact stable conversation and never falls back to another dialog" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    const ConversationId = @import("host/identity.zig").ConversationId;
    const original = ConversationId.generate();
    const other = ConversationId.generate();
    var window: WindowProbe = .{ .conversation = original, .selected = other };
    var foreign: WindowProbe = .{ .conversation = original, .selected = other };
    const id = try host.registerWindow(window.callbacks());
    const foreign_id = try host.registerWindow(foreign.callbacks());
    host.setWindowFocus(id, false);
    host.setWindowFocus(foreign_id, false);
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    const operation = try host.reserveAiConversation(id, original);
    try host.publishAi(target.owner, operation, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    const event_id = fake.last_event;
    const os_target = fake.last_target;
    fake.push(.{ .kind = 4, .result = 1, .event_id = event_id, .target = os_target, .current_instance = 1 });
    // The native receipt is consumed by main-loop maintenance, even with no
    // output, timer redraw or renderer frame in this test.
    try std.testing.expect(try host.maintain(1000));
    try std.testing.expect(window.selected.?.eql(original));
    try std.testing.expectEqual(@as(usize, 1), window.conversation_activates);
    try std.testing.expectEqual(@as(usize, 0), window.activates);
    try std.testing.expectEqual(@as(usize, 0), foreign.conversation_activates);
    window.selected = other;
    const record = host.coordinator.notification_records.items[0];
    try host.dispatchAction(record.fact_id, 0);
    try std.testing.expect(window.selected.?.eql(original));
    // Current binding can change without changing the immutable event owner.
    window.owner = .{ .group = .{ .id = @fromBackingInt(42) } };
    try host.dispatchAction(record.fact_id, 0);
    try std.testing.expectEqual(@as(usize, 3), window.conversation_activates);
    window.conversation = null;
    window.selected = other;
    try std.testing.expectError(error.NotificationOwnerEnded, host.dispatchAction(record.fact_id, 0));
    fake.push(.{ .kind = 4, .result = 1, .event_id = event_id, .target = os_target, .current_instance = 1 });
    _ = try host.poll();
    try std.testing.expect(window.selected.?.eql(other));
    try std.testing.expectEqual(@as(usize, 3), window.conversation_activates);
    try std.testing.expectEqual(@as(usize, 0), foreign.conversation_activates);
    try std.testing.expectEqual(@as(usize, 0), window.activates);
}

test "notification process host sends only released final AI and each transfer intent choice survives global policy" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    try std.testing.expectError(error.AnswerNotFinal, host.publishAi(target.owner, 1, 1, .{ .result = .succeeded, .resources_released = false, .final_answer = true }));
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
    try host.publishAi(target.owner, 1, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try host.publishAi(target.owner, 1, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    fake.reportSend(2);
    _ = try host.poll();
    try std.testing.expectEqual(.scheduled, host.coordinator.records.items[0].system.disposition);
    try host.publishAi(target.owner, 2, 2, .{ .result = .unverified, .resources_released = true });
    const before_cancel = host.coordinator.records.items.len;
    try host.publishAi(target.owner, 3, 3, .{ .result = .cancelled, .resources_released = true });
    try std.testing.expectEqual(before_cancel, host.coordinator.records.items.len);
    try host.publishTransfer(target.owner, 1, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = false });
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    const transfer_record = for (host.coordinator.records.items) |record| {
        if (record.event.kind == .transfer_done and record.event.owner.eql(target.owner) and
            record.event.operation_id == 1 and record.event.attempt_or_turn_id == 1) break record;
    } else return error.TestExpectedTransferNotification;
    try std.testing.expect(!transfer_record.event.system_enabled);
    try std.testing.expectEqual(.disabled, transfer_record.system.disposition);
    try host.updatePolicy(.{ .transfer_done = false, .ai_ready = true, .quiet_hours = "00:00-00:00" });
    try host.publishTransfer(target.owner, 2, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = true });
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try host.updatePolicy(.{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" });
    try host.publishTransfer(target.owner, 3, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = true });
    try std.testing.expectEqual(@as(usize, 2), fake.sends);
}

test "notification process host permissions and notification clicks retain registered original window owner" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var original: WindowProbe = .{};
    var other: WindowProbe = .{ .owner = .{ .session = .{ .session_id = @fromBackingInt(5), .generation = 1 } } };
    const original_id = try host.registerWindow(original.callbacks());
    const other_id = try host.registerWindow(other.callbacks());
    host.setWindowFocus(original_id, false);
    host.setWindowFocus(other_id, false);
    try host.requestAuthorization(original_id);
    fake.push(.{ .kind = 2, .result = 1, .request_id = fake.last_permission, .granted = 1, .settings = authorized });
    _ = try host.poll();
    try std.testing.expectEqual(@as(usize, 1), original.messages);
    try std.testing.expectEqual(@as(usize, 0), other.messages);
    const operation = try host.reserveAiOperation(original_id);
    try host.publishAi(target.owner, operation, target.attempt_or_turn_id.?, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    fake.push(.{ .kind = 4, .result = 1, .event_id = fake.last_event, .target = fake.last_target, .current_instance = 1 });
    _ = try host.poll();
    try std.testing.expectEqual(@as(usize, 1), original.activates);
    try std.testing.expectEqual(@as(usize, 0), other.activates);
    host.removeWindow(original_id);
    fake.push(.{ .kind = 4, .result = 1, .event_id = fake.last_event, .target = fake.last_target, .current_instance = 1 });
    _ = try host.poll();
    try std.testing.expectEqual(@as(usize, 1), original.activates);
    try std.testing.expectEqual(@as(usize, 0), other.activates);
    try std.testing.expectEqual(@as(usize, 1), other.messages);
    try std.testing.expectError(error.NotificationWindowClosed, host.requestAuthorization(original_id));
}

test "notification process AI operations never route equal group numbers or closed origins into another window" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    const group: notifications.Owner = .{ .group = .{ .id = @fromBackingInt(1), .revision = 1 } };
    var first: WindowProbe = .{ .owner = group };
    var second: WindowProbe = .{ .owner = group };
    const first_id = try host.registerWindow(first.callbacks());
    const second_id = try host.registerWindow(second.callbacks());
    host.setWindowFocus(first_id, false);
    host.setWindowFocus(second_id, false);
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    const first_op = try host.reserveAiOperation(first_id);
    const second_op = try host.reserveAiOperation(second_id);
    try std.testing.expect(first_op != second_op);
    try host.publishAi(group, second_op, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    fake.push(.{ .kind = 4, .result = 1, .event_id = fake.last_event, .target = fake.last_target, .current_instance = 1 });
    _ = try host.poll();
    try std.testing.expectEqual(@as(usize, 0), first.activates);
    try std.testing.expectEqual(@as(usize, 1), second.activates);
    host.removeWindow(second_id);
    fake.push(.{ .kind = 4, .result = 1, .event_id = fake.last_event, .target = fake.last_target, .current_instance = 1 });
    _ = try host.poll();
    try std.testing.expectEqual(@as(usize, 0), first.activates);
    try std.testing.expectEqual(@as(usize, 1), second.activates);
    try std.testing.expectEqual(@as(usize, 1), first.messages);
    fake.push(.{ .kind = 4, .result = 1, .event_id = fake.last_event, .target = fake.last_target, .current_instance = 0 });
    _ = try host.poll();
    try std.testing.expectEqual(@as(usize, 0), first.activates);
}

test "notification permission feedback retains waiting and native failure independently of not determined settings" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    try std.testing.expect(host.authorization_feedback == null);
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = .{ .authorization = 1 } });
    _ = try host.poll();
    try host.requestAuthorization(id);
    try std.testing.expectEqualStrings("正在等待系统通知授权结果…", host.authorization_feedback.?);
    var failed: platform.RawEvent = .{ .kind = 2, .result = 3, .request_id = fake.last_permission, .settings = .{ .authorization = 1 }, .error_code = 1 };
    const domain = "test.\"notifications";
    const detail = "request failed\nwith \\ detail";
    @memcpy(failed.error_domain[0..domain.len], domain);
    @memcpy(failed.error_detail[0..detail.len], detail);
    fake.push(failed);
    _ = try host.poll();
    try std.testing.expectEqualStrings("系统通知授权请求失败", host.authorization_feedback.?);
    try std.testing.expectEqual(.not_determined, host.driver.settings.?.authorization);
    try std.testing.expectEqual(@as(i64, 1), host.last_failure.?.code);
    // Returning from System Settings replaces stale denial/failure feedback
    // with the actual OS authorization without another prompt or config edit.
    host.authorization_feedback = "系统通知已被拒绝，请在 macOS 系统设置中允许 ZeroWork 通知。";
    try host.refreshAuthorization();
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    const refreshed = try host.poll();
    try std.testing.expect(refreshed.settings_changed);
    try std.testing.expectEqualStrings("系统通知已获授权。", host.authorization_feedback.?);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
}

test "operation failures enter global history once while success stays local" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    host.setWindowFocus(id, false);
    try host.publishFeedback(id, target.owner, "已复制");
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.notification_records.items.len);
    try host.publishFeedbackSeverity(id, target.owner, "连接失败: ChallengeTimeout", .failure);
    try host.publishFeedbackSeverity(id, target.owner, "连接失败: ChallengeTimeout", .failure);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.notification_records.items.len);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(false));
    try std.testing.expect(!host.coordinator.hasDot(target.owner));
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
}

test "publishAdvisory delivers success and warning session notices" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    host.setWindowFocus(id, true);

    try host.publishAdvisory(id, target.owner, "PDF 已导出，3 处保留为原文", "测试笔记", .warning);
    try host.publishAdvisory(id, target.owner, "PDF 已导出", "测试笔记", .success);

    try std.testing.expectEqual(@as(usize, 2), host.coordinator.notification_records.items.len);
    const first = host.coordinator.notification_records.items[0];
    try std.testing.expectEqualStrings("PDF 已导出，3 处保留为原文", first.event.title);
    try std.testing.expectEqualStrings("测试笔记", first.event.object_name);
    try std.testing.expectEqual(notifications.Severity.warning, first.event.severity);
    try std.testing.expectEqual(notifications.NotificationOwner{ .window_id = @backingInt(id), .content = target.owner }, first.event.owner);

    const second = host.coordinator.notification_records.items[1];
    try std.testing.expectEqualStrings("PDF 已导出", second.event.title);
    try std.testing.expectEqualStrings("测试笔记", second.event.object_name);
    try std.testing.expectEqual(notifications.Severity.success, second.event.severity);
    try std.testing.expectEqual(notifications.NotificationOwner{ .window_id = @backingInt(id), .content = target.owner }, second.event.owner);
}

test "notification closing window revokes borrowed action handlers and preserves result facts" {
    const Handler = struct {
        calls: usize = 0,
        fn invoke(raw: *anyopaque, _: notifications.NotificationEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    try host.bindOwner(.{ .window_id = @backingInt(id), .content = target.owner });
    var handler: Handler = .{};
    const action_id = try host.registerAction(target.owner, .view_result, .{ .context = &handler, .invoke = Handler.invoke });
    const publication = try host.publish(.{ .definition_id = "host.feedback", .owner = .{ .window_id = @backingInt(id), .content = target.owner }, .operation_id = 8, .event_revision = 1, .phase = .outcome_unknown, .title = "结果未知", .actions = &.{.{ .kind = .view_result, .label = "查看结果", .action_id = action_id }} });
    try host.dispatchAction(publication.fact_id, 0);
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    host.removeWindow(id);
    try std.testing.expectEqual(@as(usize, 0), host.actions.items.len);
    try std.testing.expectEqual(@as(usize, 0), host.bound_owners.items.len);
    try std.testing.expectError(error.NotificationOwnerEnded, host.dispatchAction(publication.fact_id, 0));
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(notifications.Phase.outcome_unknown, host.coordinator.recordFor(publication.fact_id).?.event.phase);
}

test "visible results stay quiet while background results and failures remain available" {
    const Presented = struct {
        fn result(_: *anyopaque, _: notifications.Kind, _: notifications.Owner) bool {
            return true;
        }
    };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    var window: WindowProbe = .{};
    var callbacks = window.callbacks();
    callbacks.result_presented = Presented.result;
    _ = try host.registerWindow(callbacks);
    try host.publishAi(target.owner, 10, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
    host.windows.items[0].value.result_presented = null;
    host.setWindowFocus(@fromBackingInt(1), false);
    try host.publishAi(target.owner, 11, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    host.windows.items[0].value.result_presented = Presented.result;
    try host.publishAi(target.owner, 12, 1, .{ .result = .failed, .resources_released = true });
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
    try host.publishAi(target.owner, 13, 1, .{ .result = .cancelled, .resources_released = true });
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
}

test "notification AI confirmation and input waits follow the app to background once" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .ai_ready = false, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    const original = @import("host/identity.zig").ConversationId.generate();
    var window: WindowProbe = .{ .conversation = original };
    const id = try host.registerWindow(window.callbacks());
    for ([_][]const u8{ "AI 任务正在等待确认", "AI 任务正在等待输入" }, 1..) |title, attempt| {
        host.setWindowFocus(id, true);
        const operation = try host.reserveAiConversation(id, original);
        var notice: notifications.NotificationEvent = .{
            .definition_id = "host.ai_attention",
            .owner = .{ .window_id = @backingInt(id), .content = target.owner },
            .operation_id = operation,
            .attempt_id = attempt,
            .event_revision = 1,
            .phase = .accepted,
            .title = title,
            .attention = .{ .kind = .task_blocked, .requires_action = true, .time_sensitive = true, .source_visible = attempt == 1 },
        };
        const origin = try host.publish(notice);
        try std.testing.expectEqual(attempt - 1, fake.sends);
        host.setWindowFocus(id, false);
        notice.event_revision += 1;
        const background = try host.publish(notice);
        try std.testing.expectEqual(origin.fact_id, background.fact_id);
        try std.testing.expectEqual(attempt, fake.sends);
        try std.testing.expectEqual(operation, fake.last_target.operation_id);
        notice.event_revision += 1;
        _ = try host.publish(notice);
        try std.testing.expectEqual(attempt, fake.sends);
        notice.event_revision += 1;
        notice.phase = .succeeded;
        notice.attention.resolved = true;
        _ = try host.publish(notice);
        try std.testing.expectEqual(attempt, fake.sends);
        try std.testing.expect(!host.coordinator.recordFor(origin.fact_id).?.pending());
    }
}

test "reconnect attempts replace previous notices for the same session" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    _ = try host.registerWindow(window.callbacks());
    try host.publishReconnect(target.owner, 50, 1, .disconnected);
    try host.publishReconnect(target.owner, 50, 2, .failed);
    try host.publishReconnect(target.owner, 50, 3, .failed);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.presentation_count);
    try std.testing.expectEqual(@as(u64, 3), host.coordinator.notification_records.items[0].event.event_revision);
}

test "notification recovered connection can fail again without poisoning later transfer events" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    host.setWindowFocus(id, true);
    try host.publishReconnect(target.owner, 50, 2, .recovered);
    try host.publishReconnect(target.owner, 50, 2, .failed);
    try host.publishReconnect(target.owner, 50, 2, .failed);
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.records.items.len);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.notification_records.items.len);
    try std.testing.expectEqual(notifications.Phase.failed, host.coordinator.notification_records.items[0].event.phase);
    try std.testing.expect(host.coordinator.notification_records.items[0].pending());
    try host.publishTransfer(target.owner, 51, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = false });
    try std.testing.expectEqual(@as(usize, 3), host.coordinator.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
}

test "notification partial publication allocation failure never reuses an accepted event identity" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(failing.allocator(), .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    host.setWindowFocus(id, true);
    try host.coordinator.records.ensureUnusedCapacity(failing.allocator(), 2);
    // The legacy summary is owned first; fail the subsequent in-app copy.
    failing.fail_index = failing.alloc_index + 1;
    try std.testing.expectError(error.OutOfMemory, host.publishReconnect(target.owner, 50, 2, .failed));
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.records.items.len);
    failing.fail_index = std.math.maxInt(usize);
    try host.publishTransfer(target.owner, 51, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = false });
    try host.publishTransfer(target.owner, 51, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = false });
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.records.items.len);
    try std.testing.expect(host.coordinator.records.items[0].event.event_id != host.coordinator.records.items[1].event.event_id);
}

test "notification recording risk persists in foreground and clears only on source recovery" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    try host.publishRecordingStatus(id, target.owner.session, "DiskFull");
    try host.publishRecordingStatus(id, target.owner.session, "DiskFull");
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    const fact = host.coordinator.notification_records.items[0];
    try std.testing.expect(fact.priorityRisk());
    host.coordinator.dismissNotification(fact.fact_id);
    host.coordinator.readHistory();
    host.coordinator.clearHistory();
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try host.publishRecordingStatus(id, target.owner.session, null);
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.historyCount(true));
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(false));
    host.coordinator.clearHistory();
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.notification_records.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
}

test "notification shared transport submits one OS alert across all background windows" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    var windows: [3]WindowProbe = @splat(.{});
    for (&windows, 1..) |*window, index| {
        window.owner = .{ .session = .{ .session_id = @fromBackingInt(index), .generation = 1 } };
        const id = try host.registerWindow(window.callbacks());
        host.setWindowFocus(id, false);
    }
    for (windows, 1..) |window, index| {
        try host.publishReconnectDetails(window.owner, index, 1, .failed, .{ .object = "生产终端", .incident_id = 91, .hostname = "prod-web-01.example.com" });
    }
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try std.testing.expectEqualStrings("SSH 重连未成功（prod-web-01.example.com）", fake.last_body[0..fake.last_body_len]);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try std.testing.expectEqual(@as(usize, 3), host.coordinator.incidentSourceCount(host.coordinator.notification_records.items[0]));
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
}

test "notification opted-in background completion has one OS submission and one retained matching receipt" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    fake.push(.{ .kind = 1, .result = 1, .request_id = fake.last_query, .settings = authorized });
    _ = try host.poll();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    host.setWindowFocus(id, false);
    const operation = try host.reserveAiOperation(id);
    try host.publishAi(window.owner, operation, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.historyCount(true));
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(false));
    const fact_id = host.coordinator.notification_records.items[0].fact_id;
    try std.testing.expectEqual(.pending, host.coordinator.recordFor(fact_id).?.system.disposition);
    fake.reportSend(2);
    _ = try host.poll();
    try std.testing.expectEqual(.scheduled, host.coordinator.recordFor(fact_id).?.system.disposition);
    try host.publishAi(window.owner, operation, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    host.setWindowFocus(id, true);
    try host.publishAi(window.owner, operation + 1, 2, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(false));
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
}

test "notification transfer batch source states escalate only multiple sources and resolve without cancelling jobs" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    try host.publishTransferBatch(id, window.owner, 9, 1, 1, .blocked, .{ .detail = "Permission denied" });
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.historyCount(false));
    try host.publishTransferBatch(id, window.owner, 9, 1, 3, .blocked, .{ .detail = "Permission denied" });
    try host.publishTransferBatch(id, window.owner, 9, 1, 3, .blocked, .{ .detail = "Permission denied" });
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    const fact = host.coordinator.notification_records.items[0];
    host.coordinator.dismissNotification(fact.fact_id);
    host.coordinator.readHistory();
    host.coordinator.clearHistory();
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try host.dispatchAction(fact.fact_id, 0);
    try std.testing.expectEqual(@as(usize, 1), window.activates);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try host.publishTransferBatch(id, window.owner, 9, 1, 3, .active, .{});
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.historyCount(true));
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.presentation_count);
    try host.publishTransferBatch(id, window.owner, 9, 2, 3, .blocked, .{});
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try host.publishTransferBatch(id, window.owner, 9, 2, 3, .ended, .{});
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.historyCount(true));
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
}

test "notification transfer startup failure with attempt 0 deduplicates and does not mask later attempts" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());

    const failure: notification_host.TransferCompletion = .{
        .result = .failed,
        .resources_released = true,
        .notify_complete = false,
        .details = .{ .object = "pkg.run", .detail = "SSH 握手失败" },
    };
    try host.publishTransfer(window.owner, 42, 0, failure);
    try host.publishTransfer(window.owner, 42, 0, failure);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.records.items.len);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(false));

    try host.publishTransfer(window.owner, 42, 1, .{
        .result = .succeeded,
        .resources_released = true,
        .notify_complete = false,
        .details = .{ .object = "pkg.run" },
    });
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.records.items.len);

    try host.publishTransferBatch(id, window.owner, 43, 0, 3, .blocked, .{ .detail = "SSH 握手失败" });
    try host.publishTransferBatch(id, window.owner, 43, 0, 3, .blocked, .{ .detail = "SSH 握手失败" });
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try host.publishTransferBatch(id, window.owner, 43, 0, 3, .active, .{});
    try std.testing.expectEqual(@as(usize, 0), host.coordinator.historyCount(true));
}

test "notification a genuinely new recording failure still alerts after cleared resolved history" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    const id = try host.registerWindow(window.callbacks());
    try host.publishRecordingStatus(id, window.owner.session, "DiskFull");
    const first = host.coordinator.notification_records.items[0].event.operation_id;
    try host.publishRecordingStatus(id, window.owner.session, null);
    host.coordinator.clearHistory();
    try host.publishRecordingStatus(id, window.owner.session, "AccessDenied");
    try host.publishRecordingStatus(id, window.owner.session, "AccessDenied");
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.presentation_count);
    try std.testing.expect(host.coordinator.notification_records.items[0].event.operation_id > first);
    try std.testing.expectEqualStrings("AccessDenied", host.coordinator.notification_records.items[0].event.detail);
}

test "activity badge host opens the owning window and original AI conversation after foreground clear" {
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    const conversation: @import("host/identity.zig").ConversationId = .{ .bytes = @splat(3) };
    var window: WindowProbe = .{ .conversation = conversation };
    var foreign: WindowProbe = .{ .owner = .{ .session = .{ .session_id = @fromBackingInt(999), .generation = 1 } } };
    const id = try host.registerWindow(window.callbacks());
    _ = try host.registerWindow(foreign.callbacks());
    const operation = try host.reserveAiConversation(id, conversation);
    host.activity.setForeground(false);
    try host.publishAi(window.owner, operation, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    const token = host.activity.entries.items[0].token;
    try std.testing.expectEqual(@as(u64, 1), host.activity.count());
    host.activity.setForeground(true);
    try std.testing.expectEqual(@as(u64, 0), host.activity.count());
    try std.testing.expect(host.activateActivity(token));
    try std.testing.expect(window.selected.?.eql(conversation));
    try std.testing.expectEqual(@as(usize, 1), window.conversation_activates);
    try std.testing.expectEqual(@as(usize, 0), foreign.activates);
    host.ownerEnded(window.owner);
    try std.testing.expect(!host.activateActivity(token));
    // A new owner never inherits the removed menu item's identity.
    host.activity.setForeground(false);
    try host.activity.observeAi(foreign.owner, operation + 1, 1);
    const next = host.activity.entries.items[0].token;
    try std.testing.expect(next != token);
    try std.testing.expect(host.activateActivity(next));
    try std.testing.expectEqual(@as(usize, 1), foreign.activates);
}

test "activity badge menu follows Tab projection, refreshes metadata and merges visible group rows" {
    const Projection = @import("host/tab_presentation.zig").Presentation;
    const Probe = struct {
        order: usize,
        name: []const u8,
        tint: u32,
        current: bool,
        tab: u64,
        fn owns(_: *anyopaque, _: notifications.Target) bool {
            return true;
        }
        fn activate(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn feedback(_: *anyopaque, _: []const u8) void {}
        fn project(raw: *anyopaque, _: notifications.Owner) ?Projection {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .tab_id = @fromBackingInt(self.tab), .order = self.order, .title = self.name, .icon_svg = "<svg/>", .icon_id = 7, .icon_tint = self.tint, .current = self.current, .status = "在线" };
        }
    };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    const one: notifications.Owner = .{ .session = .{ .session_id = @fromBackingInt(1), .generation = 1 } };
    const two: notifications.Owner = .{ .session = .{ .session_id = @fromBackingInt(2), .generation = 1 } };
    var probe: Probe = .{ .order = 2, .name = "Tab title", .tint = 0x35a468ff, .current = true, .tab = 10 };
    // Two sources projected to the same visible group Tab occupy one row.
    const callbacks: notification_host.Window = .{ .context = &probe, .owns = Probe.owns, .activate = Probe.activate, .feedback = Probe.feedback, .tab_presentation = Probe.project };
    _ = try host.registerWindow(callbacks);
    host.activity.setForeground(false);
    try host.activity.observeAi(one, 1, 1);
    try host.activity.observeAi(two, 2, 1);
    var rows = try host.activityRows(a);
    defer rows.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("Tab title", rows.items[0].presentation.title);
    try std.testing.expectEqual(probe.tint, rows.items[0].presentation.icon_tint);
    try std.testing.expect(rows.items[0].presentation.current);
    probe.name = "Renamed Tab";
    probe.order = 0;
    probe.tint = 0x888888ff;
    probe.current = false;
    var changed = try host.activityRows(a);
    defer changed.deinit(a);
    try std.testing.expectEqualStrings("Renamed Tab", changed.items[0].presentation.title);
    try std.testing.expectEqual(@as(usize, 0), changed.items[0].presentation.order);
    try std.testing.expectEqual(probe.tint, changed.items[0].presentation.icon_tint);
    try std.testing.expect(!changed.items[0].presentation.current);
}

test "notification window operation errors deduplicate route actions and resolve without a session" {
    const ActionProbe = struct {
        calls: usize = 0,
        fn action(raw: *anyopaque, id: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (id == @backingInt(notification_host.Host.OperationAction.settings_problem)) self.calls += 1;
        }
        fn owns(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn activate(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn feedback(_: *anyopaque, _: []const u8) void {}
        fn callbacks(self: *@This()) notification_host.Window {
            return .{ .context = self, .owns = owns, .activate = activate, .feedback = feedback, .operation_action = action };
        }
    };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-23:59" }, fake.api());
    defer host.destroy();
    var first: ActionProbe = .{};
    var second: ActionProbe = .{};
    const one = try host.registerWindow(first.callbacks());
    const two = try host.registerWindow(second.callbacks());
    for (0..100) |_| try host.publishOperationError(one, null, "偏好设置", "无法保存设置", "SCNetX 缺少 API Key", .settings_problem);
    try host.publishOperationError(two, null, "偏好设置", "无法保存设置", "SCNetX 缺少 API Key", .settings_problem);
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.historyCount(true));
    try std.testing.expect(host.coordinator.notification_records.items[0].event.owner.window_only);
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.presentation_count);
    const first_id = host.coordinator.notification_records.items[0].fact_id;
    const second_id = host.coordinator.notification_records.items[1].fact_id;
    try host.dispatchAction(second_id, 0);
    try std.testing.expectEqual(@as(usize, 0), first.calls);
    try std.testing.expectEqual(@as(usize, 1), second.calls);
    host.coordinator.dismissNotificationByUser(first_id);
    try host.publishOperationError(one, null, "偏好设置", "无法保存设置", "SCNetX 缺少 API Key", .settings_problem);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.presentation_count);
    try std.testing.expect(host.coordinator.recordFor(first_id).?.pending());
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.historyCount(true));
    try host.publishOperationError(one, null, "偏好设置", "无法保存设置", "磁盘空间不足", null);
    const other_id = host.coordinator.notification_records.items[2].fact_id;
    host.resolveWindowOperationError(one, "偏好设置", "SCNetX 缺少 API Key");
    try std.testing.expect(host.coordinator.recordFor(first_id).?.event.attention.resolved);
    try std.testing.expect(!host.coordinator.recordFor(other_id).?.event.attention.resolved);
    try std.testing.expect(!host.coordinator.recordFor(second_id).?.event.attention.resolved);
    host.resolveOperationErrors(one, "偏好设置");
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    try host.publishOperationError(one, null, "偏好设置", "无法保存设置", "SCNetX 缺少 API Key", .settings_problem);
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.presentation_count);
    try std.testing.expectEqual(@as(usize, 2), host.coordinator.historyCount(true));
    host.removeWindow(one);
    try std.testing.expectError(error.NotificationOwnerEnded, host.dispatchAction(first_id, 0));
    try std.testing.expect(!host.coordinator.recordFor(second_id).?.owner_ended);
    try std.testing.expectEqual(@as(usize, 0), fake.sends);
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
}

test "notification notes save recovery opens and resolves only the original content owner" {
    const Owner = @import("host/identity.zig").ContentOwner;
    const Probe = struct {
        opened: ?Owner = null,
        allowed: Owner,
        fn owns(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn activate(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn feedback(_: *anyopaque, _: []const u8) void {}
        fn open(raw: *anyopaque, owner: Owner) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.allowed.eql(owner)) return false;
            self.opened = owner;
            return true;
        }
    };
    const first: Owner = .{ .session = .{ .session_id = @fromBackingInt(20), .generation = 2 } };
    const stale: Owner = .{ .session = .{ .session_id = @fromBackingInt(20), .generation = 1 } };
    var probe: Probe = .{ .allowed = first };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{}, fake.api());
    defer host.destroy();
    const window = try host.registerWindow(.{ .context = &probe, .owns = Probe.owns, .activate = Probe.activate, .feedback = Probe.feedback, .open_content = Probe.open });
    for ([_]Owner{ first, stale }) |owner| try host.publishOperationError(window, owner, "我的笔记", "笔记保存失败", "磁盘空间不足", .open_content);
    const live_notice = host.coordinator.notification_records.items[0].fact_id;
    const stale_notice = host.coordinator.notification_records.items[1].fact_id;
    try host.dispatchAction(live_notice, 0);
    try std.testing.expect(first.eql(probe.opened.?));
    try std.testing.expectError(error.NotificationOwnerEnded, host.dispatchAction(stale_notice, 0));
    host.resolveOwnerOperationErrors(window, first, "我的笔记");
    try std.testing.expect(host.coordinator.recordFor(live_notice).?.event.attention.resolved);
    try std.testing.expect(!host.coordinator.recordFor(stale_notice).?.event.attention.resolved);
    try std.testing.expectError(error.NotificationOwnerEnded, host.dispatchAction(live_notice, 0));
}

test "notification app update supports background system delivery, focus reveal, action dispatch and rebind across windows" {
    const UpdateWindowProbe = struct {
        actions: std.ArrayList(u64) = .empty,
        fn owns(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn activate(_: *anyopaque, _: notifications.Target) bool {
            return false;
        }
        fn feedback(_: *anyopaque, _: []const u8) void {}
        fn operationAction(raw: *anyopaque, action: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.actions.append(a, action) catch unreachable;
        }
    };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    try fake.reportAuthorization(&host.driver, authorized);
    host.coordinator.reportAuthorization(.authorized);
    var first: UpdateWindowProbe = .{};
    defer first.actions.deinit(a);
    var second: UpdateWindowProbe = .{};
    defer second.actions.deinit(a);
    const w1 = try host.registerWindow(.{ .context = &first, .owns = UpdateWindowProbe.owns, .activate = UpdateWindowProbe.activate, .feedback = UpdateWindowProbe.feedback, .operation_action = UpdateWindowProbe.operationAction });
    const w2 = try host.registerWindow(.{ .context = &second, .owns = UpdateWindowProbe.owns, .activate = UpdateWindowProbe.activate, .feedback = UpdateWindowProbe.feedback, .operation_action = UpdateWindowProbe.operationAction });

    // Background (unfocused) update discovery sends OS notification and stays hidden until reveal.
    host.setWindowFocus(w1, false);
    host.setWindowFocus(w2, false);
    const available = try host.publishAppUpdate(.{ .window_id = w1, .operation_id = 1, .attempt_id = 1, .phase = .accepted, .severity = .info, .title = "发现新版本 0.3.1", .detail = "点击查看更新", .action_label = "查看更新", .action = .open_update });
    try std.testing.expect(!available.shown_in_app);
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try std.testing.expectEqual(@as(u32, 4), fake.last_target.kind);
    try std.testing.expect(try host.revealAppUpdate(available.fact_id, w2));
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.presentation_count);

    // Resolving available notice and publishing ready notice while focused shows toast and dispatches install_update.
    host.resolveAppUpdates(null);
    host.setWindowFocus(w2, true);
    const ready = try host.publishAppUpdate(.{ .window_id = w2, .operation_id = 2, .attempt_id = 3, .phase = .succeeded, .severity = .success, .title = "新版本 0.3.1 已下载完成", .detail = "重启后生效", .action_label = "重启并更新", .action = .install_update });
    try std.testing.expect(ready.shown_in_app);
    try std.testing.expectEqual(@as(usize, 1), fake.sends);
    try std.testing.expectEqual(@as(usize, 1), host.coordinator.historyCount(true));
    host.removeWindow(w2);
    try host.dispatchAction(ready.fact_id, 0);
    try std.testing.expectEqualSlices(u64, &.{@backingInt(notification_host.Host.OperationAction.install_update)}, first.actions.items);

    // Clicking the OS notification activates open_update on a live window.
    fake.push(.{ .kind = 4, .result = 1, .event_id = fake.last_event, .target = fake.last_target, .current_instance = 1 });
    _ = try host.poll();
    try std.testing.expectEqualSlices(u64, &.{ @backingInt(notification_host.Host.OperationAction.install_update), @backingInt(notification_host.Host.OperationAction.open_update) }, first.actions.items);
}

test "notification publishAi and publishTransfer do not arm tab activity when already presented" {
    const Presented = struct {
        fn result(_: *anyopaque, _: notifications.Kind, _: notifications.Owner) bool {
            return true;
        }
        fn transfer(_: *anyopaque, _: u64) bool {
            return true;
        }
    };
    var fake: Fake = .{};
    const host = try notification_host.Host.createWithApi(a, .{ .transfer_done = true, .ai_ready = true, .quiet_hours = "00:00-00:00" }, fake.api());
    defer host.destroy();
    var window: WindowProbe = .{};
    var callbacks = window.callbacks();
    callbacks.result_presented = Presented.result;
    callbacks.transfer_presented = Presented.transfer;
    _ = try host.registerWindow(callbacks);

    // Already-presented AI and transfer completions leave tab_pending false.
    try host.publishAi(target.owner, 100, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expect(!host.activity.hasTabActivity(target.owner));
    try host.publishTransfer(target.owner, 200, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = false });
    try std.testing.expect(!host.activity.hasTabActivity(target.owner));

    // Unpresented AI and transfer completions still arm tab_pending.
    host.windows.items[0].value.result_presented = null;
    host.windows.items[0].value.transfer_presented = null;
    try host.publishAi(target.owner, 101, 1, .{ .result = .succeeded, .resources_released = true, .final_answer = true });
    try std.testing.expect(host.activity.hasTabActivity(target.owner));
    try std.testing.expect(host.activity.markTabRead(target.owner));
    try host.publishTransfer(target.owner, 201, 1, .{ .result = .succeeded, .resources_released = true, .notify_complete = false });
    try std.testing.expect(host.activity.hasTabActivity(target.owner));
}
