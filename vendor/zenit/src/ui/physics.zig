/// Physics primitives, reusable by any component (extracted from ScrollArea).
///
/// Modules:
/// - RubberBand: Apple UIScrollView-class rubber band damping
/// - FadeIndicator: auto fade in/out indicator (e.g., scrollbar)
const std = @import("std");

/// Apple UIScrollView-level rubber band damping
///
/// Rational function: f(x) = x*d*c / (d + c*x)
/// - Small displacement near-linear (responsive feel)
/// - Large displacement approaches d (smooth decay)
///
/// Usage:
/// ```zig
/// const rb = RubberBand{};
/// const visual = rb.clamp(raw_overscroll, viewport_size);
/// ```
pub const RubberBand = struct {
    /// Damping coefficient (Apple standard = 0.55).
    coefficient: f32 = 0.55,

    /// Map raw input distance to visual distance (damped).
    pub fn clamp(self: RubberBand, input: f32, dimension: f32) f32 {
        const c = self.coefficient;
        const d = @max(dimension, 1.0);
        const abs_x = @abs(input);
        const clamped = (abs_x * d * c) / (d + c * abs_x);
        return if (input < 0) -clamped else clamped;
    }

    /// Precise inverse of clamp: recover raw distance from visual value.
    pub fn unclamp(self: RubberBand, visual: f32, dimension: f32) f32 {
        const c = self.coefficient;
        const d = @max(dimension, 1.0);
        const abs_v = @abs(visual);
        if (abs_v == 0) return 0;
        // Rational function asymptotes to d; clamp to d*0.999 to avoid division by
        // zero.
        const max_visual = d * 0.999;
        const safe = @min(abs_v, max_visual);
        const denom = c * d - c * safe;
        // Small denominator returns reasonable large value relative to dimension.
        const saturated = d * 100;
        if (denom < 1e-6) return if (visual < 0) -saturated else saturated;
        const raw = safe * d / denom;
        return if (visual < 0) -raw else raw;
    }

    /// iOS-style incremental update: inverse recovers raw -> add delta -> remap.
    pub fn applyDelta(self: RubberBand, current_bonus: f32, raw_delta: f32, dimension: f32) f32 {
        const raw = self.unclamp(current_bonus, dimension) + raw_delta;
        return self.clamp(raw, dimension);
    }
};

/// Auto fade-in/fade-out indicator
///
/// Shows on activity, holds while hovered (only while already visible) and
/// fades out on the wall clock after `fade_delay` ms of idle time.
///
/// Time is supplied by the caller (the frame clock,
/// `render_engine.current_frame_time_ms`) instead of being counted in frames:
/// the fade keeps its duration at any refresh rate and, unlike a frame counter,
/// it does not stall when frames are sparse.
///
/// The frame clock freezes while the app is idle, so a caller that wants the
/// fade to reach 0 must keep scheduling frames while `tick` reports that frames
/// are still needed (see `ScrollState.tickScrollbar`).
///
/// Usage:
/// ```zig
/// var indicator = FadeIndicator{};
/// indicator.onActivity();              // call on scroll
/// const busy = indicator.tick(now_ms); // call each frame
/// const alpha = indicator.opacity;
/// ```
pub const FadeIndicator = struct {
    /// Current opacity [0, 1]. Reaches 1.0 while hovered; renderers clamp the
    /// fade ratio, so that never draws brighter than `active_opacity`.
    opacity: f32 = 0,
    /// Pointer rests on the indicator. Holds an indicator that is already
    /// visible; it never makes a hidden one appear.
    hovered: bool = false,
    /// Externally held visible (e.g. scrollbar drag): no fade, no frames.
    held: bool = false,
    /// Idle time (ms) before the fade starts after the last activity.
    /// Values at or above `never_fade_delay_ms` pin the indicator on screen.
    fade_delay: f64 = 1500,
    /// Fade rate in opacity per second. `<= 0` pins the indicator on screen
    /// (default fades 0.7 opacity in ~440ms).
    fade_speed: f32 = 1.6,
    /// Initial opacity when active.
    active_opacity: f32 = 0.7,
    /// Reduced motion: skip the fade animation and snap to the end state.
    reduced_motion: bool = false,
    /// Frame-clock time (ms) of the last activity; null while nothing is shown.
    last_activity_ms: ?f64 = null,
    /// Activity arrived since the last tick. The timestamp is taken at tick
    /// time because input runs before the frame clock advances.
    activity_pending: bool = false,
    /// Hover state seen by the previous tick: leaving restarts the idle delay
    /// instead of jumping to the end of it.
    hovered_last_tick: bool = false,

    /// Delays at or above this are treated as "never fade": hosts pin an
    /// indicator by assigning a huge delay (e.g. `maxInt(u32)`).
    pub const never_fade_delay_ms: f64 = 60 * 60 * 1000;

    /// Pinned on screen: no fade is configured, so no frames are scheduled.
    pub fn isPinned(self: *const FadeIndicator) bool {
        return self.fade_speed <= 0 or self.fade_delay >= never_fade_delay_ms;
    }

    /// Mark active (call on scroll/interaction).
    pub fn onActivity(self: *FadeIndicator) void {
        self.activity_pending = true;
        if (self.opacity < self.active_opacity) {
            self.opacity = self.active_opacity;
        }
    }

    /// Advance the fade to `now_ms` (frame clock, ms).
    ///
    /// Returns true while the indicator still needs frames to reach its end
    /// state: the caller must keep scheduling redraws until it returns false,
    /// otherwise the frozen idle clock leaves the indicator on screen.
    pub fn tick(self: *FadeIndicator, now_ms: f64) bool {
        const hover_released = self.hovered_last_tick and !self.hovered;
        self.hovered_last_tick = self.hovered;

        // Pinned: configured to stay on screen, nothing to animate.
        if (self.isPinned()) {
            self.activity_pending = false;
            self.last_activity_ms = now_ms;
            if (self.opacity < self.active_opacity) self.opacity = self.active_opacity;
            return false;
        }

        // Externally held (drag): stays on screen without scheduling frames.
        if (self.held) {
            self.activity_pending = false;
            self.last_activity_ms = now_ms;
            if (self.opacity < self.active_opacity) self.opacity = self.active_opacity;
            return false;
        }

        // Hover holds an indicator that is already on screen. It must not revive
        // a hidden one: hover alone never shows the indicator.
        if (self.hovered and self.opacity > 0) {
            self.opacity = 1.0;
            self.activity_pending = false;
            self.last_activity_ms = now_ms;
            return false;
        }

        if (self.activity_pending) {
            self.activity_pending = false;
            self.last_activity_ms = now_ms;
            if (self.opacity < self.active_opacity) self.opacity = self.active_opacity;
            return true;
        }

        if (self.opacity <= 0) {
            self.opacity = 0;
            self.last_activity_ms = null;
            return false;
        }

        // Pointer left after hovering: restart the idle delay instead of
        // vanishing instantly.
        if (hover_released) {
            self.last_activity_ms = now_ms;
            return true;
        }

        const since_ms = self.last_activity_ms orelse now_ms;
        self.last_activity_ms = since_ms;
        const idle_ms = @max(now_ms - since_ms, 0);
        // Still visible, waiting for the delay to elapse.
        if (idle_ms < self.fade_delay) return true;

        if (self.reduced_motion) {
            // Reduced motion: no fade animation, snap to the end state.
            self.opacity = 0;
            return false;
        }

        const faded: f32 = @floatCast((idle_ms - self.fade_delay) / 1000.0 * self.fade_speed);
        self.opacity = self.active_opacity - faded;
        if (self.opacity <= 0) {
            self.opacity = 0;
            return false;
        }
        return true;
    }

    /// Whether visible.
    pub fn isVisible(self: *const FadeIndicator) bool {
        return self.opacity > 0;
    }
};

// ========== Tests ==========

test "RubberBand: clamp/unclamp round-trip" {
    const rb = RubberBand{};
    const dim: f32 = 200;
    const inputs = [_]f32{ 5, 20, 50, 100, -10, -80 };
    for (inputs) |input| {
        const clamped = rb.clamp(input, dim);
        const recovered = rb.unclamp(clamped, dim);
        try std.testing.expectApproxEqAbs(input, recovered, 0.1);
    }
}

test "RubberBand: asymptotic behavior" {
    const rb = RubberBand{};
    const dim: f32 = 200;

    // Small input: damped but close to input.
    const small = rb.clamp(10, dim);
    try std.testing.expect(small > 0);
    try std.testing.expect(small <= 10.0);

    // Large input: asymptotes to dim.
    const large = rb.clamp(10000, dim);
    try std.testing.expect(large > 0);
    try std.testing.expect(large <= dim);

    // Monotone increasing.
    try std.testing.expect(large > small);

    // Negative input symmetric.
    const neg = rb.clamp(-50, dim);
    try std.testing.expect(neg < 0);
}

test "RubberBand: applyDelta cumulative" {
    const rb = RubberBand{};
    const dim: f32 = 200;

    // Continuous overshoot: accumulated damping.
    const first = rb.applyDelta(0, -5, dim);
    try std.testing.expect(first < 0);

    const second = rb.applyDelta(first, -5, dim);
    const second_increment = @abs(second - first);
    const first_increment = @abs(first);
    try std.testing.expect(second_increment < first_increment);
}

test "RubberBand: custom coefficient" {
    const rb = RubberBand{ .coefficient = 0.3 };
    const rb_standard = RubberBand{};
    const dim: f32 = 200;

    // Lower coefficient = stronger damping.
    const custom = rb.clamp(50, dim);
    const standard = rb_standard.clamp(50, dim);
    try std.testing.expect(custom < standard);
}

test "FadeIndicator: activity triggers visibility" {
    var fi = FadeIndicator{};
    try std.testing.expect(!fi.isVisible());

    fi.onActivity();
    try std.testing.expect(fi.isVisible());
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);
}

test "FadeIndicator: wall clock advances the fade, frame count does not" {
    var fi = FadeIndicator{};
    fi.onActivity();
    try std.testing.expect(fi.tick(1000));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);

    // Many frames at the same clock time change nothing. This is the regression
    // guard: a frame-counted fade never reached its delay once the app idled.
    for (0..600) |_| try std.testing.expect(fi.tick(1000));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);

    // Within the delay: still visible, still needs frames.
    try std.testing.expect(fi.tick(1000 + fi.fade_delay - 1));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);

    // Past the delay the fade starts.
    try std.testing.expect(fi.tick(1000 + fi.fade_delay + 1));
    try std.testing.expect(fi.opacity < 0.7);
    try std.testing.expect(fi.opacity > 0);

    // Full duration: hidden, and no further frames are needed.
    try std.testing.expect(!fi.tick(1000 + fi.fade_delay + 5000));
    try std.testing.expectEqual(@as(f32, 0), fi.opacity);
    try std.testing.expect(!fi.isVisible());
}

test "FadeIndicator: hover holds a visible indicator only" {
    var fi = FadeIndicator{};

    // Hovering a hidden indicator must not wake it.
    fi.hovered = true;
    try std.testing.expect(!fi.tick(1000));
    try std.testing.expectEqual(@as(f32, 0), fi.opacity);
    try std.testing.expect(!fi.isVisible());

    // Hovering a visible one holds it at full opacity without needing frames.
    fi.hovered = false;
    fi.onActivity();
    try std.testing.expect(fi.tick(1000));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);

    fi.hovered = true;
    try std.testing.expect(!fi.tick(1000));
    try std.testing.expectEqual(@as(f32, 1.0), fi.opacity);

    // Never fades while hovered, no matter how much clock time passes.
    try std.testing.expect(!fi.tick(100_000));
    try std.testing.expectEqual(@as(f32, 1.0), fi.opacity);

    // Leaving restarts the idle delay instead of jumping to the end of it.
    fi.hovered = false;
    try std.testing.expect(fi.tick(100_001));
    try std.testing.expect(fi.tick(100_001 + fi.fade_delay - 1));
    try std.testing.expect(fi.opacity >= fi.active_opacity);
    // ...and the fade then runs normally.
    try std.testing.expect(fi.tick(100_001 + fi.fade_delay + 300));
    try std.testing.expect(fi.opacity < fi.active_opacity);
}

test "FadeIndicator: activity resets the fade" {
    var fi = FadeIndicator{};
    fi.onActivity();
    try std.testing.expect(fi.tick(1000));

    // Fade has started.
    try std.testing.expect(fi.tick(1000 + fi.fade_delay + 100));
    try std.testing.expect(fi.opacity < 0.7);

    // New activity restores full opacity and restarts the delay.
    fi.onActivity();
    try std.testing.expect(fi.tick(5000));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);
    try std.testing.expect(fi.tick(5000 + fi.fade_delay - 1));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);
}

test "FadeIndicator: reduced motion snaps to the end state" {
    var fi = FadeIndicator{ .reduced_motion = true };
    fi.onActivity();
    try std.testing.expect(fi.tick(1000));
    try std.testing.expectEqual(@as(f32, 0.7), fi.opacity);

    // No animated fade: once the idle delay elapses it is simply gone.
    try std.testing.expect(!fi.tick(1000 + fi.fade_delay + 1));
    try std.testing.expectEqual(@as(f32, 0), fi.opacity);
}

test "FadeIndicator: pinned configurations schedule no frames" {
    // fade_speed = 0 pins the indicator on screen (host usage).
    var pinned_speed = FadeIndicator{ .fade_speed = 0 };
    pinned_speed.onActivity();
    try std.testing.expect(!pinned_speed.tick(1000));
    try std.testing.expect(!pinned_speed.tick(1_000_000));
    try std.testing.expectEqual(@as(f32, 0.7), pinned_speed.opacity);
    try std.testing.expect(pinned_speed.isVisible());

    // A huge delay is the other host way to pin it.
    var pinned_delay = FadeIndicator{ .fade_delay = std.math.maxInt(u32) };
    pinned_delay.onActivity();
    try std.testing.expect(!pinned_delay.tick(1000));
    try std.testing.expect(!pinned_delay.tick(1_000_000));
    try std.testing.expectEqual(@as(f32, 0.7), pinned_delay.opacity);

    // A held indicator (drag) stays visible and schedules no frames.
    var held = FadeIndicator{ .held = true };
    held.onActivity();
    try std.testing.expect(!held.tick(1_000_000));
    try std.testing.expectEqual(@as(f32, 0.7), held.opacity);
}
