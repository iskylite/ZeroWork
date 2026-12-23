//! Toolbar window-pin button controller extracted from `src/main.zig`.
const std = @import("std");
const ui = @import("ui");
const app_theme = @import("../ui/app_theme.zig");
const MistChrome = @import("../ui/workspace_chrome.zig");

pub const WindowPin = struct {
    cx: *ui.Cx,
    button: *ui.Node = undefined,
    icon: *ui.Node,
    pinned: bool = false,
    hint: *ui.Signal([]const u8),

    const unpinned_angle: f32 = std.math.pi / 4.0;

    extern fn zw_window_set_pinned(window_number: u32, pinned: bool) bool;

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope) !*WindowPin {
        const icon = try ui.iconTintStyled(cx, ui.icons.pin, app_theme.current().fg_2, .{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .rotate = unpinned_angle });
        const self = try scope.createState(WindowPin, .{ .cx = cx, .icon = icon, .hint = try scope.createSignal([]const u8, "窗口置顶") });
        self.button = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .a11y_label = "窗口置顶", .on_click = cx.on(WindowPin, self, toggle) }).mount(scope, cx);
        try self.button.appendChild(cx.allocator, icon);
        MistChrome.iconOnly(cx, self.button, icon, null);
        self.button.meta.ownership.meta.test_id = "toolbar.window_pin";
        return self;
    }

    pub fn toggle(self: *WindowPin) void {
        const pinned = !self.pinned;
        if (!zw_window_set_pinned(self.cx.native_window_id, pinned)) return;
        self.pinned = pinned;
        self.hint.set(if (pinned) "取消窗口置顶" else "窗口置顶");
        if (self.button.behavior.interaction.a11y) |*attrs| {
            attrs.pressed = pinned;
            attrs.label = if (pinned) "取消窗口置顶" else "窗口置顶";
        }
        self.icon.setStyle(self.cx.allocator, .rotate, if (pinned) @as(f32, 0) else unpinned_angle);
        self.retheme();
        self.cx.requestRedraw();
    }

    pub fn retheme(self: *WindowPin) void {
        const palette = app_theme.current();
        _ = self.icon.setTint(if (self.pinned) palette.accent else palette.fg_2);
    }
};
