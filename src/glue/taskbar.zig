//! The taskbar progress of every window (VeloFiles' setProgressBar from
//! the transfers store): what `app.transfers.Transfers.taskbar` computes,
//! applied through myzig's `Window.setProgress` (docs/windows.md
//! "Attention and progress"). Called from the tick; only changes are sent.
const std = @import("std");
const myzig = @import("myzig");
const app = @import("../app/app.zig");
const Explorer = @import("explorer.zig").Explorer;

/// The myzig progress of a taskbar state.
pub fn progressOf(t: app.transfers.Taskbar) myzig.Progress {
    return .{
        .state = switch (t.state) {
            .none => .none,
            .normal => .normal,
            .paused => .paused,
            .indeterminate => .indeterminate,
            .@"error" => .failed,
        },
        .value = std.math.clamp(@as(f64, t.value), 0, 1),
    };
}

/// What was last sent: the progress (value in thousandths) and the
/// windows it went to.
const Shown = struct { state: myzig.Progress.State, milli: u32, windows: usize, version: u32 };
var shown: ?Shown = null;

/// Shows the current progress on every window's taskbar button. While
/// the red "failed" state shows, the timer comes back when it ends.
pub fn apply(ex: *Explorer, now_ms: i64) void {
    const p = progressOf(ex.transfers.taskbar(now_ms));
    const next: Shown = .{ .state = p.state, .milli = @intFromFloat(p.value * 1000), .windows = ex.wins.items.len, .version = ex.registry.version };
    if (shown) |s| if (std.meta.eql(s, next)) return;
    const was_failed = if (shown) |s| s.state == .failed else false;
    if (p.state == .failed and !was_failed) if (ex.transfers.error_until_ms) |until| if (ex.hooks.arm_timer) |arm| {
        arm(ex.hooks.ctx, @intCast(@max(1, until - now_ms + 1)));
    };
    shown = next;
    for (ex.wins.items) |w| {
        const native = w.native orelse continue;
        const win: *myzig.Window = @ptrCast(@alignCast(native));
        _ = win.setProgress(p);
    }
}

test "taskbar states map to myzig progress" {
    try std.testing.expectEqual(myzig.Progress.State.failed, progressOf(.{ .state = .@"error", .value = 1 }).state);
    try std.testing.expectEqual(myzig.Progress.State.none, progressOf(.{ .state = .none }).state);
    const p = progressOf(.{ .state = .normal, .value = 0.25 });
    try std.testing.expectEqual(myzig.Progress.State.normal, p.state);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), p.value, 1e-6);
    try std.testing.expectEqual(@as(f64, 1), progressOf(.{ .state = .paused, .value = 3 }).value);
}

test "apply runs without native windows" {
    var ex: Explorer = undefined;
    ex.transfers = .init(std.testing.allocator);
    defer ex.transfers.deinit();
    ex.wins = .empty;
    ex.registry.version = 0;
    ex.hooks = .{};
    apply(&ex, 0);
    try std.testing.expect(shown != null and shown.?.state == .none);
}
