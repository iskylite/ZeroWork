//! Centralized process-level runtime handles.
//! Consolidates formerly scattered module-level mutable singletons in `src/main.zig`.
pub fn ProcessState(comptime Windows: type, comptime FontRegistry: type, comptime NotificationHost: type) type {
    return struct {
        windows: ?*Windows = null,
        font_registry: ?*FontRegistry = null,
        notifications: ?*NotificationHost = null,
    };
}
